import Foundation
import HTTP
import IO
import os
import Readers
import Server
import Writers

/// One service's activity for one day, written to
/// `<directory>/<day>/<service>.json` through the day.
public struct ServiceDigest: Sendable, Codable, Equatable {
    public var service: String
    public var day: String
    public var host: String
    public var updatedAt: Date

    public var requests: [String: Int] = [:]
    public var refusals: [String: Int] = [:]
    public var connections: [String: Int] = [:]
    public var memoryPressure: [String: Int] = [:]

    /// Load levels entered (`ServerAdmission`), per level. nil in digests written
    /// before admission control existed.
    public var loadLevels: [String: Int]?

    /// Calls made per upstream host, and how many of them failed.
    public var outboundCalls: [String: Int] = [:]
    public var outboundFailures: [String: Int] = [:]

    public var samples = 0
    public var bufferPeakBytes = 0
    public var bufferMaximumBytes: Int?
    public var connectionPeak = 0
    public var connectionMaximum: Int?
    public var footprintPeakBytes = 0
    public var hostAvailableLowBytes: Int?
    public var hostTotalBytes = 0

    public var incidentsOpened = 0
    public var incidentsRecovered = 0
    public var starts = 0
    public var pendingDeliveries = 0

    /// Checks the service runs itself, per target (the watcher: moxy, each
    /// host through moxy, the public URLs). nil in digests written before
    /// checks existed.
    public var checks: [String: CheckTally]?

    public struct CheckTally: Sendable, Codable, Equatable {
        public var checks = 0
        public var failures = 0
        public var slowestMilliseconds = 0

        public init() {}

        /// Share of checks that passed, in percent, one decimal.
        public var uptime: String {
            guard checks > 0 else { return "-" }
            let percent = Double(checks - failures) / Double(checks) * 100
            return percent == 100 ? "100%" : String(format: "%.1f%%", percent)
        }
    }

    public init(
        service: String,
        day: String,
        host: String,
        updatedAt: Date
    ) {
        self.service = service
        self.day = day
        self.host = host
        self.updatedAt = updatedAt
    }

    mutating func record(
        _ event: ServerEvent
    ) {
        switch event {
        case .request(let request):
            requests[request.status.family.suffix, default: 0] += 1

        case .refusal(let refusal):
            refusals[refusal.reason.rawValue, default: 0] += 1

        case .connection(let connection):
            let name: String

            switch connection.kind {
            case .refusedAtCapacity:
                name = "refused-at-capacity"

            case .refusedPerClient:
                name = "refused-per-client"

            case .refusedUnderLoad:
                name = "refused-under-load"

            case .sendDeadline:
                name = "send-deadline"

            case .sendFailed:
                name = "send-failed"

            case .receiveFailed:
                name = "receive-failed"
            }

            connections[name, default: 0] += 1

        case .capacity(let sample):
            samples += 1
            bufferPeakBytes = max(bufferPeakBytes, sample.buffer.peak)
            bufferMaximumBytes = sample.buffer.maximum
            connectionPeak = max(connectionPeak, sample.connections.peak)
            connectionMaximum = sample.connections.maximum
            footprintPeakBytes = max(footprintPeakBytes, sample.process.footprintBytes)
            hostTotalBytes = sample.system.totalBytes
            hostAvailableLowBytes = min(
                hostAvailableLowBytes ?? Int.max,
                sample.system.availableBytes
            )

        case .memoryPressure(let pressure):
            memoryPressure[pressure.level.rawValue, default: 0] += 1

        case .load(let change):
            if change.to > change.from {
                loadLevels = loadLevels ?? [:]
                loadLevels?[change.to.rawValue, default: 0] += 1
            }

        case .outbound(let call):
            outboundCalls[call.host, default: 0] += 1

            if call.failed {
                outboundFailures[call.host, default: 0] += 1
            }
        }
    }

    /// Things that need a look: refusals for capacity, send deadlines, memory
    /// pressure, incidents, undelivered alerts, restarts.
    public var concerns: [String] {
        var concerns: [String] = []

        if let budget = refusals["bufferBudget"], budget > 0 {
            concerns.append("\(budget) requests refused for buffer budget")
        }

        if let refused = connections["refused-at-capacity"], refused > 0 {
            concerns.append("\(refused) connections refused at capacity")
        }

        if let overloaded = refusals["overloaded"], overloaded > 0 {
            concerns.append("\(overloaded) requests refused while shedding load")
        }

        if let perClient = connections["refused-per-client"], perClient > 0 {
            concerns.append("\(perClient) connections refused at the per-client limit")
        }

        if let underLoad = connections["refused-under-load"], underLoad > 0 {
            concerns.append("\(underLoad) connections refused while shedding load")
        }

        for level in ["critical", "pressure"] {
            if let entered = loadLevels?[level], entered > 0 {
                concerns.append("load \(level) entered \(entered) times")
            }
        }

        if let deadlines = connections["send-deadline"], deadlines > 0 {
            concerns.append("\(deadlines) responses not taken (send deadline)")
        }

        let pressure = (memoryPressure["warning"] ?? 0) + (memoryPressure["critical"] ?? 0)

        if pressure > 0 {
            concerns.append("\(pressure) memory-pressure events")
        }

        for (host, failures) in outboundFailures.sorted(by: { $0.key < $1.key }) where failures > 0 {
            concerns.append("\(failures) of \(outboundCalls[host] ?? failures) calls to \(host) failed")
        }

        if incidentsOpened > 0 {
            concerns.append("\(incidentsOpened) incidents opened")
        }

        if pendingDeliveries > 0 {
            concerns.append("\(pendingDeliveries) alerts undelivered")
        }

        if starts > 1 {
            concerns.append("\(starts) starts (restarts)")
        }

        if (requests["5xx"] ?? 0) > 0 {
            concerns.append("\(requests["5xx"] ?? 0) server errors")
        }

        for (target, tally) in (checks ?? [:]).sorted(by: { $0.key < $1.key }) where tally.failures > 0 {
            concerns.append("\(target): \(tally.failures) of \(tally.checks) checks failed (\(tally.uptime) up)")
        }

        return concerns
    }

    /// The service's part of the combined digest: its name, then one line
    /// per topic that has something to say. Empty topics are left out, so a
    /// quiet service is a short block.
    public var block: [String] {
        func count(
            _ table: [String: Int]
        ) -> String {
            table
                .sorted { $0.key < $1.key }
                .map { "\($0.key) \($0.value)" }
                .joined(separator: ", ")
        }

        func mib(
            _ bytes: Int
        ) -> String {
            "\(bytes / 1_048_576) MiB"
        }

        var rows: [(String, String)] = []

        if !requests.isEmpty {
            rows.append(("requests", count(requests)))
        }
        if !refusals.isEmpty {
            rows.append(("refused", count(refusals)))
        }
        if !connections.isEmpty {
            rows.append(("connections", count(connections)))
        }
        if !outboundCalls.isEmpty {
            var text = count(outboundCalls)
            if !outboundFailures.isEmpty {
                text += "; failed: \(count(outboundFailures))"
            }
            rows.append(("outbound", text))
        }

        let buffer = bufferMaximumBytes.flatMap {
            $0 > 0 ? "buffer \(Int((Double(bufferPeakBytes) / Double($0) * 100).rounded()))%" : nil
        }
        let connectionLimit = connectionMaximum.map { "/\($0)" } ?? ""
        rows.append((
            "peaks",
            ([buffer, "connections \(connectionPeak)\(connectionLimit)", "memory \(mib(footprintPeakBytes))"].compactMap { $0 })
                .joined(separator: ", ")
        ))

        if !memoryPressure.isEmpty {
            rows.append(("memory pressure", count(memoryPressure)))
        }
        if let loadLevels, !loadLevels.isEmpty {
            rows.append(("load levels entered", count(loadLevels)))
        }
        if incidentsOpened > 0 || incidentsRecovered > 0 {
            rows.append(("incidents", "\(incidentsOpened) opened, \(incidentsRecovered) recovered"))
        }
        if starts > 0 {
            rows.append(("starts", "\(starts)"))
        }
        for (target, tally) in (checks ?? [:]).sorted(by: { $0.key < $1.key }) {
            var text = "\(tally.uptime) up, \(tally.checks) checks"
            if tally.failures > 0 {
                text += ", \(tally.failures) failed"
            }
            text += ", slowest \(tally.slowestMilliseconds) ms"
            rows.append(("check \(target)", text))
        }

        let width = rows.map(\.0.count).max() ?? 0
        return [service] + rows.map { label, text in
            "    " + label.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + text
        }
    }
}

public enum ServiceDigestDay {
    /// `2026-12-01` in `timeZone`.
    public static func name(
        _ date: Date,
        timeZone: TimeZone = .current
    ) -> String {
        var calendar = Calendar(
            identifier: .gregorian
        )
        calendar.timeZone = timeZone

        let parts = calendar.dateComponents(
            [.year, .month, .day],
            from: date
        )

        return String(
            format: "%04d-%02d-%02d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0
        )
    }
}

/// Collects one service's digest and writes it to disk through the day.
/// `record` is synchronous (called for every event); writing happens in `flush`.
public final class ServiceDigestRecorder: Sendable {
    public let service: String
    public let directory: URL
    public let timeZone: TimeZone

    private let host = ProcessInfo.processInfo.hostName
    private let digests = OSAllocatedUnfairLock(
        initialState: [String: ServiceDigest]()
    )
    private let diagnostics: @Sendable (String) -> Void

    public init(
        service: String,
        directory: URL,
        timeZone: TimeZone = .current,
        diagnostics: @escaping @Sendable (String) -> Void = {
            print("[observability] \($0)")
        }
    ) {
        self.service = service
        self.directory = directory
        self.timeZone = timeZone
        self.diagnostics = diagnostics
    }

    public func record(
        _ event: ServerEvent
    ) {
        let day = ServiceDigestDay.name(
            event.timestamp,
            timeZone: timeZone
        )

        digests.withLock { digests in
            var digest = digests[day] ?? loaded(
                day
            )

            digest.record(
                event
            )

            digests[day] = digest
        }
    }

    /// Counts one check the service ran itself (per target): passed or not,
    /// and how long it took.
    public func recordCheck(
        _ target: String,
        passed: Bool,
        milliseconds: Int,
        at date: Date = Date()
    ) {
        let day = ServiceDigestDay.name(
            date,
            timeZone: timeZone
        )

        digests.withLock { digests in
            var digest = digests[day] ?? loaded(
                day
            )

            var tally = digest.checks?[target] ?? ServiceDigest.CheckTally()
            tally.checks += 1
            if !passed {
                tally.failures += 1
            }
            tally.slowestMilliseconds = max(tally.slowestMilliseconds, milliseconds)
            digest.checks = (digest.checks ?? [:]).merging([target: tally]) { $1 }
            digests[day] = digest
        }
    }

    /// Counts a start of this service (one per process).
    public func recordStart(
        at date: Date = Date()
    ) {
        let day = ServiceDigestDay.name(
            date,
            timeZone: timeZone
        )

        digests.withLock { digests in
            var digest = digests[day] ?? loaded(
                day
            )

            digest.starts += 1
            digests[day] = digest
        }
    }

    /// Writes every day held, with incident counts and pending deliveries from
    /// `delivery`, and forgets days older than yesterday.
    public func flush(
        delivery: IncidentDelivery?,
        now: Date = Date()
    ) async {
        let entries = await delivery?.all ?? []
        let pending = entries.filter { $0.deliveredAt == nil }.count

        let today = ServiceDigestDay.name(
            now,
            timeZone: timeZone
        )

        let yesterday = ServiceDigestDay.name(
            now.addingTimeInterval(-86_400),
            timeZone: timeZone
        )

        let snapshot = digests.withLock { digests in
            let current = digests

            digests = digests.filter {
                $0.key == today || $0.key == yesterday
            }

            return current
        }

        for (day, var digest) in snapshot {
            let ofDay = entries.filter {
                $0.notification.serviceName == service
                    && ServiceDigestDay.name($0.queuedAt, timeZone: timeZone) == day
            }

            digest.incidentsOpened = ofDay.filter { $0.notification.kind == .opened }.count
            digest.incidentsRecovered = ofDay.filter { $0.notification.kind == .recovered }.count
            digest.pendingDeliveries = pending
            digest.updatedAt = now

            write(
                digest
            )
        }
    }

    /// Writes the digest every `interval` until cancelled.
    public func run(
        delivery: IncidentDelivery?,
        every interval: Duration = .seconds(15 * 60)
    ) async {
        while !Task.isCancelled {
            try? await Task.sleep(
                for: interval
            )

            await flush(
                delivery: delivery
            )
        }
    }

    /// A day's digest as already on disk (after a restart), else a new one.
    private func loaded(
        _ day: String
    ) -> ServiceDigest {
        let url = Self.url(
            directory: directory,
            day: day,
            service: service
        )

        if let digest = Self.read(
            url
        ) {
            return digest
        }

        return ServiceDigest(
            service: service,
            day: day,
            host: host,
            updatedAt: Date()
        )
    }

    private func write(
        _ digest: ServiceDigest
    ) {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [
                .prettyPrinted,
                .sortedKeys,
            ]

            try FileWriter(
                Self.url(
                    directory: directory,
                    day: digest.day,
                    service: service
                )
            )
            .write(
                String(
                    decoding: try encoder.encode(digest),
                    as: UTF8.self
                ),
                options: .overwriteWithoutBackup
            )
        } catch {
            diagnostics(
                "Digest for \(digest.day) not written: \(error.localizedDescription)"
            )
        }
    }

    static func url(
        directory: URL,
        day: String,
        service: String
    ) -> URL {
        directory
            .appendingPathComponent(
                day,
                isDirectory: true
            )
            .appendingPathComponent(
                "\(service).json"
            )
    }

    static func read(
        _ url: URL
    ) -> ServiceDigest? {
        guard let text = try? TextFileReader(url)
            .read(options: .init(missingFilePolicy: .returnEmpty))
            .text,
            !text.isEmpty
        else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return try? decoder.decode(
            ServiceDigest.self,
            from: Data(text.utf8)
        )
    }
}

/// Combines every service's digest for a day into one mail, naming services that
/// reported earlier in the week but not that day. Run by one service per host.
///
/// `directory` is the composing tier's own digests (it holds the `.sent`
/// markers and decides whether the mail needs attention). Each of `tiers` is
/// another tier on the same host (staging) whose digests follow in a section
/// of their own: reported, never escalated, since such a tier comes and goes.
public struct ServiceDigestComposer: Sendable {
    public let directory: URL
    public let tiers: [Tier]
    public let timeZone: TimeZone

    /// Days looked back to know which services exist.
    public let lookback: Int

    /// Another tier's digests: `name` heads its section ("staging" → STAGING).
    public struct Tier: Sendable, Equatable {
        public let name: String
        public let directory: URL

        public init(
            name: String,
            directory: URL
        ) {
            self.name = name
            self.directory = directory
        }
    }

    public init(
        directory: URL,
        tiers: [Tier] = [],
        timeZone: TimeZone = .current,
        lookback: Int = 7
    ) {
        self.directory = directory
        self.tiers = tiers
        self.timeZone = timeZone
        self.lookback = lookback
    }

    public struct Composition: Sendable, Equatable {
        public let day: String
        public let digests: [ServiceDigest]
        public let missing: [String]

        /// The other tiers' sections, in `tiers` order; a tier with nothing
        /// that day nor in the lookback is left out.
        public let tiers: [Section]
        public let text: String
        public let needsAttention: Bool
    }

    /// One directory's services for the day.
    public struct Section: Sendable, Equatable {
        public let name: String
        public let digests: [ServiceDigest]
        public let missing: [String]

        /// Services seen that day or in the lookback.
        public let known: Int

        /// Whether any service reported in the lookback (before `day`).
        public let seenEarlier: Bool
    }

    public func compose(
        day: String,
        reference: Date
    ) -> Composition {
        let own = section(
            name: "",
            directory: directory,
            day: day,
            reference: reference
        )
        let others = tiers
            .map {
                section(
                    name: $0.name,
                    directory: $0.directory,
                    day: day,
                    reference: reference
                )
            }
            .filter { $0.known > 0 }

        let attention = own.digests.filter { !$0.concerns.isEmpty }
        let pending = own.digests.map(\.pendingDeliveries).max() ?? 0

        var lines: [String] = [
            "Daily digest for \(day) (\(own.digests.first?.host ?? ProcessInfo.processInfo.hostName))",
            "",
        ]
        lines.append(contentsOf: status(own, day: day))
        lines.append(
            "Undelivered alerts: \(pending)"
        )

        if !attention.isEmpty {
            lines.append("")
            lines.append("NEEDS ATTENTION")
            lines.append(contentsOf: concerns(attention))
        }

        lines.append("")
        lines.append("ALL SERVICES")

        for digest in own.digests {
            lines.append("")
            lines.append(contentsOf: digest.block)
        }

        for tier in others {
            lines.append("")
            lines.append("")
            lines.append(tier.name.uppercased())
            lines.append("")
            lines.append(contentsOf: status(tier, day: day))

            let attention = tier.digests.filter { !$0.concerns.isEmpty }

            if !attention.isEmpty {
                lines.append("")
                lines.append("Concerns")
                lines.append(contentsOf: concerns(attention))
            }

            for digest in tier.digests {
                lines.append("")
                lines.append(contentsOf: digest.block)
            }
        }

        return Composition(
            day: day,
            digests: own.digests,
            missing: own.missing,
            tiers: others,
            text: lines.joined(separator: "\n"),
            needsAttention: !own.missing.isEmpty || !attention.isEmpty
        )
    }

    private func section(
        name: String,
        directory: URL,
        day: String,
        reference: Date
    ) -> Section {
        let digests = services(in: directory, on: day)
            .compactMap {
                ServiceDigestRecorder.read(
                    ServiceDigestRecorder.url(
                        directory: directory,
                        day: day,
                        service: $0
                    )
                )
            }
            .sorted { $0.service < $1.service }

        var seen = Set<String>()

        for offset in 1...max(1, lookback) {
            let earlier = ServiceDigestDay.name(
                reference.addingTimeInterval(-86_400 * Double(offset + 1)),
                timeZone: timeZone
            )

            seen.formUnion(
                services(in: directory, on: earlier)
            )
        }

        let reporting = Set(digests.map(\.service))

        return Section(
            name: name,
            digests: digests,
            missing: seen.subtracting(reporting).sorted(),
            known: seen.union(reporting).count,
            seenEarlier: !seen.isEmpty
        )
    }

    private func status(
        _ section: Section,
        day: String
    ) -> [String] {
        var lines = [
            "Services reporting: \(section.digests.count)"
                + (section.seenEarlier ? " of \(section.known) seen in the last \(lookback) days" : ""),
        ]

        if !section.missing.isEmpty {
            lines.append(
                "MISSING (reported earlier this week, not on \(day)): \(section.missing.joined(separator: ", "))"
            )
        }

        return lines
    }

    private func concerns(
        _ digests: [ServiceDigest]
    ) -> [String] {
        var lines: [String] = []

        for digest in digests {
            lines.append("")
            lines.append(digest.service)
            for concern in digest.concerns {
                lines.append("    - \(concern)")
            }
        }

        return lines
    }

    /// Sends `day`'s digest once: a `.sent` marker in the day's folder prevents a
    /// second mail after restarts. Undelivered sends stay in the delivery spool.
    public func send(
        day: String,
        reference: Date,
        through delivery: IncidentDelivery,
        serviceName: String
    ) async -> Bool {
        let marker = directory
            .appendingPathComponent(day, isDirectory: true)
            .appendingPathComponent(".sent")

        if let sent = try? TextFileReader(marker)
            .read(options: .init(missingFilePolicy: .returnEmpty))
            .text,
           !sent.isEmpty {
            return false
        }

        let composition = compose(
            day: day,
            reference: reference
        )

        let now = Date()

        try? await delivery.notify(
            notification(
                composition,
                serviceName: serviceName,
                test: false,
                at: now
            )
        )

        try? FileWriter(
            marker
        )
        .write(
            now.formatted(.iso8601),
            options: .overwriteWithoutBackup
        )

        return true
    }

    /// Sends `day`'s digest now as a test ("Test: daily digest …"), so the
    /// layout and the delivery path can be checked on demand. Sets no `.sent`
    /// marker: the real morning mail goes out as usual. Throws when no
    /// channel delivered (the notification stays spooled for retry).
    public func sendTest(
        day: String,
        reference: Date,
        through delivery: IncidentDelivery,
        serviceName: String
    ) async throws -> Composition {
        let composition = compose(
            day: day,
            reference: reference
        )

        try await delivery.notify(
            notification(
                composition,
                serviceName: serviceName,
                test: true,
                at: Date()
            )
        )

        return composition
    }

    private func notification(
        _ composition: Composition,
        serviceName: String,
        test: Bool,
        at now: Date
    ) -> IncidentNotification {
        IncidentNotification(
            kind: .digest,
            incidentId: UUID(),
            ruleId: test ? "service.digest.test" : "service.digest",
            ruleTitle: (test ? "Test: " : "")
                + (composition.needsAttention ? "Needs attention: " : "")
                + "daily digest \(composition.day)",
            serviceName: serviceName,
            scope: "host",
            openedAt: now,
            lastMatchedAt: now,
            notifiedAt: now,
            matchedCount: composition.digests.count,
            totalCount: composition.digests.count + composition.missing.count,
            ratio: 0,
            sampleRequestIds: [],
            latestFailure: nil,
            latestDetail: composition.text
        )
    }

    /// Sends yesterday's digest once a day after `hour` (local), checking every
    /// `interval`, until cancelled.
    public func run(
        hour: Int = 7,
        through delivery: IncidentDelivery,
        serviceName: String,
        every interval: Duration = .seconds(10 * 60)
    ) async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        while !Task.isCancelled {
            let now = Date()

            if calendar.component(.hour, from: now) >= hour {
                _ = await send(
                    day: ServiceDigestDay.name(
                        now.addingTimeInterval(-86_400),
                        timeZone: timeZone
                    ),
                    reference: now,
                    through: delivery,
                    serviceName: serviceName
                )
            }

            try? await Task.sleep(
                for: interval
            )
        }
    }

    private func services(
        in directory: URL,
        on day: String
    ) -> [String] {
        let folder = directory.appendingPathComponent(
            day,
            isDirectory: true
        )

        guard let urls = try? FileSystem.default.directory.contents(
            folder
        ) else {
            return []
        }

        return urls
            .filter { $0.pathExtension == "json" }
            .map { $0.deletingPathExtension().lastPathComponent }
    }
}
