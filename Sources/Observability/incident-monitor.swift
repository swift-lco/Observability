import Foundation
import HTTP
import Server

public actor IncidentMonitor {
    private struct BucketKey: Hashable, Sendable {
        let ruleId: String
        let scope: String
    }

    private struct Sample: Sendable {
        let timestamp: Date
        let matched: Bool
        let requestId: String?
        let failure: HTTPFailure?
        let detail: String?
    }

    private struct ActiveIncident: Sendable {
        let id: UUID
        let key: BucketKey
        let rule: IncidentRule
        let serviceName: String
        let openedAt: Date
        var lastMatchedAt: Date
        var matchedCount: Int
        var totalCount: Int
        var ratio: Double
        var sampleRequestIds: [String]
        var latestFailure: HTTPFailure?
        var latestDetail: String?
    }

    private let rules: [IncidentRule]
    private let capacityRules: [CapacityRule]
    private let notifier: any IncidentNotifier
    private let diagnostics: @Sendable (String) -> Void

    private var buckets: [BucketKey: [Sample]] = [:]
    private var active: [BucketKey: ActiveIncident] = [:]
    private var capacityStates: [BucketKey: CapacityRuleState] = [:]

    public init(
        rules: [IncidentRule],
        capacityRules: [CapacityRule] = .standard,
        notifier: any IncidentNotifier,
        diagnostics: @Sendable @escaping (String) -> Void = {
            print("[observability] \($0)")
        }
    ) {
        self.rules = rules
        self.capacityRules = capacityRules
        self.notifier = notifier
        self.diagnostics = diagnostics
    }

    public func record(
        _ event: ServerEvent
    ) async {
        if case .capacity(let sample) = event {
            await record(
                sample
            )
        }

        for rule in rules {
            let scope = scopeValue(
                for: rule.scope,
                event: event
            )

            let key = BucketKey(
                ruleId: rule.id,
                scope: scope
            )

            let matched = rule.match.matches(
                event
            )

            switch rule.threshold {
            case .immediate,
                 .count:
                guard matched else {
                    continue
                }

            case .ratio:
                // Ratios are over answered requests; capacity and connection events
                // would only dilute them.
                guard event.status != nil else {
                    continue
                }
            }

            var samples = buckets[key] ?? []
            samples.append(
                Sample(
                    timestamp: event.timestamp,
                    matched: matched,
                    requestId: Self.requestId(
                        of: event
                    ),
                    failure: Self.failure(
                        of: event
                    ),
                    detail: Self.detail(
                        of: event
                    )
                )
            )

            let cutoff = event.timestamp.addingTimeInterval(
                -rule.window
            )

            samples.removeAll {
                $0.timestamp < cutoff
            }

            buckets[key] = samples

            let evaluation = evaluate(
                rule: rule,
                samples: samples
            )

            guard evaluation.triggered else {
                continue
            }

            if var incident = active[key] {
                incident.lastMatchedAt = event.timestamp
                incident.matchedCount = evaluation.matchedCount
                incident.totalCount = evaluation.totalCount
                incident.ratio = evaluation.ratio
                incident.sampleRequestIds = evaluation.sampleRequestIds
                incident.latestFailure = evaluation.latestFailure
                incident.latestDetail = evaluation.latestDetail
                active[key] = incident
                continue
            }

            let incident = ActiveIncident(
                id: UUID(),
                key: key,
                rule: rule,
                serviceName: event.serviceName,
                openedAt: event.timestamp,
                lastMatchedAt: event.timestamp,
                matchedCount: evaluation.matchedCount,
                totalCount: evaluation.totalCount,
                ratio: evaluation.ratio,
                sampleRequestIds: evaluation.sampleRequestIds,
                latestFailure: evaluation.latestFailure,
                latestDetail: evaluation.latestDetail
            )

            active[key] = incident

            await send(
                notification(
                    for: incident,
                    kind: .opened,
                    now: event.timestamp
                )
            )
        }
    }

    private func record(
        _ sample: ServerCapacitySample
    ) async {
        for rule in capacityRules {
            guard let value = rule.metric.value(
                in: sample
            ) else {
                continue
            }

            let key = BucketKey(
                ruleId: rule.id,
                scope: sample.serviceName
            )

            var state = capacityStates[key] ?? CapacityRuleState()

            let transition = state.apply(
                value,
                at: sample.timestamp,
                rule: rule
            )

            if let transition,
               let incident = state.incident {
                let detail = "\(rule.title): now \(rule.metric.describe(value)), "
                    + "peak \(rule.metric.describe(state.peak)); "
                    + "opens at \(rule.metric.describe(rule.openAt)) for \(Int(rule.sustainedFor)) s, "
                    + "recovers below \(rule.metric.describe(rule.recoverBelow)) for \(Int(rule.recoverAfter)) s"

                await send(
                    IncidentNotification(
                        kind: transition == .opened ? .opened : .recovered,
                        incidentId: incident,
                        ruleId: rule.id,
                        ruleTitle: rule.title,
                        serviceName: sample.serviceName,
                        scope: sample.serviceName,
                        openedAt: state.openedAt ?? sample.timestamp,
                        lastMatchedAt: state.lastAboveAt ?? sample.timestamp,
                        notifiedAt: sample.timestamp,
                        matchedCount: state.samplesAbove,
                        totalCount: state.samplesAbove,
                        ratio: rule.metric == .footprintBytes ? 0 : state.peak,
                        sampleRequestIds: [],
                        latestFailure: nil,
                        latestDetail: detail
                    )
                )

                if transition == .recovered {
                    state.reset()
                }
            }

            capacityStates[key] = state
        }
    }

    public func tick(
        now: Date = Date()
    ) async {
        // Spooled notifications that could not be delivered get their retries here.
        if let delivery = notifier as? IncidentDelivery {
            await delivery.retryPending(
                now: now
            )
        }

        let recoverable = active.values.filter {
            now.timeIntervalSince(
                $0.lastMatchedAt
            ) >= $0.rule.recoveryInterval
        }

        for incident in recoverable {
            active.removeValue(
                forKey: incident.key
            )

            buckets.removeValue(
                forKey: incident.key
            )

            await send(
                notification(
                    for: incident,
                    kind: .recovered,
                    now: now
                )
            )
        }
    }

    private func scopeValue(
        for scope: IncidentRuleScope,
        event: ServerEvent
    ) -> String {
        let service = event.serviceName

        switch event {
        case .request(let request):
            switch scope {
            case .service:
                return service

            case .route:
                return "\(service)|\(request.routePattern ?? request.path)"

            case .failure:
                return "\(service)|\(request.failure?.code ?? "status.\(request.status.code)")"

            case .dependency:
                return "\(service)|\(request.failure?.dependency ?? "unknown")"
            }

        case .refusal(let refusal):
            switch scope {
            case .service,
                 .dependency:
                return service

            case .route:
                return "\(service)|\(refusal.target ?? "-")"

            case .failure:
                return "\(service)|refusal.\(refusal.reason.rawValue)"
            }

        case .connection(let connection):
            switch scope {
            case .failure:
                return "\(service)|connection.\(Self.connectionKindName(connection.kind))"

            default:
                return service
            }

        case .capacity:
            return service

        case .outbound(let call):
            // Per upstream host, whatever the scope: one failing dependency, one incident.
            return "\(service)|\(call.host)"

        case .memoryPressure(let pressure):
            switch scope {
            case .failure:
                return "\(service)|memory-pressure.\(pressure.level.rawValue)"

            default:
                return service
            }

        case .load(let change):
            switch scope {
            case .failure:
                return "\(service)|load.\(change.to.rawValue)"

            default:
                return service
            }
        }
    }

    private static func requestId(
        of event: ServerEvent
    ) -> String? {
        guard case .request(let request) = event else {
            return nil
        }

        return request.requestId
    }

    private static func failure(
        of event: ServerEvent
    ) -> HTTPFailure? {
        guard case .request(let request) = event else {
            return nil
        }

        return request.failure
    }

    /// What happened, for incident mail. Never the client address: mail leaves the host.
    private static func detail(
        of event: ServerEvent
    ) -> String? {
        switch event {
        case .request(let request):
            // the route, so a service-wide incident says where it fails
            // (never the query: it can carry tokens, and mail leaves the host)
            let path = request.routePattern
                ?? String(request.path.prefix { $0 != "?" && $0 != "#" })
            var text = "\(request.method.rawValue) \(path) → \(request.status.code)"
            if let failure = request.failure {
                text += " (\(failure.code)"
                    + (failure.dependency.map { ", dependency \($0)" } ?? "")
                    + ")"
            }
            return text

        case .refusal(let refusal):
            let request = [
                refusal.method,
                refusal.target,
            ]
            .compactMap {
                $0
            }
            .joined(
                separator: " "
            )

            return "refused \(refusal.status.code) \(refusal.reason.rawValue)"
                + (request.isEmpty ? "" : " (\(request))")
                + ": \(refusal.detail)"

        case .connection(let connection):
            switch connection.kind {
            case .refusedAtCapacity(let maximum):
                return "connection refused: \(maximum) connections open"

            default:
                return "connection \(connectionKindName(connection.kind))"
            }

        case .capacity:
            return nil

        case .outbound(let call):
            let outcome = call.failure ?? "status \(call.status ?? 0)"
            return "\(call.method) \(call.url): \(outcome)"

        case .memoryPressure(let pressure):
            return "memory pressure \(pressure.level.rawValue); "
                + "process footprint \(pressure.footprintBytes / 1_048_576) MiB"

        case .load(let change):
            let reasons = change.reasons.isEmpty
                ? ""
                : " (" + change.reasons.joined(separator: ", ") + ")"

            return "load \(change.from.rawValue) -> \(change.to.rawValue)\(reasons)"
        }
    }

    private static func connectionKindName(
        _ kind: ServerConnectionEvent.Kind
    ) -> String {
        switch kind {
        case .refusedAtCapacity:
            return "refused-at-capacity"

        case .refusedPerClient:
            return "refused-per-client"

        case .refusedUnderLoad:
            return "refused-under-load"

        case .sendDeadline:
            return "send-deadline"

        case .sendFailed:
            return "send-failed"

        case .receiveFailed:
            return "receive-failed"
        }
    }

    private func evaluate(
        rule: IncidentRule,
        samples: [Sample]
    ) -> (
        triggered: Bool,
        matchedCount: Int,
        totalCount: Int,
        ratio: Double,
        sampleRequestIds: [String],
        latestFailure: HTTPFailure?,
        latestDetail: String?
    ) {
        let matched = samples.filter {
            $0.matched
        }

        let matchedCount = matched.count
        let totalCount = samples.count
        let ratio = totalCount == 0
            ? 0
            : Double(matchedCount) / Double(totalCount)

        let triggered: Bool

        switch rule.threshold {
        case .immediate:
            triggered = matchedCount >= 1

        case .count(let minimum):
            triggered = matchedCount >= minimum

        case .ratio(
            let minimumFailures,
            let minimumTotal,
            let minimumRatio
        ):
            triggered = matchedCount >= minimumFailures
                && totalCount >= minimumTotal
                && ratio >= minimumRatio
        }

        let requestIds = Array(
            matched
                .compactMap {
                    $0.requestId
                }
                .suffix(5)
        )

        let latestFailure = matched
            .reversed()
            .compactMap {
                $0.failure
            }
            .first

        let latestDetail = matched
            .reversed()
            .compactMap {
                $0.detail
            }
            .first

        return (
            triggered,
            matchedCount,
            totalCount,
            ratio,
            requestIds,
            latestFailure,
            latestDetail
        )
    }

    private func notification(
        for incident: ActiveIncident,
        kind: IncidentNotificationKind,
        now: Date
    ) -> IncidentNotification {
        IncidentNotification(
            kind: kind,
            incidentId: incident.id,
            ruleId: incident.rule.id,
            ruleTitle: incident.rule.title,
            serviceName: incident.serviceName,
            scope: incident.key.scope,
            openedAt: incident.openedAt,
            lastMatchedAt: incident.lastMatchedAt,
            notifiedAt: now,
            matchedCount: incident.matchedCount,
            totalCount: incident.totalCount,
            ratio: incident.ratio,
            sampleRequestIds: incident.sampleRequestIds,
            latestFailure: incident.latestFailure,
            latestDetail: incident.latestDetail
        )
    }

    private func send(
        _ notification: IncidentNotification
    ) async {
        do {
            try await notifier.notify(
                notification
            )
        } catch {
            diagnostics(
                "Notification failed for \(notification.incidentId): \(error.localizedDescription)"
            )
        }
    }
}
