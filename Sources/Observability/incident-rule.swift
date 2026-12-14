import Foundation
import HTTP
import Server

public enum IncidentRuleScope: String, Sendable, Codable {
    case service
    case route
    case failure
    case dependency
}

public enum IncidentRuleMatch: Sendable {
    case statusFamily(HTTPStatusFamily)
    case statusCodes(ClosedRange<Int>)
    case failureKinds(Set<HTTPFailureKind>)
    case failureSeverities(Set<HTTPFailureSeverity>)

    /// Requests the connection handler refused for one of these reasons.
    case refusalReasons(Set<ServerRefusal.Reason>)

    /// Connections refused because `maxConnections` were open.
    case connectionsRefusedAtCapacity

    /// Responses the client did not take before the send deadline.
    case sendDeadlines

    /// The system reported memory pressure at or above this level.
    case memoryPressure(atLeast: ServerMemoryPressureLevel)

    /// Admission control entered this load level or a higher one (`ServerAdmission`).
    case load(atLeast: ServerLoadLevel)

    /// Outbound calls that got no response or a 5xx.
    case outboundFailures

    /// Outbound calls to one of these hosts that got no response or a 5xx:
    /// one dependency watched more strictly than the rest.
    case outboundFailuresTo(hosts: Set<String>)

    /// Responses a handler tagged with one of these failure codes
    /// (`HTTPResponse.reporting`), whatever their status: the routes that
    /// matter enough to be named.
    case failureCodes(Set<String>)

    func matches(
        _ event: ServerEvent
    ) -> Bool {
        switch self {
        case .statusFamily(let family):
            return event.status?.family == family

        case .statusCodes(let codes):
            guard let status = event.status else {
                return false
            }

            return codes.contains(
                status.code
            )

        case .failureKinds(let kinds):
            guard case .request(let request) = event,
                  let failure = request.failure
            else {
                return false
            }

            return kinds.contains(
                failure.kind
            )

        case .failureSeverities(let severities):
            guard case .request(let request) = event,
                  let failure = request.failure
            else {
                return false
            }

            return severities.contains(
                failure.severity
            )

        case .refusalReasons(let reasons):
            guard case .refusal(let refusal) = event else {
                return false
            }

            return reasons.contains(
                refusal.reason
            )

        case .connectionsRefusedAtCapacity:
            guard case .connection(let connection) = event,
                  case .refusedAtCapacity = connection.kind
            else {
                return false
            }

            return true

        case .sendDeadlines:
            guard case .connection(let connection) = event else {
                return false
            }

            return connection.kind == .sendDeadline

        case .memoryPressure(let minimum):
            guard case .memoryPressure(let pressure) = event else {
                return false
            }

            return pressure.level >= minimum

        case .load(let minimum):
            guard case .load(let change) = event else {
                return false
            }

            return change.to >= minimum
                && change.to > change.from

        case .outboundFailures:
            guard case .outbound(let call) = event else {
                return false
            }

            return call.failed

        case .outboundFailuresTo(let hosts):
            guard case .outbound(let call) = event else {
                return false
            }

            return call.failed
                && hosts.contains(call.host)

        case .failureCodes(let codes):
            guard case .request(let request) = event,
                  let failure = request.failure
            else {
                return false
            }

            return codes.contains(
                failure.code
            )
        }
    }
}

public enum IncidentRuleThreshold: Sendable {
    case immediate
    case count(Int)
    case ratio(
        minimumFailures: Int,
        minimumTotal: Int,
        minimumRatio: Double
    )
}

public struct IncidentRule: Sendable {
    public let id: String
    public let title: String
    public let scope: IncidentRuleScope
    public let match: IncidentRuleMatch
    public let threshold: IncidentRuleThreshold
    public let window: TimeInterval
    public let recoveryInterval: TimeInterval

    public init(
        id: String,
        title: String,
        scope: IncidentRuleScope,
        match: IncidentRuleMatch,
        threshold: IncidentRuleThreshold,
        window: TimeInterval,
        recoveryInterval: TimeInterval
    ) {
        self.id = id
        self.title = title
        self.scope = scope
        self.match = match
        self.threshold = threshold
        self.window = window
        self.recoveryInterval = recoveryInterval
    }
}

public extension Array where Element == IncidentRule {
    static var standardAPI: [IncidentRule] {
        [
            .init(
                id: "http.server-errors.repeated",
                title: "Repeated HTTP server errors",
                scope: .service,
                match: .statusFamily(.serverError),
                threshold: .count(3),
                window: 120,
                recoveryInterval: 600
            ),
            .init(
                id: "http.rate-limit.spike",
                title: "HTTP rate-limit spike",
                scope: .route,
                match: .statusCodes(429...429),
                threshold: .count(20),
                window: 300,
                recoveryInterval: 600
            ),
            .init(
                id: "http.operational-failure.repeated",
                title: "Repeated operational dependency failure",
                scope: .dependency,
                match: .failureKinds([
                    .dependency,
                    .database,
                    .tls,
                    .configuration
                ]),
                threshold: .count(2),
                window: 120,
                recoveryInterval: 600
            ),
            .init(
                id: "server.buffer-budget.refusing",
                title: "Requests refused: shared request buffer full",
                scope: .service,
                match: .refusalReasons([
                    .bufferBudget
                ]),
                threshold: .immediate,
                window: 60,
                recoveryInterval: 600
            ),
            .init(
                id: "server.connections.refused",
                title: "Connections refused: maxConnections reached",
                scope: .service,
                match: .connectionsRefusedAtCapacity,
                threshold: .immediate,
                window: 60,
                recoveryInterval: 600
            ),
            .init(
                id: "server.refusals.spike",
                title: "Spike in refused requests",
                scope: .failure,
                match: .refusalReasons(
                    Set(ServerRefusal.Reason.allCases)
                        .subtracting([.bufferBudget])
                ),
                threshold: .count(20),
                window: 300,
                recoveryInterval: 600
            ),
            .init(
                id: "server.timeouts.spike",
                title: "Spike in client timeouts",
                scope: .service,
                match: .refusalReasons([
                    .headerTimeout,
                    .contentTimeout
                ]),
                threshold: .count(10),
                window: 300,
                recoveryInterval: 600
            ),
            .init(
                id: "server.send-deadlines.spike",
                title: "Clients not receiving responses (send deadline)",
                scope: .service,
                match: .sendDeadlines,
                threshold: .count(5),
                window: 300,
                recoveryInterval: 600
            ),
            .init(
                id: "server.load.critical",
                title: "Shedding load: new connections and requests refused",
                scope: .service,
                match: .load(
                    atLeast: .critical
                ),
                threshold: .immediate,
                window: 60,
                recoveryInterval: 900
            ),
            .init(
                id: "server.load.pressure",
                title: "Under load pressure: per-client limits reduced",
                scope: .service,
                match: .load(
                    atLeast: .pressure
                ),
                threshold: .immediate,
                window: 60,
                recoveryInterval: 900
            ),
            .init(
                id: "server.memory.pressure-critical",
                title: "Host memory pressure critical",
                scope: .service,
                match: .memoryPressure(
                    atLeast: .critical
                ),
                threshold: .immediate,
                window: 60,
                recoveryInterval: 900
            ),
            .init(
                id: "server.memory.pressure-warning",
                title: "Host memory pressure warning",
                scope: .service,
                match: .memoryPressure(
                    atLeast: .warning
                ),
                threshold: .immediate,
                window: 60,
                recoveryInterval: 900
            ),
            .init(
                id: "http.server-errors.ratio",
                title: "Elevated HTTP server-error ratio",
                scope: .service,
                match: .statusFamily(.serverError),
                threshold: .ratio(
                    minimumFailures: 10,
                    minimumTotal: 20,
                    minimumRatio: 0.10
                ),
                window: 300,
                recoveryInterval: 600
            ),
            .init(
                id: "dependency.calls.failing",
                title: "Calls to a dependency failing",
                scope: .dependency,
                match: .outboundFailures,
                threshold: .count(3),
                window: 120,
                recoveryInterval: 600
            ),
            .init(
                id: "http.failure.critical",
                title: "Critical operational failure",
                scope: .failure,
                match: .failureSeverities([
                    .critical
                ]),
                threshold: .immediate,
                window: 60,
                recoveryInterval: 600
            )
        ]
    }
}
