import Foundation
import HTTP
import Observability
import Server
import TestFlows

private let utc = TimeZone(
    identifier: "UTC"
)!

/// 2026-11-29T12:00:00Z plus `days`.
private func noon(
    _ days: Double
) -> Date {
    Date(
        timeIntervalSince1970: 1_795_953_600 + days * 86_400
    )
}

private func request(
    _ service: String,
    status: HTTPStatus,
    at date: Date
) -> ServerEvent {
    .request(
        HTTPActivityEvent(
            serviceName: service,
            timestamp: date,
            method: .get,
            path: "/x",
            status: status,
            clientDescription: nil,
            requestId: nil,
            userAgent: nil,
            duration: nil
        )
    )
}

private func temporaryDirectory() -> URL {
    URL(
        fileURLWithPath: NSTemporaryDirectory(),
        isDirectory: true
    )
    .appendingPathComponent(
        "digest-tests-\(UUID().uuidString)",
        isDirectory: true
    )
}

extension ObservabilityFlowSuite {
    static let serviceDigestFlow = TestFlow(
        "observability.service-digest",
        title: "Per-service digests on disk combine into one mail that names missing services",
        tags: [
            "observability",
            "digest",
            "regression",
        ]
    ) {
        Step("a recorder writes each day's counts and the composer flags what needs a look") {
            let directory = temporaryDirectory()

            let connector = ServiceDigestRecorder(
                service: "connector",
                directory: directory,
                timeZone: utc,
                diagnostics: { _ in }
            )

            let mailer = ServiceDigestRecorder(
                service: "mailer",
                directory: directory,
                timeZone: utc,
                diagnostics: { _ in }
            )

            // Two days ago both services reported.
            connector.record(
                request("connector", status: .ok, at: noon(0))
            )
            mailer.record(
                request("mailer", status: .ok, at: noon(0))
            )

            // Yesterday only connector, with a budget refusal and a server error.
            connector.record(
                request("connector", status: .ok, at: noon(1))
            )
            connector.record(
                request("connector", status: .internalServerError, at: noon(1))
            )
            connector.record(
                .refusal(
                    ServerRefusal(
                        serviceName: "connector",
                        timestamp: noon(1),
                        status: .serviceUnavailable,
                        reason: .bufferBudget,
                        method: "POST",
                        target: "/lead",
                        client: "203.0.113.7",
                        detail: "budget"
                    )
                )
            )

            // checks a service runs itself: uptime per target
            connector.recordCheck("moxy.http", passed: true, milliseconds: 40, at: noon(1))
            connector.recordCheck("moxy.http", passed: false, milliseconds: 9000, at: noon(1))

            await connector.flush(
                delivery: nil,
                now: noon(1)
            )
            await mailer.flush(
                delivery: nil,
                now: noon(0)
            )

            let composition = ServiceDigestComposer(
                directory: directory,
                timeZone: utc
            )
            .compose(
                day: "2026-11-30",
                reference: noon(2)
            )

            try Expect.equal(
                composition.digests.map(\.service),
                [
                    "connector"
                ],
                "digest.reporting"
            )

            try Expect.equal(
                composition.missing,
                [
                    "mailer"
                ],
                "digest.missing"
            )

            try Expect.true(
                composition.needsAttention,
                "digest.needs-attention"
            )

            try Expect.true(
                composition.text.contains("MISSING")
                    && composition.text.contains("1 requests refused for buffer budget")
                    && composition.text.contains("1 server errors"),
                "digest.text"
            )

            try Expect.true(
                composition.text.contains("NEEDS ATTENTION\n\nconnector\n    - ")
                    && composition.text.contains("    - moxy.http: 1 of 2 checks failed (50.0% up)"),
                "digest.attention-one-line-per-concern"
            )

            try Expect.true(
                composition.text.contains("ALL SERVICES\n\nconnector\n    requests")
                    && composition.text.contains("check moxy.http  50.0% up, 2 checks, 1 failed, slowest 9000 ms")
                    && !composition.text.contains("none"),
                "digest.block-per-service"
            )
            try Expect.false(
                composition.text.contains("203.0.113.7"),
                "digest.no-client-address"
            )

            let counts = composition.digests.first
            try Expect.equal(
                counts?.requests,
                [
                    "2xx": 1,
                    "5xx": 1,
                ],
                "digest.request-counts"
            )
        }

        Step("a day's digest is sent once, even after a restart") {
            let directory = temporaryDirectory()

            let recorder = ServiceDigestRecorder(
                service: "stat",
                directory: directory,
                timeZone: utc,
                diagnostics: { _ in }
            )

            recorder.record(
                request("stat", status: .ok, at: noon(1))
            )

            await recorder.flush(
                delivery: nil,
                now: noon(1)
            )

            let delivery = IncidentDelivery(
                channels: [],
                spool: directory.appendingPathComponent(
                    "spool.json"
                ),
                diagnostics: { _ in }
            )

            let composer = ServiceDigestComposer(
                directory: directory,
                timeZone: utc
            )

            let first = await composer.send(
                day: "2026-11-30",
                reference: noon(2),
                through: delivery,
                serviceName: "stat"
            )

            let second = await composer.send(
                day: "2026-11-30",
                reference: noon(2),
                through: delivery,
                serviceName: "stat"
            )

            try Expect.true(
                first && !second,
                "digest.sent-once"
            )

            let queued = await delivery.all

            try Expect.equal(
                queued.map(\.notification.kind),
                [
                    .digest
                ],
                "digest.queued-as-digest"
            )
        }
    }
}
