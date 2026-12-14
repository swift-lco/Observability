import Foundation
import HTTP

/// Submissions a service answered with a retryable failure (a 503 the page
/// holds and sends again under the same Idempotency-Key), followed until
/// they succeed. A held submission that succeeds is the system working; one
/// that has not succeeded `lostAfter` it was first held is likely lost, and
/// opens an incident of its own (`ruleId`, one per submission). If it still
/// comes through later, the incident is closed with a recovered notice.
///
/// Only keyed submissions can be followed: without a key a retry cannot be
/// told from a new submission. Kept in memory, so a restart forgets what was
/// held; at most `capacity` entries, the oldest dropped first.
public actor HeldSubmissions {
    public struct Settings: Sendable {
        public var lostAfter: TimeInterval
        /// How long a lost submission is remembered for a late recovery.
        public var rememberLost: TimeInterval
        public var sweepInterval: Duration
        public var capacity: Int

        public init(
            lostAfter: TimeInterval = 900,
            rememberLost: TimeInterval = 86_400,
            sweepInterval: Duration = .seconds(60),
            capacity: Int = 1_000
        ) {
            self.lostAfter = lostAfter
            self.rememberLost = rememberLost
            self.sweepInterval = sweepInterval
            self.capacity = capacity
        }
    }

    struct Entry: Sendable {
        let route: String
        let firstHeldAt: Date
        var lastHeldAt: Date
        var attempts: Int
        var failure: HTTPFailure?
        var detail: String?
        /// Set once reported lost.
        var incidentId: UUID?
    }

    public static let defaultRuleId = "submission.lost"

    public let serviceName: String
    public let ruleId: String
    public let settings: Settings
    private let notifier: any IncidentNotifier
    private let diagnostics: @Sendable (String) -> Void

    private var entries: [String: Entry] = [:]

    public init(
        serviceName: String,
        ruleId: String = HeldSubmissions.defaultRuleId,
        settings: Settings = .init(),
        notifier: any IncidentNotifier,
        diagnostics: @Sendable @escaping (String) -> Void = {
            print("[observability] \($0)")
        }
    ) {
        self.serviceName = serviceName
        self.ruleId = ruleId
        self.settings = settings
        self.notifier = notifier
        self.diagnostics = diagnostics
    }

    /// A submission was answered with a retryable failure. Repeats keep the
    /// first time, so the clock runs from the first attempt.
    public func held(
        key: String,
        route: String,
        failure: HTTPFailure? = nil,
        detail: String? = nil,
        at now: Date = Date()
    ) {
        if var entry = entries[key] {
            entry.lastHeldAt = now
            entry.attempts += 1
            entry.failure = failure ?? entry.failure
            entry.detail = detail ?? entry.detail
            entries[key] = entry
            return
        }

        if entries.count >= settings.capacity,
           let oldest = entries.min(by: { $0.value.firstHeldAt < $1.value.firstHeldAt })?.key {
            entries[oldest] = nil
            diagnostics("held submissions: full (\(settings.capacity)); forgot the oldest")
        }

        entries[key] = Entry(
            route: route,
            firstHeldAt: now,
            lastHeldAt: now,
            attempts: 1,
            failure: failure,
            detail: detail
        )
    }

    /// A submission went through. True when it had been held.
    @discardableResult
    public func succeeded(
        key: String,
        at now: Date = Date()
    ) async -> Bool {
        guard let entry = entries.removeValue(forKey: key) else {
            return false
        }

        if let incidentId = entry.incidentId {
            await send(
                notification(
                    for: entry,
                    kind: .recovered,
                    incidentId: incidentId,
                    now: now,
                    detail: "came through after all, \(Self.minutes(now.timeIntervalSince(entry.firstHeldAt))) after it was first held (\(entry.attempts + 1) attempts)"
                )
            )
        }

        return true
    }

    /// Reports submissions held longer than `lostAfter`, once each, and
    /// forgets lost ones after `rememberLost`.
    public func sweep(
        now: Date = Date()
    ) async {
        for (key, entry) in entries {
            if entry.incidentId != nil {
                if now.timeIntervalSince(entry.firstHeldAt) > settings.rememberLost {
                    entries[key] = nil
                }
                continue
            }

            guard now.timeIntervalSince(entry.firstHeldAt) >= settings.lostAfter else {
                continue
            }

            let incidentId = UUID()
            entries[key]?.incidentId = incidentId

            let silence = Self.minutes(now.timeIntervalSince(entry.lastHeldAt))
            await send(
                notification(
                    for: entry,
                    kind: .opened,
                    incidentId: incidentId,
                    now: now,
                    detail: "held \(Self.minutes(now.timeIntervalSince(entry.firstHeldAt))) without succeeding; \(entry.attempts) attempt(s), the last \(silence) ago"
                        + (entry.detail.map { "; \($0)" } ?? "")
                )
            )
        }
    }

    /// Sweeps every `sweepInterval` until the task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: settings.sweepInterval)
            } catch {
                break
            }
            await sweep()
        }
    }

    /// Held, not yet reported lost.
    public var pending: Int {
        entries.values.filter { $0.incidentId == nil }.count
    }

    private func notification(
        for entry: Entry,
        kind: IncidentNotificationKind,
        incidentId: UUID,
        now: Date,
        detail: String
    ) -> IncidentNotification {
        IncidentNotification(
            kind: kind,
            incidentId: incidentId,
            ruleId: ruleId,
            ruleTitle: "Submission held and not delivered (\(entry.route))",
            serviceName: serviceName,
            scope: "\(serviceName)|\(entry.route)",
            openedAt: entry.firstHeldAt,
            lastMatchedAt: entry.lastHeldAt,
            notifiedAt: now,
            matchedCount: entry.attempts,
            totalCount: entry.attempts,
            ratio: 1,
            sampleRequestIds: [],
            latestFailure: entry.failure,
            latestDetail: detail
        )
    }

    private func send(
        _ notification: IncidentNotification
    ) async {
        do {
            try await notifier.notify(notification)
        } catch {
            diagnostics("held submission \(notification.kind.rawValue) not delivered: \(error)")
        }
    }

    static func minutes(
        _ interval: TimeInterval
    ) -> String {
        let minutes = Int((interval / 60).rounded())
        return minutes < 1 ? "under a minute" : "\(minutes) min"
    }
}
