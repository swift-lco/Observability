import TestFlows

@main
enum ObservabilityTestFlowMain {
    static func main() async {
        await TestFlowCLI.run(
            suite: ObservabilityFlowSuite.self,
            arguments: CommandLine.arguments
        )
    }
}

enum ObservabilityFlowSuite: TestFlowRegistry {
    static let title = "Observability Test Flows"

    static let flows: [TestFlow] = [
        incidentRulesServerEventsFlow,
        heldSubmissionsFlow,
        incidentDeliveryFlow,
        serviceDigestFlow,
        clientPseudonymsFlow,
    ]
}
