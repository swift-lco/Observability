import Foundation

/// Subject and plain-text body of an incident mail, the same on every channel.
public enum IncidentMailContent {
    public static func subject(
        for notification: IncidentNotification
    ) -> String {
        let prefix: String

        switch notification.kind {
        case .opened:
            prefix = "ALERT"

        case .recovered:
            prefix = "RECOVERED"

        case .notice:
            prefix = "NOTICE"

        case .digest:
            prefix = "DIGEST"
        }

        return "[\(prefix)] \(notification.serviceName): \(notification.ruleTitle)"
    }

    public static func body(
        for notification: IncidentNotification
    ) -> String {
        if notification.kind == .digest {
            return (notification.latestDetail ?? "")
                + (notification.deliveryNote.map { "\n\nDelivery: \($0)" } ?? "")
        }

        var lines: [String] = [
            "Incident: \(notification.incidentId.uuidString)",
            "State: \(notification.kind.rawValue)",
            "Service: \(notification.serviceName)",
            "Rule: \(notification.ruleId)",
            "Scope: \(notification.scope)",
            "Opened: \(notification.openedAt.formatted(.iso8601))",
            "Last match: \(notification.lastMatchedAt.formatted(.iso8601))",
            "Matched: \(notification.matchedCount)",
            "Observed: \(notification.totalCount)",
            "Ratio: \(String(format: "%.2f%%", notification.ratio * 100))",
        ]

        if let detail = notification.latestDetail {
            lines.append(
                "Latest: \(detail)"
            )
        }

        if !notification.sampleRequestIds.isEmpty {
            lines.append(
                "Request IDs: \(notification.sampleRequestIds.joined(separator: ", "))"
            )
        }

        if let failure = notification.latestFailure {
            lines.append(contentsOf: [
                "Failure code: \(failure.code)",
                "Failure kind: \(failure.kind.rawValue)",
                "Failure severity: \(failure.severity.rawValue)",
                "Dependency: \(failure.dependency ?? "-")",
                "Retryable: \(failure.retryable.map(String.init) ?? "-")",
                "Details: \(failure.message)",
            ])
        }

        if let note = notification.deliveryNote {
            lines.append(
                "Delivery: \(note)"
            )
        }

        return lines.joined(
            separator: "\n"
        )
    }
}
