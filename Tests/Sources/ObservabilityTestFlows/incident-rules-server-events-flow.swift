import Foundation
import HTTP
import Observability
import os
import Server
import TestFlows

private final class NotificationRecorder: Sendable {
    private let notifications = OSAllocatedUnfairLock(
        initialState: [IncidentNotification]()
    )

    var notifier: ClosureIncidentNotifier {
        ClosureIncidentNotifier { [self] notification in
            notifications.withLock {
                $0.append(
                    notification
                )
            }
        }
    }

    var all: [IncidentNotification] {
        notifications.withLock {
            $0
        }
    }
}

private func refusal(
    _ reason: ServerRefusal.Reason,
    status: HTTPStatus = .badRequest,
    at timestamp: Date = Date()
) -> ServerEvent {
    .refusal(
        ServerRefusal(
            serviceName: "svc",
            timestamp: timestamp,
            status: status,
            reason: reason,
            method: "POST",
            target: "/upload",
            client: "203.0.113.7",
            detail: "detail"
        )
    )
}

extension ObservabilityFlowSuite {
    static let incidentRulesServerEventsFlow = TestFlow(
        "observability.incident-rules.server-events",
        title: "Refusals and capacity events open incidents; mail carries no client address",
        tags: [
            "observability",
            "regression",
        ]
    ) {
        Step("one buffer-budget refusal opens an incident immediately") {
            let recorder = NotificationRecorder()

            let monitor = IncidentMonitor(
                rules: .standardAPI,
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            await monitor.record(
                refusal(
                    .bufferBudget,
                    status: .serviceUnavailable
                )
            )

            let opened = recorder.all.filter {
                $0.kind == .opened
            }

            try Expect.true(
                opened.contains {
                    $0.ruleId == "server.buffer-budget.refusing"
                },
                "rules.budget.opened"
            )

            try Expect.true(
                opened.allSatisfy {
                    !($0.latestDetail ?? "").contains(
                        "203.0.113.7"
                    )
                },
                "rules.budget.no-client-in-mail"
            )

            try Expect.true(
                opened.contains {
                    ($0.latestDetail ?? "").contains(
                        "bufferBudget"
                    )
                },
                "rules.budget.detail"
            )
        }

        Step("connections refused at capacity open an incident") {
            let recorder = NotificationRecorder()

            let monitor = IncidentMonitor(
                rules: .standardAPI,
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            await monitor.record(
                .connection(
                    ServerConnectionEvent(
                        serviceName: "svc",
                        timestamp: Date(),
                        kind: .refusedAtCapacity(
                            maximum: 1024
                        ),
                        client: "10.0.0.1"
                    )
                )
            )

            try Expect.true(
                recorder.all.contains {
                    $0.ruleId == "server.connections.refused"
                },
                "rules.capacity.opened"
            )
        }

        Step("memory pressure opens an incident; capacity samples alone do not") {
            let recorder = NotificationRecorder()

            let monitor = IncidentMonitor(
                rules: .standardAPI,
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            await monitor.record(
                .memoryPressure(
                    ServerMemoryPressure(
                        serviceName: "svc",
                        timestamp: Date(),
                        level: .critical,
                        footprintBytes: 64 * 1_048_576
                    )
                )
            )

            try Expect.true(
                recorder.all.contains {
                    $0.ruleId == "server.memory.pressure-critical"
                        && ($0.latestDetail ?? "").contains("critical")
                },
                "rules.pressure.critical"
            )
        }

                Step("ordinary refusals open an incident only past the spike threshold") {
            let recorder = NotificationRecorder()

            let monitor = IncidentMonitor(
                rules: .standardAPI,
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            let start = Date()

            for index in 0..<19 {
                await monitor.record(
                    refusal(
                        .framing,
                        at: start.addingTimeInterval(
                            Double(index)
                        )
                    )
                )
            }

            try Expect.false(
                recorder.all.contains {
                    $0.ruleId == "server.refusals.spike"
                },
                "rules.spike.below-threshold"
            )

            await monitor.record(
                refusal(
                    .framing,
                    at: start.addingTimeInterval(
                        20
                    )
                )
            )

            try Expect.true(
                recorder.all.contains {
                    $0.ruleId == "server.refusals.spike"
                },
                "rules.spike.at-threshold"
            )
        }
    }
}
