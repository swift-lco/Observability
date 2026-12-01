import CryptoKit
import Foundation
import IO
import Sensitivity

/// Stable pseudonyms for client addresses, the same in every service that shares
/// the key: `network:3f2a91c0` (a Sensitivity handle).
///
/// The reverse lookup (pseudonym → address) lives only in this service's vault
/// file, written 0600 in a 0700 directory, by default
/// `~/api-logs/observability/clients/<service>.vault.json`. Logs, incident mail
/// and digests carry only pseudonyms.
///
/// Rotation is off by default, so a client stays linkable over time (attacks can
/// be investigated). With `rotation`, the key is derived per period
/// (`HMAC(key, "epoch-<n>")`): pseudonyms from different periods cannot be linked,
/// and each period has its own vault file (`<service>.epoch-<n>.vault.json`); files
/// older than the previous period are deleted.
public actor ClientPseudonyms {
    public let service: String
    public let rotation: TimeInterval?

    private let key: Data
    private let directory: URL
    private var epoch: Int?
    private var vault: Sensitivity.Vault

    public init(
        key: Data,
        service: String,
        directory: URL = ClientPseudonyms.defaultDirectory,
        rotation: TimeInterval? = nil,
        now: Date = Date()
    ) {
        self.key = key
        self.service = service
        self.rotation = rotation
        self.directory = directory

        let epoch = Self.epoch(
            at: now,
            rotation: rotation
        )

        self.epoch = epoch
        self.vault = Self.vault(
            key: key,
            epoch: epoch,
            store: Self.store(
                directory: directory,
                service: service,
                epoch: epoch
            )
        )
    }

    public static var defaultDirectory: URL {
        URL.homeDirectory.appendingPathComponent(
            "api-logs/observability/clients",
            isDirectory: true
        )
    }

    /// `network:3f2a91c0` for `address`; `none` when there is no address.
    public func pseudonym(
        for address: String?,
        now: Date = Date()
    ) async -> String {
        guard let address = address?.trimmingCharacters(in: .whitespacesAndNewlines),
              !address.isEmpty
        else {
            return "none"
        }

        let current = Self.epoch(
            at: now,
            rotation: rotation
        )

        if current != epoch {
            epoch = current
            vault = Self.vault(
                key: key,
                epoch: current,
                store: Self.store(
                    directory: directory,
                    service: service,
                    epoch: current
                )
            )

            if let current {
                prune(
                    before: current - 1
                )
            }
        }

        let handle = await vault.handle(
            for: address,
            kind: .network,
            tier: .soft,
            detector: "client-address",
            reason: "client address of a request",
            score: 100,
            source: service
        )

        return "\(handle.kind.rawValue):\(handle.id)"
    }

    /// Each address of a comma-separated list (e.g. `X-Forwarded-For`), pseudonymized.
    public func pseudonyms(
        forCommaSeparated list: String?
    ) async -> String {
        guard let list else {
            return "none"
        }

        var parts: [String] = []

        for value in list.split(separator: ",") {
            let trimmed = value.trimmingCharacters(in: .whitespaces)

            guard !trimmed.isEmpty else {
                continue
            }

            parts.append(
                await pseudonym(
                    for: trimmed
                )
            )
        }

        return parts.isEmpty ? "none" : parts.joined(separator: ",")
    }

    /// The address behind `pseudonym`, when this service's vault holds it.
    public func address(
        of pseudonym: String
    ) async -> String? {
        let parts = pseudonym.split(separator: ":", maxSplits: 1)

        guard parts.count == 2,
              let kind = Sensitivity.Kind(rawValue: String(parts[0]))
        else {
            return nil
        }

        return await vault.value(
            of: Sensitivity.Handle(
                kind: kind,
                id: String(parts[1])
            )
        )
    }

    private static func epoch(
        at date: Date,
        rotation: TimeInterval?
    ) -> Int? {
        guard let rotation, rotation > 0 else {
            return nil
        }

        return Int(date.timeIntervalSince1970 / rotation)
    }

    private static func store(
        directory: URL,
        service: String,
        epoch: Int?
    ) -> URL {
        directory.appendingPathComponent(
            epoch.map { "\(service).epoch-\($0).vault.json" } ?? "\(service).vault.json"
        )
    }

    /// Deletes this service's vault files of periods before `epoch`.
    private func prune(
        before epoch: Int
    ) {
        let prefix = "\(service).epoch-"

        guard let files = try? FileSystem.default.directory.contents(
            directory
        ) else {
            return
        }

        for file in files {
            let name = file.lastPathComponent

            guard name.hasPrefix(prefix),
                  name.hasSuffix(".vault.json"),
                  let number = Int(
                    name
                        .dropFirst(prefix.count)
                        .dropLast(".vault.json".count)
                  ),
                  number < epoch
            else {
                continue
            }

            try? FileSystem.default.remove(
                file
            )
        }
    }

    private static func vault(
        key: Data,
        epoch: Int?,
        store: URL
    ) -> Sensitivity.Vault {
        let epochKey: Data

        if let epoch {
            epochKey = Data(
                HMAC<SHA256>.authenticationCode(
                    for: Data("epoch-\(epoch)".utf8),
                    using: SymmetricKey(data: key)
                )
            )
        } else {
            epochKey = key
        }

        return Sensitivity.Vault(
            lifetime: nil,
            store: Sensitivity.FileVaultStore(
                url: store
            ),
            ids: .keyed(epochKey)
        )
    }
}
