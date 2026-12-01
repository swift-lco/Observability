import Foundation

public enum MessagesIncidentNotifierError: Error, LocalizedError, Equatable {
    case failed(status: Int32, message: String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .failed(let status, let message):
            return "osascript exited \(status): \(message)"

        case .timedOut:
            return "osascript did not finish in time"
        }
    }
}

/// Sends a short alert as an iMessage from this Mac, by scripting Messages.
///
/// macOS has no public API for sending iMessages, so this runs `osascript`
/// against Messages' scripting dictionary. Requirements on the host: a logged-in
/// GUI session with Messages signed in, and Automation permission for the
/// process (or its parent) to control Messages. Delivery is not confirmed:
/// this is an escalation next to mail, never a replacement.
public struct MessagesIncidentNotifier: IncidentNotifier {
    /// Phone number or Apple ID that receives the message.
    public let recipient: String
    public let timeout: Duration

    /// The script receives recipient and text as arguments; neither is spliced
    /// into the script source.
    static let script = """
    on run argv
        set targetHandle to item 1 of argv
        set messageText to item 2 of argv
        tell application "Messages"
            set targetService to 1st account whose service type = iMessage
            set targetBuddy to participant targetHandle of targetService
            send messageText to targetBuddy
        end tell
    end run
    """

    public init(
        recipient: String,
        timeout: Duration = .seconds(20)
    ) {
        self.recipient = recipient
        self.timeout = timeout
    }

    /// The message text: subject, then the latest detail, cut to 600 characters.
    public static func text(
        for notification: IncidentNotification
    ) -> String {
        let subject = IncidentMailContent.subject(
            for: notification
        )

        let detail = notification.latestDetail.map {
            "\n" + $0
        } ?? ""

        return String(
            (subject + detail).prefix(
                600
            )
        )
    }

    public func notify(
        _ notification: IncidentNotification
    ) async throws {
        let process = Process()
        process.executableURL = URL(
            fileURLWithPath: "/usr/bin/osascript"
        )
        process.arguments = [
            "-e",
            Self.script,
            recipient,
            Self.text(
                for: notification
            ),
        ]

        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = Pipe()

        try process.run()

        let deadline = ContinuousClock.now.advanced(
            by: timeout
        )

        while process.isRunning {
            guard ContinuousClock.now < deadline else {
                process.terminate()
                throw MessagesIncidentNotifierError.timedOut
            }

            try await Task.sleep(
                for: .milliseconds(100)
            )
        }

        guard process.terminationStatus == 0 else {
            let message = String(
                decoding: errors.fileHandleForReading.readDataToEndOfFile(),
                as: UTF8.self
            )
            .trimmingCharacters(
                in: .whitespacesAndNewlines
            )

            throw MessagesIncidentNotifierError.failed(
                status: process.terminationStatus,
                message: message
            )
        }
    }
}
