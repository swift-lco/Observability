import Foundation
import Server

/// A value read from each `ServerCapacitySample`.
public enum CapacityMetric: Sendable, Hashable {
    /// Peak buffer reservation over `ServerLimits.maximumBufferedBytes`, 0...1.
    case bufferUtilization

    /// Peak open connections over `maxConnections`, 0...1.
    case connectionUtilization

    /// This process's physical footprint, in bytes.
    case footprintBytes

    /// Share of host memory not available, 0...1.
    case hostMemoryInUse

    /// The value for `sample`; nil when the sample has no limit to compare with.
    public func value(
        in sample: ServerCapacitySample
    ) -> Double? {
        switch self {
        case .bufferUtilization:
            return sample.buffer.peakUtilization

        case .connectionUtilization:
            return sample.connections.peakUtilization

        case .footprintBytes:
            return Double(
                sample.process.footprintBytes
            )

        case .hostMemoryInUse:
            guard sample.system.totalBytes > 0 else {
                return nil
            }

            return 1 - Double(sample.system.availableBytes) / Double(sample.system.totalBytes)
        }
    }

    /// `92 %` or `1.2 GiB`.
    func describe(
        _ value: Double
    ) -> String {
        switch self {
        case .footprintBytes:
            return String(
                format: "%.1f MiB",
                value / 1_048_576
            )

        default:
            return String(
                format: "%.0f %%",
                value * 100
            )
        }
    }
}

/// Opens an incident when a capacity metric stays at or above `openAt` for
/// `sustainedFor`, and recovers it once the metric stays below `recoverBelow` for
/// `recoverAfter`. The gap between the two levels keeps an incident from flapping
/// around one threshold.
public struct CapacityRule: Sendable {
    public let id: String
    public let title: String
    public let metric: CapacityMetric
    public let openAt: Double
    public let sustainedFor: TimeInterval
    public let recoverBelow: Double
    public let recoverAfter: TimeInterval

    public init(
        id: String,
        title: String,
        metric: CapacityMetric,
        openAt: Double,
        sustainedFor: TimeInterval,
        recoverBelow: Double,
        recoverAfter: TimeInterval
    ) {
        self.id = id
        self.title = title
        self.metric = metric
        self.openAt = openAt
        self.sustainedFor = max(
            0,
            sustainedFor
        )
        self.recoverBelow = min(
            recoverBelow,
            openAt
        )
        self.recoverAfter = max(
            0,
            recoverAfter
        )
    }

    /// A ceiling on one service's footprint; set per service from observed peaks.
    public static func footprintCeiling(
        bytes: Int,
        sustainedFor: TimeInterval = 300,
        recoverBelowFraction: Double = 0.85,
        recoverAfter: TimeInterval = 600
    ) -> Self {
        Self(
            id: "server.memory.footprint",
            title: "Process memory above its ceiling",
            metric: .footprintBytes,
            openAt: Double(bytes),
            sustainedFor: sustainedFor,
            recoverBelow: Double(bytes) * recoverBelowFraction,
            recoverAfter: recoverAfter
        )
    }
}

public extension Array where Element == CapacityRule {
    /// Buffer and connections ≥ 90 % for 2 min (recover < 75 % for 10 min); host
    /// memory ≥ 95 % in use for 5 min (recover < 85 % for 10 min). No footprint
    /// ceiling: that is per service (`CapacityRule.footprintCeiling`).
    static var standard: [CapacityRule] {
        [
            .init(
                id: "server.buffer-budget.high",
                title: "Shared request buffer nearly full",
                metric: .bufferUtilization,
                openAt: 0.90,
                sustainedFor: 120,
                recoverBelow: 0.75,
                recoverAfter: 600
            ),
            .init(
                id: "server.connections.high",
                title: "Open connections near maxConnections",
                metric: .connectionUtilization,
                openAt: 0.90,
                sustainedFor: 120,
                recoverBelow: 0.75,
                recoverAfter: 600
            ),
            .init(
                id: "server.host-memory.high",
                title: "Host memory nearly exhausted",
                metric: .hostMemoryInUse,
                openAt: 0.95,
                sustainedFor: 300,
                recoverBelow: 0.85,
                recoverAfter: 600
            ),
        ]
    }
}

/// Per-rule, per-service state of a capacity rule.
struct CapacityRuleState: Sendable {
    var aboveSince: Date?
    var belowSince: Date?
    var samplesAbove = 0
    var peak = 0.0
    var incident: UUID?
    var openedAt: Date?
    var lastAboveAt: Date?
}

enum CapacityRuleTransition: Sendable {
    case opened
    case recovered
}

extension CapacityRuleState {
    /// Applies one value; returns a transition when the incident opens or recovers.
    mutating func apply(
        _ value: Double,
        at timestamp: Date,
        rule: CapacityRule
    ) -> CapacityRuleTransition? {
        if incident == nil {
            guard value >= rule.openAt else {
                aboveSince = nil
                samplesAbove = 0
                peak = 0
                return nil
            }

            let since = aboveSince ?? timestamp
            aboveSince = since
            samplesAbove += 1
            peak = max(peak, value)
            lastAboveAt = timestamp

            guard timestamp.timeIntervalSince(since) >= rule.sustainedFor else {
                return nil
            }

            incident = UUID()
            openedAt = since
            belowSince = nil

            return .opened
        }

        guard value < rule.recoverBelow else {
            belowSince = nil
            peak = max(peak, value)

            if value >= rule.openAt {
                samplesAbove += 1
                lastAboveAt = timestamp
            }

            return nil
        }

        let since = belowSince ?? timestamp
        belowSince = since

        guard timestamp.timeIntervalSince(since) >= rule.recoverAfter else {
            return nil
        }

        return .recovered
    }

    mutating func reset() {
        self = CapacityRuleState()
    }
}
