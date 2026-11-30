import Foundation
import HTTP

public enum IncidentNotificationKind: String, Sendable, Codable {
    case opened
    case recovered

    /// Not an incident: a service announcing itself (start, restart, configuration).
    case notice

    /// The daily digest of every service on a host; its absence means the
    /// pipeline is broken.
    case digest
}

public struct IncidentNotification: Sendable, Codable, Equatable {
    public let kind: IncidentNotificationKind
    public let incidentId: UUID
    public let ruleId: String
    public let ruleTitle: String
    public let serviceName: String
    public let scope: String
    public let openedAt: Date
    public let lastMatchedAt: Date
    public let notifiedAt: Date
    public let matchedCount: Int
    public let totalCount: Int
    public let ratio: Double
    public let sampleRequestIds: [String]
    public let latestFailure: HTTPFailure?

    /// The latest matching refusal or connection event, without client addresses.
    public let latestDetail: String?

    /// Set by `IncidentDelivery` when a notification goes out late: when it was
    /// first queued and through which channels it failed before.
    public var deliveryNote: String?

    public init(
        kind: IncidentNotificationKind,
        incidentId: UUID,
        ruleId: String,
        ruleTitle: String,
        serviceName: String,
        scope: String,
        openedAt: Date,
        lastMatchedAt: Date,
        notifiedAt: Date,
        matchedCount: Int,
        totalCount: Int,
        ratio: Double,
        sampleRequestIds: [String],
        latestFailure: HTTPFailure?,
        latestDetail: String? = nil
    ) {
        self.kind = kind
        self.incidentId = incidentId
        self.ruleId = ruleId
        self.ruleTitle = ruleTitle
        self.serviceName = serviceName
        self.scope = scope
        self.openedAt = openedAt
        self.lastMatchedAt = lastMatchedAt
        self.notifiedAt = notifiedAt
        self.matchedCount = matchedCount
        self.totalCount = totalCount
        self.ratio = ratio
        self.sampleRequestIds = sampleRequestIds
        self.latestFailure = latestFailure
        self.latestDetail = latestDetail
    }
}
