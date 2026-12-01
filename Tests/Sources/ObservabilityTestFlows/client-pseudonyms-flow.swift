import Foundation
import Observability
import TestFlows

extension ObservabilityFlowSuite {
    static let clientPseudonymsFlow = TestFlow(
        "observability.client-pseudonyms",
        title: "One client, one pseudonym in every service; lookup only from the vault; rotation optional",
        tags: [
            "observability",
            "privacy",
            "regression",
        ]
    ) {
        Step("services sharing a key give the same pseudonym, and each vault resolves it") {
            let directory = URL(
                fileURLWithPath: NSTemporaryDirectory(),
                isDirectory: true
            )
            .appendingPathComponent(
                "pseudonym-tests-\(UUID().uuidString)",
                isDirectory: true
            )

            let key = Data("shared-host-key".utf8)

            let connector = ClientPseudonyms(
                key: key,
                service: "connector",
                directory: directory.appendingPathComponent("connector/clients", isDirectory: true)
            )

            let captcher = ClientPseudonyms(
                key: key,
                service: "captcher",
                directory: directory.appendingPathComponent("captcher/clients", isDirectory: true)
            )

            let fromConnector = await connector.pseudonym(
                for: "203.0.113.7"
            )

            let fromCaptcher = await captcher.pseudonym(
                for: "203.0.113.7"
            )

            try Expect.equal(
                fromConnector,
                fromCaptcher,
                "pseudonyms.same-across-services"
            )

            try Expect.true(
                fromConnector.hasPrefix("network:") && !fromConnector.contains("203.0.113.7"),
                "pseudonyms.no-address"
            )

            let resolved = await connector.address(
                of: fromConnector
            )

            try Expect.equal(
                resolved,
                "203.0.113.7",
                "pseudonyms.vault-lookup"
            )

            let restarted = ClientPseudonyms(
                key: key,
                service: "connector",
                directory: directory.appendingPathComponent("connector/clients", isDirectory: true)
            )

            let afterRestart = await restarted.address(
                of: fromConnector
            )

            try Expect.equal(
                afterRestart,
                "203.0.113.7",
                "pseudonyms.survive-restart"
            )

            let list = await connector.pseudonyms(
                forCommaSeparated: "203.0.113.7, 198.51.100.4"
            )

            try Expect.true(
                list.hasPrefix(fromConnector + ",network:"),
                "pseudonyms.list"
            )
        }

        Step("with rotation, the same client gets a different pseudonym in the next period") {
            let directory = URL(
                fileURLWithPath: NSTemporaryDirectory(),
                isDirectory: true
            )
            .appendingPathComponent(
                "pseudonym-rotation-\(UUID().uuidString)",
                isDirectory: true
            )

            let start = Date(
                timeIntervalSince1970: 1_800_000_000
            )

            let pseudonyms = ClientPseudonyms(
                key: Data("k".utf8),
                service: "svc",
                directory: directory,
                rotation: 86_400,
                now: start
            )

            let today = await pseudonyms.pseudonym(
                for: "203.0.113.7",
                now: start
            )

            let sameDay = await pseudonyms.pseudonym(
                for: "203.0.113.7",
                now: start.addingTimeInterval(60)
            )

            let nextDay = await pseudonyms.pseudonym(
                for: "203.0.113.7",
                now: start.addingTimeInterval(86_400)
            )

            try Expect.equal(
                today,
                sameDay,
                "rotation.stable-within-period"
            )

            try Expect.true(
                today != nextDay,
                "rotation.new-period-new-pseudonym"
            )
        }
    }
}
