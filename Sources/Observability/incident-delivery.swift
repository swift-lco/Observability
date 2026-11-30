import Foundation
import Readers
import Writers

/// One way an incident notification can reach Levi.
public struct IncidentDeliveryChannel: Sendable {
    public let name: String
    public let notifier: any IncidentNotifier

    public init(
        name: String,
        notifier: any IncidentNotifier
    ) {
        self.name = name
        self.notifier = notifier
    }
}

public enum IncidentDeliveryError: Error, LocalizedError {
    /// Every channel failed; the notification stays spooled and is retried.
    case undelivered(id: UUID, failures: [String])

    public var errorDescription: String? {
        switch self {
        case .undelivered(let id, let failures):
            return "Incident notification \(id) not delivered (spooled for retry): "
                + failures.joined(separator: "; ")
        }
    }
}

/// Delivers incident notifications so that none is lost:
///
/// 1. Spool first: every notification is written to `spool` before any send.
/// 2. Channels in order (mailer/v2, then direct SMTP): the first that succeeds wins.
/// 3. When all fail, the entry stays in the spool and `retryPending()` tries again
///    with backoff (1, 2, 4 … up to 60 min). A late delivery says when it was queued
///    and what failed before.
/// 4. Delivered entries are kept for `keepDelivered` (evidence for probe), then pruned.
///
/// Spooled entries survive restarts: a new instance retries what an old one left.
public actor IncidentDelivery: IncidentNotifier {
    public struct Entry: Sendable, Codable, Equatable {
        public let id: UUID
        public var notification: IncidentNotification
        public let queuedAt: Date
        public var attempts: Int
        public var failures: [String]
        public var nextAttemptAt: Date
        public var deliveredAt: Date?
        public var deliveredBy: String?
    }

    public let channels: [IncidentDeliveryChannel]
    public let spool: URL?
    public let keepDelivered: TimeInterval
    public let maximumBackoff: TimeInterval

    private let diagnostics: @Sendable (String) -> Void
    private var entries: [Entry]
    private var retrier: Task<Void, Never>?

    public init(
        channels: [IncidentDeliveryChannel],
        spool: URL?,
        keepDelivered: TimeInterval = 7 * 24 * 60 * 60,
        maximumBackoff: TimeInterval = 60 * 60,
        diagnostics: @escaping @Sendable (String) -> Void = {
            print("[observability] \($0)")
        }
    ) {
        self.channels = channels
        self.spool = spool
        self.keepDelivered = keepDelivered
        self.maximumBackoff = maximumBackoff
        self.diagnostics = diagnostics
        self.entries = Self.load(
            spool,
            diagnostics: diagnostics
        )
    }

    deinit {
        retrier?.cancel()
    }

    /// Retries pending entries every `interval` until cancelled.
    public func startRetrying(
        every interval: Duration = .seconds(60)
    ) {
        guard retrier == nil else {
            return
        }

        retrier = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    for: interval
                )

                guard let self else {
                    return
                }

                await self.retryPending()
            }
        }
    }

    public func stopRetrying() {
        retrier?.cancel()
        retrier = nil
    }

    public func notify(
        _ notification: IncidentNotification
    ) async throws {
        let now = Date()

        let entry = Entry(
            id: UUID(),
            notification: notification,
            queuedAt: now,
            attempts: 0,
            failures: [],
            nextAttemptAt: now,
            deliveredAt: nil,
            deliveredBy: nil
        )

        entries.append(
            entry
        )

        persist()

        if let failures = await attempt(
            entry.id,
            now: now
        ) {
            throw IncidentDeliveryError.undelivered(
                id: entry.id,
                failures: failures
            )
        }
    }

    /// Attempts every undelivered entry whose backoff has passed.
    public func retryPending(
        now: Date = Date()
    ) async {
        let due = entries
            .filter {
                $0.deliveredAt == nil && $0.nextAttemptAt <= now
            }
            .map(\.id)

        for id in due {
            _ = await attempt(
                id,
                now: now
            )
        }

        prune(
            now: now
        )
    }

    /// Undelivered entries, oldest first.
    public var pending: [Entry] {
        entries.filter {
            $0.deliveredAt == nil
        }
    }

    public var all: [Entry] {
        entries
    }

    /// When a notification for `ruleId` from `serviceName` was last queued.
    public func lastQueued(
        ruleId: String,
        serviceName: String
    ) -> Date? {
        entries
            .filter {
                $0.notification.ruleId == ruleId
                    && $0.notification.serviceName == serviceName
            }
            .map(\.queuedAt)
            .max()
    }

    /// Tries each channel in order; nil when delivered, else this attempt's failures.
    private func attempt(
        _ id: UUID,
        now: Date
    ) async -> [String]? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return nil
        }

        var entry = entries[index]
        var notification = entry.notification

        if entry.attempts > 0 || !entry.failures.isEmpty {
            notification.deliveryNote = "queued \(entry.queuedAt.formatted(.iso8601)), "
                + "delivered on attempt \(entry.attempts + 1); earlier failures: "
                + entry.failures.suffix(3).joined(separator: "; ")
        }

        entry.attempts += 1

        var failures: [String] = []

        for channel in channels {
            do {
                try await channel.notifier.notify(
                    notification
                )

                entry.deliveredAt = Date()
                entry.deliveredBy = channel.name

                if !failures.isEmpty {
                    entry.failures += failures
                    diagnostics(
                        "Incident \(entry.notification.incidentId) delivered by \(channel.name) after: "
                            + failures.joined(separator: "; ")
                    )
                }

                break
            } catch {
                failures.append(
                    "\(channel.name): \(error.localizedDescription)"
                )
            }
        }

        if entry.deliveredAt == nil {
            entry.failures += failures

            let backoff = min(
                maximumBackoff,
                60 * pow(2, Double(entry.attempts - 1))
            )

            entry.nextAttemptAt = now.addingTimeInterval(
                backoff
            )

            diagnostics(
                "Incident \(entry.notification.incidentId) undelivered (attempt \(entry.attempts)), "
                    + "retry in \(Int(backoff)) s: " + failures.joined(separator: "; ")
            )
        }

        if let current = entries.firstIndex(where: { $0.id == id }) {
            entries[current] = entry
        }

        persist()

        return entry.deliveredAt == nil ? failures : nil
    }

    private func prune(
        now: Date
    ) {
        let before = entries.count

        entries.removeAll {
            guard let delivered = $0.deliveredAt else {
                return false
            }

            return now.timeIntervalSince(delivered) > keepDelivered
        }

        if entries.count != before {
            persist()
        }
    }

    private func persist() {
        guard let spool else {
            return
        }

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [
                .prettyPrinted,
                .sortedKeys,
            ]

            let text = String(
                decoding: try encoder.encode(
                    entries
                ),
                as: UTF8.self
            )

            try FileWriter(
                spool
            )
            .write(
                text,
                options: .overwriteWithoutBackup
            )
        } catch {
            diagnostics(
                "Incident spool \(spool.path) not written: \(error.localizedDescription)"
            )
        }
    }

    private static func load(
        _ spool: URL?,
        diagnostics: @Sendable (String) -> Void
    ) -> [Entry] {
        guard let spool else {
            return []
        }

        let text: String

        do {
            text = try TextFileReader(
                spool
            )
            .read(
                options: .init(
                    missingFilePolicy: .returnEmpty
                )
            )
            .text
        } catch {
            diagnostics(
                "Incident spool \(spool.path) unreadable, starting empty: \(error.localizedDescription)"
            )

            return []
        }

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        do {
            return try decoder.decode(
                [Entry].self,
                from: Data(
                    text.utf8
                )
            )
        } catch {
            // Keep what was there: the next write replaces the spool.
            let aside = spool.deletingLastPathComponent().appendingPathComponent(
                spool.lastPathComponent + ".unreadable-\(Int(Date().timeIntervalSince1970))"
            )

            try? FileWriter(
                aside
            )
            .write(
                text,
                options: .overwriteWithoutBackup
            )

            diagnostics(
                "Incident spool \(spool.path) undecodable, kept as \(aside.lastPathComponent): \(error.localizedDescription)"
            )

            return []
        }
    }
}

public extension IncidentDelivery {
    /// Where `standard` and `direct` keep a service's spool.
    static func spoolURL(
        serviceName: String
    ) -> URL {
        URL.homeDirectory
            .appendingPathComponent(
                "api-logs/observability",
                isDirectory: true
            )
            .appendingPathComponent(
                "\(serviceName)-incidents.json"
            )
    }

    /// Direct SMTP only, for mailer/v2 itself: its own alerts must not depend on it.
    static func direct(
        serviceName: String,
        recipients: [String],
        alertsAccount: String = "alerts",
        diagnostics: @escaping @Sendable (String) -> Void = {
            print("[observability] \($0)")
        }
    ) -> IncidentDelivery {
        IncidentDelivery(
            channels: [
                IncidentDeliveryChannel(
                    name: "smtp:\(alertsAccount)",
                    notifier: MailIncidentNotifier(
                        account: alertsAccount,
                        recipients: recipients
                    )
                ),
            ],
            spool: spoolURL(
                serviceName: serviceName
            ),
            diagnostics: diagnostics
        )
    }

    /// mailer/v2 first, then direct SMTP with the host's `alerts` mail account,
    /// spooled at `~/api-logs/observability/<service>-incidents.json` (beside the
    /// service logs). Retried on the monitor's tick.
    static func standard(
        serviceName: String,
        mailer: MailerIncidentNotifier,
        recipients: [String],
        alertsAccount: String = "alerts",
        diagnostics: @escaping @Sendable (String) -> Void = {
            print("[observability] \($0)")
        }
    ) -> IncidentDelivery {
        IncidentDelivery(
            channels: [
                IncidentDeliveryChannel(
                    name: "mailer/v2",
                    notifier: mailer
                ),
                IncidentDeliveryChannel(
                    name: "smtp:\(alertsAccount)",
                    notifier: MailIncidentNotifier(
                        account: alertsAccount,
                        recipients: recipients
                    )
                ),
            ],
            spool: spoolURL(
                serviceName: serviceName
            ),
            diagnostics: diagnostics
        )
    }
}
