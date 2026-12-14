import Foundation
import HTTP
import Observability
import os
import Server
import TestFlows

private final class Recorder: Sendable {
    private let notifications = OSAllocatedUnfairLock(
        initialState: [IncidentNotification]()
    )

    var notifier: ClosureIncidentNotifier {
        ClosureIncidentNotifier { [self] notification in
            notifications.withLock {
                $0.append(notification)
            }
        }
    }

    var all: [IncidentNotification] {
        notifications.withLock { $0 }
    }
}

private func request(
    status: HTTPStatus,
    failure: HTTPFailure? = nil,
    path: String = "/lead?token=secret"
) -> ServerEvent {
    .request(
        HTTPActivityEvent(
            serviceName: "svc",
            timestamp: Date(),
            method: .post,
            path: path,
            status: status,
            clientDescription: "203.0.113.7",
            requestId: "r1",
            userAgent: nil,
            duration: 0.1,
            routePattern: nil,
            failure: failure
        )
    )
}

private func outbound(
    host: String,
    status: Int?
) -> ServerEvent {
    .outbound(
        ServerOutboundEvent(
            serviceName: "svc",
            timestamp: Date(),
            method: "POST",
            url: "https://\(host)/hook",
            host: host,
            status: status,
            failure: status == nil ? "timed out" : nil,
            duration: .milliseconds(10)
        )
    )
}

private let leadFailure = HTTPFailure(
    code: "lead.unavailable",
    kind: .dependency,
    message: "mail not sent",
    dependency: "mailer",
    retryable: true
)

extension ObservabilityFlowSuite {
    static let heldSubmissionsFlow = TestFlow(
        "observability.held-submissions",
        title: "Named routes alert at once; held submissions that never succeed open an incident",
        tags: [
            "observability",
            "regression",
        ]
    ) {
        Step("a tagged failure code opens its rule at once; the detail names the route, not the query") {
            let recorder = Recorder()
            let monitor = IncidentMonitor(
                rules: [
                    .init(
                        id: "lead.unavailable",
                        title: "Lead held",
                        scope: .dependency,
                        match: .failureCodes(["lead.unavailable"]),
                        threshold: .immediate,
                        window: 60,
                        recoveryInterval: 600
                    ),
                ],
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            await monitor.record(request(status: .serviceUnavailable))
            try Expect.true(recorder.all.isEmpty, "codes.untagged-ignored")

            await monitor.record(request(status: .serviceUnavailable, failure: leadFailure))
            let opened = recorder.all.filter { $0.kind == .opened }
            try Expect.equal(opened.count, 1, "codes.opened")
            try Expect.equal(opened.first?.scope, "svc|mailer", "codes.scope-dependency")

            let detail = opened.first?.latestDetail ?? ""
            try Expect.true(detail.contains("POST /lead → 503"), "detail.route: \(detail)")
            try Expect.true(detail.contains("lead.unavailable"), "detail.code")
            try Expect.false(detail.contains("secret"), "detail.no-query")
            try Expect.false(detail.contains("203.0.113.7"), "detail.no-client")
        }

        Step("outbound failures to a named host match; other hosts and successes do not") {
            let recorder = Recorder()
            let monitor = IncidentMonitor(
                rules: [
                    .init(
                        id: "discord",
                        title: "Discord failing",
                        scope: .dependency,
                        match: .outboundFailuresTo(hosts: ["discord.com"]),
                        threshold: .immediate,
                        window: 60,
                        recoveryInterval: 600
                    ),
                ],
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            await monitor.record(outbound(host: "discord.com", status: 204))
            await monitor.record(outbound(host: "other.example", status: 502))
            try Expect.true(recorder.all.isEmpty, "hosts.ignored")

            await monitor.record(outbound(host: "discord.com", status: nil))
            try Expect.equal(recorder.all.filter { $0.kind == .opened }.count, 1, "hosts.opened")
        }

        Step("held then succeeded: nothing reported") {
            let recorder = Recorder()
            let held = HeldSubmissions(serviceName: "svc", notifier: recorder.notifier, diagnostics: { _ in })
            let start = Date()

            await held.held(key: "k1", route: "lead", failure: leadFailure, at: start)
            await held.held(key: "k1", route: "lead", at: start.addingTimeInterval(30))
            let wasHeld = await held.succeeded(key: "k1", at: start.addingTimeInterval(60))
            try Expect.true(wasHeld, "held.recognised")

            await held.sweep(now: start.addingTimeInterval(3_600))
            try Expect.true(recorder.all.isEmpty, "held.recovered-silently")

            let unknown = await held.succeeded(key: "never-held")
            try Expect.false(unknown, "held.unknown-key")
        }

        Step("held past lostAfter: one incident; a late success closes it") {
            let recorder = Recorder()
            let held = HeldSubmissions(
                serviceName: "svc",
                settings: .init(lostAfter: 900),
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )
            let start = Date()

            await held.held(key: "k2", route: "lead", failure: leadFailure, detail: "form_id=contact-form", at: start)
            await held.held(key: "k2", route: "lead", at: start.addingTimeInterval(120))

            await held.sweep(now: start.addingTimeInterval(600))
            try Expect.true(recorder.all.isEmpty, "lost.not-yet")

            await held.sweep(now: start.addingTimeInterval(901))
            await held.sweep(now: start.addingTimeInterval(1_000))
            let opened = recorder.all.filter { $0.kind == .opened }
            try Expect.equal(opened.count, 1, "lost.opened-once")
            try Expect.equal(opened.first?.ruleId, HeldSubmissions.defaultRuleId, "lost.rule")
            try Expect.equal(opened.first?.latestFailure?.dependency, "mailer", "lost.failure")
            try Expect.true((opened.first?.latestDetail ?? "").contains("2 attempt"), "lost.attempts")
            try Expect.false((opened.first?.latestDetail ?? "").contains("k2"), "lost.no-key-in-mail")

            await held.succeeded(key: "k2", at: start.addingTimeInterval(1_800))
            let recovered = recorder.all.filter { $0.kind == .recovered }
            try Expect.equal(recovered.count, 1, "lost.recovered")
            try Expect.equal(recovered.first?.incidentId, opened.first?.incidentId, "lost.same-incident")
        }

        Step("lost submissions are forgotten after rememberLost; capacity drops the oldest") {
            let recorder = Recorder()
            let held = HeldSubmissions(
                serviceName: "svc",
                settings: .init(lostAfter: 10, rememberLost: 100, capacity: 2),
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )
            let start = Date()

            await held.held(key: "a", route: "lead", at: start)
            await held.held(key: "b", route: "lead", at: start.addingTimeInterval(1))
            await held.held(key: "c", route: "lead", at: start.addingTimeInterval(2))
            let dropped = await held.succeeded(key: "a")
            try Expect.false(dropped, "capacity.oldest-dropped")

            await held.sweep(now: start.addingTimeInterval(20))
            try Expect.equal(recorder.all.filter { $0.kind == .opened }.count, 2, "capacity.both-lost")

            await held.sweep(now: start.addingTimeInterval(200))
            let late = await held.succeeded(key: "b")
            try Expect.false(late, "remember.forgotten")
        }
    }
}
