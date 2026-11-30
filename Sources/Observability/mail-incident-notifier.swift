import Foundation
import Mail
import MailFrame
import SMTP

public enum MailIncidentNotifierError: Error, LocalizedError, Equatable {
    case configurationMissing(String)
    case configurationInvalid(file: String, message: String)
    case accountMissing(String)
    case accountCannotSend(String)
    case invalidRecipient(String)

    public var errorDescription: String? {
        switch self {
        case .configurationMissing(let directory):
            return "No mail configuration at \(directory)"

        case .configurationInvalid(let file, let message):
            return "Mail configuration \(file) is invalid: \(message)"

        case .accountMissing(let account):
            return "Mail account '\(account)' is not configured"

        case .accountCannotSend(let account):
            return "Mail account '\(account)' has no usable SMTP server"

        case .invalidRecipient(let recipient):
            return "Invalid incident recipient: \(recipient)"
        }
    }
}

/// Sends incident mail straight over SMTP with an account from the host's Mail
/// configuration (`.config/mail/` in each root), independent of mailer/v2.
///
/// The configuration is read on every send, so a fixed config file or password
/// takes effect without a restart.
public struct MailIncidentNotifier: IncidentNotifier {
    public let account: String
    public let recipients: [String]
    private let configuration: @Sendable () -> MailConfiguration.State

    public init(
        account: String = "alerts",
        recipients: [String],
        configuration: @escaping @Sendable () -> MailConfiguration.State = {
            MailConfiguration.state()
        }
    ) {
        self.account = account
        self.recipients = recipients
        self.configuration = configuration
    }

    /// Whether a send could go out now: configuration loaded, account present with
    /// an SMTP server, and its login resolvable. Nil when ready, else why not.
    /// Connects to nothing.
    public func readiness() async -> String? {
        do {
            let client = try client()
            _ = try await client.0.configuration.server.resolveCredentials(
                using: client.0.credentials
            )
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func notify(
        _ notification: IncidentNotification
    ) async throws {
        let (client, sender) = try client()

        let to = try recipients.map { recipient in
            do {
                return try NamedAddress(
                    recipient
                )
            } catch {
                throw MailIncidentNotifierError.invalidRecipient(
                    recipient
                )
            }
        }

        try await client.send(
            MailMessage(
                from: sender,
                to: to,
                subject: IncidentMailContent.subject(
                    for: notification
                ),
                body: .text(
                    IncidentMailContent.body(
                        for: notification
                    )
                ),
                date: Date()
            )
        )
    }

    private func client() throws -> (SMTPClient, NamedAddress) {
        let accounts: MailAccounts

        switch configuration() {
        case .loaded(let loaded):
            accounts = loaded

        case .missing(let directory):
            throw MailIncidentNotifierError.configurationMissing(
                directory
            )

        case .invalid(let file, let message):
            throw MailIncidentNotifierError.configurationInvalid(
                file: file,
                message: message
            )

        @unknown default:
            throw MailIncidentNotifierError.configurationMissing(
                "<unknown>"
            )
        }

        guard let selected = accounts.account(
            named: account
        ) else {
            throw MailIncidentNotifierError.accountMissing(
                account
            )
        }

        guard let client = accounts.smtpClient(
            for: selected
        ),
        let sender = selected.identities.first
        else {
            throw MailIncidentNotifierError.accountCannotSend(
                account
            )
        }

        return (
            client,
            sender.address
        )
    }
}
