import Foundation
import IO
import Observability
import os
import Readers
import TestFlows
import Writers

private struct ChannelFailure: Error, LocalizedError {
    let name: String

    var errorDescription: String? {
        "\(name) down"
    }
}

/// A channel that fails while `failing` is set and records what it delivered.
private final class FakeChannel: Sendable {
    private let state = OSAllocatedUnfairLock(
        initialState: (
            failing: false,
            delivered: [IncidentNotification]()
        )
    )

    let name: String

    init(
        _ name: String,
        failing: Bool
    ) {
        self.name = name
        state.withLock {
            $0.failing = failing
        }
    }

    func setFailing(
        _ failing: Bool
    ) {
        state.withLock {
            $0.failing = failing
        }
    }

    var delivered: [IncidentNotification] {
        state.withLock {
            $0.delivered
        }
    }

    var channel: IncidentDeliveryChannel {
        IncidentDeliveryChannel(
            name: name,
            notifier: ClosureIncidentNotifier { [self] notification in
                try state.withLock { state in
                    guard !state.failing else {
                        throw ChannelFailure(
                            name: name
                        )
                    }

                    state.delivered.append(
                        notification
                    )
                }
            }
        )
    }
}

private func notification(
    _ rule: String = "server.buffer-budget.refusing"
) -> IncidentNotification {
    IncidentNotification(
        kind: .opened,
        incidentId: UUID(),
        ruleId: rule,
        ruleTitle: "Requests refused",
        serviceName: "svc",
        scope: "svc",
        openedAt: Date(),
        lastMatchedAt: Date(),
        notifiedAt: Date(),
        matchedCount: 1,
        totalCount: 1,
        ratio: 1,
        sampleRequestIds: [],
        latestFailure: nil,
        latestDetail: "refused 503 bufferBudget"
    )
}

private func temporarySpool() -> URL {
    URL(
        fileURLWithPath: NSTemporaryDirectory(),
        isDirectory: true
    )
    .appendingPathComponent(
        "observability-tests-\(UUID().uuidString)",
        isDirectory: true
    )
    .appendingPathComponent(
        "incidents.json"
    )
}

extension ObservabilityFlowSuite {
    static let incidentDeliveryFlow = TestFlow(
        "observability.incident-delivery",
        title: "Spool first, fall back across channels, retry after restarts",
        tags: [
            "observability",
            "delivery",
            "regression",
        ]
    ) {
        Step("the fallback channel delivers when the primary fails") {
            let mailer = FakeChannel(
                "mailer/v2",
                failing: true
            )
            let smtp = FakeChannel(
                "smtp",
                failing: false
            )

            let delivery = IncidentDelivery(
                channels: [
                    mailer.channel,
                    smtp.channel,
                ],
                spool: temporarySpool(),
                diagnostics: { _ in }
            )

            try await delivery.notify(
                notification()
            )

            let entries = await delivery.all

            try Expect.equal(
                smtp.delivered.count,
                1,
                "delivery.fallback.delivered"
            )

            try Expect.equal(
                entries.first?.deliveredBy,
                "smtp",
                "delivery.fallback.channel"
            )

            try Expect.true(
                entries.first?.failures.first?.contains("mailer/v2 down") == true,
                "delivery.fallback.failure-recorded"
            )
        }

        Step("when every channel fails the entry survives a restart and is retried") {
            let spool = temporarySpool()

            let mailer = FakeChannel(
                "mailer/v2",
                failing: true
            )
            let smtp = FakeChannel(
                "smtp",
                failing: true
            )

            let first = IncidentDelivery(
                channels: [
                    mailer.channel,
                    smtp.channel,
                ],
                spool: spool,
                diagnostics: { _ in }
            )

            try await Expect.throwsError(
                "delivery.all-fail.throws"
            ) {
                try await first.notify(
                    notification()
                )
            }

            let pending = await first.pending

            try Expect.equal(
                pending.count,
                1,
                "delivery.all-fail.pending"
            )

            // A new process: the spool is all it has.
            smtp.setFailing(
                false
            )

            let second = IncidentDelivery(
                channels: [
                    mailer.channel,
                    smtp.channel,
                ],
                spool: spool,
                diagnostics: { _ in }
            )

            await second.retryPending(
                now: Date().addingTimeInterval(
                    30
                )
            )

            try Expect.equal(
                smtp.delivered.count,
                0,
                "delivery.retry.respects-backoff"
            )

            await second.retryPending(
                now: Date().addingTimeInterval(
                    61
                )
            )

            try Expect.equal(
                smtp.delivered.count,
                1,
                "delivery.retry.delivered"
            )

            try Expect.true(
                smtp.delivered.first?.deliveryNote?.contains("queued") == true,
                "delivery.retry.late-note"
            )

            let remaining = await second.pending

            try Expect.true(
                remaining.isEmpty,
                "delivery.retry.nothing-pending"
            )
        }

        Step("an undecodable spool is kept aside, not overwritten") {
            let spool = temporarySpool()

            try FileWriter(
                spool
            )
            .write(
                "{not json",
                options: .overwriteWithoutBackup
            )

            let delivery = IncidentDelivery(
                channels: [],
                spool: spool,
                diagnostics: { _ in }
            )

            let entries = await delivery.all

            try Expect.true(
                entries.isEmpty,
                "delivery.corrupt.empty"
            )

            let directory = spool.deletingLastPathComponent()

            let aside = try TextFileReader(
                directory.appendingPathComponent(
                    try Self.unreadableName(
                        in: directory
                    )
                )
            )
            .read(
                options: .init(
                    missingFilePolicy: .returnEmpty
                )
            )
            .text

            try Expect.equal(
                aside,
                "{not json",
                "delivery.corrupt.kept"
            )
        }

        Step("the SMTP channel reports a missing mail configuration") {
            let notifier = MailIncidentNotifier(
                recipients: [
                    "levi@example.com"
                ],
                configuration: {
                    .missing(
                        directory: "/nowhere/.config/mail"
                    )
                }
            )

            let error = try await Expect.throwsError(
                MailIncidentNotifierError.self
            ) {
                try await notifier.notify(
                    notification()
                )
            }

            try Expect.equal(
                error,
                .configurationMissing(
                    "/nowhere/.config/mail"
                ),
                "smtp.missing-configuration"
            )
        }
    }

    private static func unreadableName(
        in directory: URL
    ) throws -> String {
        let names = try FileSystem.default.directory.contents(
            directory
        )
        .map(\.lastPathComponent)

        guard let name = names.first(where: { $0.contains(".unreadable-") }) else {
            throw ChannelFailure(
                name: "no unreadable copy"
            )
        }

        return name
    }
}
