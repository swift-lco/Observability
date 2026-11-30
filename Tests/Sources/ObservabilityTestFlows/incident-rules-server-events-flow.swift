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

private func capacity(
    bufferPeak: Int,
    at seconds: Double,
    start: Date,
    footprint: Int = 64 * 1_048_576
) -> ServerEvent {
    .capacity(
        ServerCapacitySample(
            serviceName: "svc",
            timestamp: start.addingTimeInterval(
                seconds
            ),
            interval: .seconds(15),
            buffer: ServerGauge(
                current: bufferPeak,
                peak: bufferPeak,
                maximum: 100
            ),
            connections: ServerGauge(
                current: 1,
                peak: 1,
                maximum: 1_024
            ),
            refusedConnections: 0,
            pendingOperations: 0,
            process: ServerProcessMemory(
                footprintBytes: footprint,
                lifetimePeakBytes: footprint
            ),
            system: ServerSystemMemory(
                totalBytes: 16 * 1_073_741_824,
                availableBytes: 8 * 1_073_741_824,
                pressure: .normal
            ),
            uptime: .seconds(seconds)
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

                Step("capacity rules open after the sustain time and recover only below the lower level") {
            let recorder = NotificationRecorder()

            let monitor = IncidentMonitor(
                rules: [],
                capacityRules: .standard,
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            let start = Date()

            func budget() -> [IncidentNotification] {
                recorder.all.filter {
                    $0.ruleId == "server.buffer-budget.high"
                }
            }

            // 95 % from t=0; the rule needs 120 s above 90 %.
            for seconds in stride(from: 0.0, through: 105, by: 15) {
                await monitor.record(
                    capacity(
                        bufferPeak: 95,
                        at: seconds,
                        start: start
                    )
                )
            }

            try Expect.true(
                budget().isEmpty,
                "capacity.not-before-sustained"
            )

            await monitor.record(
                capacity(
                    bufferPeak: 95,
                    at: 120,
                    start: start
                )
            )

            try Expect.equal(
                budget().map(\.kind),
                [.opened],
                "capacity.opened-after-sustained"
            )

            // Between the levels (80 %): stays open for as long as it lasts.
            for seconds in stride(from: 135.0, through: 1_200, by: 15) {
                await monitor.record(
                    capacity(
                        bufferPeak: 80,
                        at: seconds,
                        start: start
                    )
                )
            }

            try Expect.equal(
                budget().count,
                1,
                "capacity.no-recovery-between-levels"
            )

            // Below 75 % from t=1215; recovery needs 600 s below.
            for seconds in stride(from: 1_215.0, through: 1_800, by: 15) {
                await monitor.record(
                    capacity(
                        bufferPeak: 50,
                        at: seconds,
                        start: start
                    )
                )
            }

            try Expect.equal(
                budget().map(\.kind),
                [.opened],
                "capacity.not-recovered-early"
            )

            await monitor.record(
                capacity(
                    bufferPeak: 50,
                    at: 1_815,
                    start: start
                )
            )

            try Expect.equal(
                budget().map(\.kind),
                [.opened, .recovered],
                "capacity.recovered"
            )

            try Expect.equal(
                Set(budget().map(\.incidentId)).count,
                1,
                "capacity.same-incident"
            )
        }

        Step("a footprint ceiling is per service and in bytes") {
            let recorder = NotificationRecorder()

            let monitor = IncidentMonitor(
                rules: [],
                capacityRules: [
                    .footprintCeiling(
                        bytes: 100 * 1_048_576,
                        sustainedFor: 0
                    )
                ],
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            await monitor.record(
                capacity(
                    bufferPeak: 0,
                    at: 0,
                    start: Date(),
                    footprint: 150 * 1_048_576
                )
            )

            try Expect.true(
                recorder.all.contains {
                    $0.ruleId == "server.memory.footprint"
                        && ($0.latestDetail ?? "").contains("150.0 MiB")
                },
                "capacity.footprint"
            )
        }

        Step("capacity samples do not dilute request ratios") {
            let recorder = NotificationRecorder()

            let monitor = IncidentMonitor(
                rules: .standardAPI,
                capacityRules: [],
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            let start = Date()

            for index in 0..<100 {
                await monitor.record(
                    capacity(
                        bufferPeak: 0,
                        at: Double(index),
                        start: start
                    )
                )
            }

            for index in 0..<20 {
                await monitor.record(
                    .request(
                        HTTPActivityEvent(
                            serviceName: "svc",
                            timestamp: start.addingTimeInterval(
                                100 + Double(index)
                            ),
                            method: .get,
                            path: "/x",
                            status: index < 4 ? .internalServerError : .ok,
                            clientDescription: nil,
                            requestId: nil,
                            userAgent: nil,
                            duration: nil
                        )
                    )
                )
            }

            let ratio = recorder.all.first {
                $0.ruleId == "http.server-errors.ratio"
            }

            try Expect.true(
                ratio == nil,
                "ratio.below-minimum-failures"
            )

            for index in 0..<10 {
                await monitor.record(
                    .request(
                        HTTPActivityEvent(
                            serviceName: "svc",
                            timestamp: start.addingTimeInterval(
                                130 + Double(index)
                            ),
                            method: .get,
                            path: "/x",
                            status: .internalServerError,
                            clientDescription: nil,
                            requestId: nil,
                            userAgent: nil,
                            duration: nil
                        )
                    )
                )
            }

            let opened = recorder.all.first {
                $0.ruleId == "http.server-errors.ratio"
            }

            try Expect.equal(
                opened?.totalCount,
                // Opens at the 10th failure: 4 + 6 among 26 requests. The 100
                // capacity samples would make it 126.
                26,
                "ratio.total-counts-requests-only"
            )
        }

        Step("three failed calls to one dependency open one incident for that host") {
            let recorder = NotificationRecorder()

            let monitor = IncidentMonitor(
                rules: .standardAPI,
                capacityRules: [],
                notifier: recorder.notifier,
                diagnostics: { _ in }
            )

            let start = Date()

            func call(
                _ host: String,
                status: Int?,
                at seconds: Double
            ) -> ServerEvent {
                .outbound(
                    ServerOutboundEvent(
                        serviceName: "connector",
                        timestamp: start.addingTimeInterval(
                            seconds
                        ),
                        method: "POST",
                        url: "https://\(host)/dataman/v2/leads",
                        host: host,
                        status: status,
                        failure: status == nil ? "timed out" : nil,
                        duration: .seconds(1)
                    )
                )
            }

            await monitor.record(call("malinois.lan", status: 503, at: 0))
            await monitor.record(call("malinois.lan", status: 200, at: 1))
            await monitor.record(call("malinois.lan", status: nil, at: 2))
            await monitor.record(call("api.example.com", status: 500, at: 3))

            try Expect.true(
                !recorder.all.contains { $0.ruleId == "dependency.calls.failing" },
                "outbound.below-threshold"
            )

            await monitor.record(call("malinois.lan", status: 502, at: 4))

            let opened = recorder.all.filter {
                $0.ruleId == "dependency.calls.failing"
            }

            try Expect.equal(
                opened.map(\.scope),
                [
                    "connector|malinois.lan"
                ],
                "outbound.incident-per-host"
            )

            try Expect.true(
                opened.first?.latestDetail?.contains("POST https://malinois.lan/dataman/v2/leads: status 502") == true,
                "outbound.detail"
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
