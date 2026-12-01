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

        /// When the escalation channel was used for this entry (at most once).
        public var escalatedAt: Date?
    }

    /// When to escalate beyond the normal channels.
    public struct Escalation: Sendable {
        public let channels: [IncidentDeliveryChannel]

        /// Notifications that escalate as soon as they are queued.
        public let immediately: @Sendable (IncidentNotification) -> Bool

        /// At most this many escalations per rolling hour.
        public let limitPerHour: Int

        public init(
            channels: [IncidentDeliveryChannel],
            immediately: @escaping @Sendable (IncidentNotification) -> Bool,
            limitPerHour: Int = 4
        ) {
            self.channels = channels
            self.immediately = immediately
            self.limitPerHour = max(
                1,
                limitPerHour
            )
        }
    }

    public let channels: [IncidentDeliveryChannel]
    public let spool: URL?
    public let keepDelivered: TimeInterval
    public let maximumBackoff: TimeInterval
    public let escalation: Escalation?

    private let diagnostics: @Sendable (String) -> Void
    private var entries: [Entry]
    private var retrier: Task<Void, Never>?
    private var escalations: [Date] = []

    public init(
        channels: [IncidentDeliveryChannel],
        spool: URL?,
        keepDelivered: TimeInterval = 7 * 24 * 60 * 60,
        maximumBackoff: TimeInterval = 60 * 60,
        escalation: Escalation? = nil,
        diagnostics: @escaping @Sendable (String) -> Void = {
            print("[observability] \($0)")
        }
    ) {
        self.channels = channels
        self.spool = spool
        self.keepDelivered = keepDelivered
        self.maximumBackoff = maximumBackoff
        self.escalation = escalation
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
            deliveredBy: nil,
            escalatedAt: nil
        )

        entries.append(
            entry
        )

        persist()

        let failures = await attempt(
            entry.id,
            now: now
        )

        // Critical notifications escalate at once; others when no channel delivered them.
        if failures != nil || escalation?.immediately(notification) == true {
            await escalate(
                entry.id,
                now: now
            )
        }

        if let failures {
            throw IncidentDeliveryError.undelivered(
                id: entry.id,
                failures: failures
            )
        }
    }

    /// Sends `id` through the escalation channels, once per entry and within the
    /// hourly limit. Escalation failures are recorded, never retried.
    private func escalate(
        _ id: UUID,
        now: Date
    ) async {
        guard let escalation,
              let index = entries.firstIndex(where: { $0.id == id }),
              entries[index].escalatedAt == nil
        else {
            return
        }

        escalations.removeAll {
            now.timeIntervalSince($0) >= 3_600
        }

        guard escalations.count < escalation.limitPerHour else {
            diagnostics(
                "Escalation for \(entries[index].notification.incidentId) skipped: "
                    + "\(escalation.limitPerHour) already sent this hour"
            )

            return
        }

        escalations.append(
            now
        )

        entries[index].escalatedAt = now

        for channel in escalation.channels {
            do {
                try await channel.notifier.notify(
                    entries[index].notification
                )
            } catch {
                entries[index].failures.append(
                    "escalation \(channel.name): \(error.localizedDescription)"
                )

                diagnostics(
                    "Escalation via \(channel.name) failed: \(error.localizedDescription)"
                )
            }
        }

        persist()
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

        // Several delayed alerts go out as one mail, not one mail each.
        if due.count >= 2 {
            await attemptBacklog(
                due,
                now: now
            )
        } else {
            for id in due {
                _ = await attempt(
                    id,
                    now: now
                )
            }
        }

        prune(
            now: now
        )
    }

    /// One mail listing every due entry; delivered marks them all, failure counts
    /// as an attempt on each.
    private func attemptBacklog(
        _ ids: [UUID],
        now: Date
    ) async {
        let backlog = entries.filter {
            ids.contains($0.id)
        }

        guard let first = backlog.first else {
            return
        }

        let lines = backlog.map { entry in
            let notification = entry.notification

            return "- " + IncidentMailContent.subject(for: notification)
                + " (queued \(entry.queuedAt.formatted(.iso8601)), \(entry.attempts) failed attempts)"
                + (notification.latestDetail.map { "\n  \($0)" } ?? "")
        }

        let summary = IncidentNotification(
            kind: .notice,
            incidentId: UUID(),
            ruleId: "alerts.backlog",
            ruleTitle: "\(backlog.count) delayed alerts",
            serviceName: first.notification.serviceName,
            scope: first.notification.serviceName,
            openedAt: backlog.map(\.queuedAt).min() ?? now,
            lastMatchedAt: now,
            notifiedAt: now,
            matchedCount: backlog.count,
            totalCount: backlog.count,
            ratio: 0,
            sampleRequestIds: [],
            latestFailure: nil,
            latestDetail: "These alerts could not be delivered when they happened:\n"
                + lines.joined(separator: "\n")
        )

        var failures: [String] = []
        var deliveredBy: String?

        for channel in channels {
            do {
                try await channel.notifier.notify(
                    summary
                )

                deliveredBy = channel.name
                break
            } catch {
                failures.append(
                    "\(channel.name): \(error.localizedDescription)"
                )
            }
        }

        for id in ids {
            guard let index = entries.firstIndex(where: { $0.id == id }) else {
                continue
            }

            entries[index].attempts += 1

            if let deliveredBy {
                entries[index].deliveredAt = Date()
                entries[index].deliveredBy = "\(deliveredBy) (backlog of \(ids.count))"
                entries[index].failures += failures
            } else {
                entries[index].failures += failures
                entries[index].nextAttemptAt = now.addingTimeInterval(
                    backoff(
                        afterAttempts: entries[index].attempts
                    )
                )
            }
        }

        if deliveredBy == nil {
            diagnostics(
                "Backlog of \(ids.count) alerts undelivered: " + failures.joined(separator: "; ")
            )
        }

        persist()
    }

    private func backoff(
        afterAttempts attempts: Int
    ) -> TimeInterval {
        min(
            maximumBackoff,
            60 * pow(2, Double(max(1, attempts) - 1))
        )
    }

    /// Sends `notification` through every channel and escalation channel on its
    /// own (no failover, no spool): a deliberate test of each path. One result per
    /// channel: nil when it delivered, else the error.
    public func test(
        _ notification: IncidentNotification
    ) async -> [(channel: String, failure: String?)] {
        var results: [(channel: String, failure: String?)] = []

        for channel in channels + (escalation?.channels ?? []) {
            do {
                try await channel.notifier.notify(
                    notification
                )

                results.append(
                    (channel.name, nil)
                )
            } catch {
                results.append(
                    (channel.name, error.localizedDescription)
                )
            }
        }

        return results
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

            let delay = backoff(
                afterAttempts: entry.attempts
            )

            entry.nextAttemptAt = now.addingTimeInterval(
                delay
            )

            diagnostics(
                "Incident \(entry.notification.incidentId) undelivered (attempt \(entry.attempts)), "
                    + "retry in \(Int(delay)) s: " + failures.joined(separator: "; ")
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
        escalation: Escalation? = nil,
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
            escalation: escalation,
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
        escalation: Escalation? = nil,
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
            escalation: escalation,
            diagnostics: diagnostics
        )
    }
}
