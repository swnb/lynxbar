import Darwin
import Foundation
import MetricKit
import OSLog

/// Live memory and uptime snapshot of the running LynxBar process read via Darwin `task_vm_info`.
struct ProcessSelfMemorySnapshot: Equatable, Codable, Sendable {
    let footprintBytes: UInt64
    let peakFootprintBytes: UInt64
    let uptimeSeconds: TimeInterval

    /// Reads current and lifetime-peak `phys_footprint` for the running process alongside process uptime.
    static func current(processLaunchUptime: TimeInterval) -> Self {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        let footprint: UInt64
        let peak: UInt64
        if result == KERN_SUCCESS {
            footprint = info.phys_footprint
            let recordedPeak = info.ledger_phys_footprint_peak > 0 ? UInt64(info.ledger_phys_footprint_peak) : 0
            peak = max(info.phys_footprint, recordedPeak)
        } else {
            footprint = 0
            peak = 0
        }
        let uptime = max(0, ProcessInfo.processInfo.systemUptime - processLaunchUptime)
        return Self(
            footprintBytes: footprint,
            peakFootprintBytes: peak,
            uptimeSeconds: uptime
        )
    }

    /// Formats current and peak physical footprint in megabytes (for example `64.2 MB (peak 118.4 MB)`).
    var formattedSummary: String {
        let currentMB = Double(footprintBytes) / 1_048_576.0
        let peakMB = Double(peakFootprintBytes) / 1_048_576.0
        return String(format: "%.1f MB (peak %.1f MB)", currentMB, peakMB)
    }

    /// Formats process uptime concisely without exposing wall-clock boot time (for example `2h 14m` or `42s`).
    var formattedUptime: String {
        let totalSeconds = max(0, Int(uptimeSeconds.rounded(.down)))
        let days = totalSeconds / 86_400
        let hours = (totalSeconds % 86_400) / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m \(seconds)s"
        }
        return "\(seconds)s"
    }
}

/// Sanitized local diagnostic incident stored in the ring buffer (never auto-uploaded).
struct DiagnosticIncidentRecord: Identifiable, Equatable, Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case metricKitCrash = "crash"
        case metricKitHang = "hang"
        case metricKitCPU = "cpu_exception"
        case metricKitDiskWrite = "disk_write_exception"
        case ipsCrashReport = "ips_crash"
        case uncleanTermination = "unclean_exit"
        case memoryHighWater = "memory_high_water"
    }

    let id: String
    let kind: Kind
    let recordedAt: Date
    let appVersion: String
    let summary: String

    /// Formats one compact, sanitized single-line entry suitable for diagnostics previews and exported reports.
    var formattedLine: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: recordedAt)
        return "[\(stamp)] \(kind.rawValue) (v\(appVersion)): \(summary)"
    }
}

/// Versioned, strictly sanitized diagnostic payload suitable for local `.txt` export or a future explicit upload endpoint.
struct DiagnosticReportPayload: Equatable, Codable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let generatedAt: Date
    let diagnostics: ReportIssueDiagnosticsSnapshot
}

/// Pure text sanitizer stripping usernames, home paths, IPv4 addresses, and secret token shapes before storing or exporting diagnostics.
enum DiagnosticSanitizer {
    private static let ipv4Regex = try! NSRegularExpression(
        pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#
    )
    private static let usersPathRegex = try! NSRegularExpression(
        pattern: #"/Users/[^/\s:,;)\"']+"#
    )
    private static let bearerTokenRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:authorization\s*[:=]\s*bearer\s+|bearer\s+|(?:token|authorization)\s*[:=]\s*)[^\s,;\"']+"#
    )
    private static let secretKeyRegex = try! NSRegularExpression(
        pattern: #"\b(?:sk|pk|ghp|gho|github_pat|xox[baprs])[-_][A-Za-z0-9_-]{8,}\b"#
    )

    /// Redacts PII, local paths, IPv4 addresses, and credential patterns from `raw` and clamps length to `maxLength`.
    static func sanitize(
        _ raw: String,
        username: String = NSUserName(),
        homePath: String = NSHomeDirectory(),
        maxLength: Int = 200
    ) -> String {
        var text = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if !homePath.isEmpty {
            text = text.replacingOccurrences(of: homePath, with: "~")
        }
        text = replaceMatches(in: text, regex: usersPathRegex, template: "/Users/<redacted>")
        text = replaceMatches(in: text, regex: bearerTokenRegex, template: "<redacted>")
        text = replaceMatches(in: text, regex: secretKeyRegex, template: "<redacted-token>")
        text = replaceMatches(in: text, regex: ipv4Regex, template: "<ip>")

        if !username.isEmpty, username.count >= 2 {
            text = text.replacingOccurrences(of: username, with: "<user>", options: .caseInsensitive)
        }

        if text.count > maxLength {
            let endIndex = text.index(text.startIndex, offsetBy: max(1, maxLength - 1))
            text = String(text[..<endIndex]) + "…"
        }
        return text
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression,
        template: String
    ) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

/// Persisted session marker written at launch and marked clean during graceful shutdown to detect crashes or Jetsam kills.
private struct DiagnosticSessionState: Codable, Equatable, Sendable {
    let sessionID: String
    let pid: Int32
    let startedAt: Date
    let appVersion: String
    var cleanExit: Bool
    var lastPeakFootprintMB: Double
}

/// On-disk ring buffer container for sanitized local diagnostic incidents.
private struct DiagnosticIncidentArchive: Codable, Equatable, Sendable {
    var incidents: [DiagnosticIncidentRecord]
}

/// Local-only diagnostic store persisting sanitized crash/hang/high-memory incidents and clean-exit sentinels.
///
/// Strictly bounded to `maxStoredIncidents` entries (~<50 KB on disk) and never performs any network I/O.
actor LocalDiagnosticsStore {
    static let maxStoredIncidents = 10
    private static let maxIPSReadBytes = 262_144

    private let directoryURL: URL
    private let diagnosticReportsURL: URL
    private let sessionFileURL: URL
    private let incidentsFileURL: URL
    private var activeSession: DiagnosticSessionState?
    private var cachedIncidents: [DiagnosticIncidentRecord] = []
    private var loaded = false

    /// Creates a store backed by `directoryURL` (defaults to `~/Library/Application Support/LynxBar/Diagnostics`)
    /// and reads macOS `.ips` crash headers from `diagnosticReportsURL`.
    init(
        directoryURL: URL? = nil,
        diagnosticReportsURL: URL? = nil
    ) {
        let fm = FileManager.default
        let resolvedDir = directoryURL ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("LynxBar/Diagnostics", isDirectory: true)
            ?? fm.temporaryDirectory.appendingPathComponent("LynxBar/Diagnostics", isDirectory: true)
        let resolvedReports = diagnosticReportsURL ?? fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        self.directoryURL = resolvedDir
        self.diagnosticReportsURL = resolvedReports
        self.sessionFileURL = resolvedDir.appendingPathComponent("session-state.json")
        self.incidentsFileURL = resolvedDir.appendingPathComponent("incidents.json")
    }

    /// Evaluates the previous session's exit marker, imports any matching local `.ips` crash summary, and marks the current launch active.
    /// Returns the newly detected abnormal-exit incident when the previous run did not exit cleanly.
    @discardableResult
    func recordLaunch(
        appVersion: String,
        pid: Int32 = getpid(),
        now: Date = Date()
    ) -> DiagnosticIncidentRecord? {
        ensureLoaded()
        var detectedIncident: DiagnosticIncidentRecord?

        if let previous = readSessionState(), !previous.cleanExit, previous.pid != pid {
            if let ipsIncident = scanMatchingIPSReport(since: previous.startedAt, fallbackVersion: previous.appVersion) {
                appendIncident(ipsIncident)
                detectedIncident = ipsIncident
            } else {
                let peakNote: String
                if previous.lastPeakFootprintMB > 0 {
                    peakNote = String(format: "Previous session ended unexpectedly (last peak %.1f MB)", previous.lastPeakFootprintMB)
                } else {
                    peakNote = "Previous session ended unexpectedly (possible crash, force quit, or memory termination)"
                }
                let incident = DiagnosticIncidentRecord(
                    id: "unclean:\(previous.sessionID)",
                    kind: .uncleanTermination,
                    recordedAt: now,
                    appVersion: previous.appVersion,
                    summary: DiagnosticSanitizer.sanitize(peakNote)
                )
                appendIncident(incident)
                detectedIncident = incident
            }
        }

        let current = DiagnosticSessionState(
            sessionID: UUID().uuidString,
            pid: pid,
            startedAt: now,
            appVersion: appVersion,
            cleanExit: false,
            lastPeakFootprintMB: 0
        )
        activeSession = current
        writeSessionState(current)
        return detectedIncident
    }

    /// Marks the active session as cleanly exited during normal application termination.
    func recordCleanExit() {
        ensureLoaded()
        guard var session = activeSession ?? readSessionState() else { return }
        session.cleanExit = true
        activeSession = session
        writeSessionState(session)
    }

    /// Updates the persisted high-water peak footprint for the active session when it crosses a meaningful step.
    func updateSessionPeakFootprintMB(_ peakMB: Double) {
        ensureLoaded()
        guard var session = activeSession else { return }
        guard peakMB >= session.lastPeakFootprintMB + 64 || (session.lastPeakFootprintMB == 0 && peakMB > 0) else {
            return
        }
        session.lastPeakFootprintMB = (peakMB * 10).rounded() / 10
        activeSession = session
        writeSessionState(session)
    }

    /// Appends a sanitized incident into the bounded ring buffer and persists it to disk.
    func recordIncident(_ incident: DiagnosticIncidentRecord) {
        ensureLoaded()
        appendIncident(incident)
    }

    /// Returns stored sanitized incidents ordered newest-first.
    func recentIncidents(limit: Int = maxStoredIncidents) -> [DiagnosticIncidentRecord] {
        ensureLoaded()
        return Array(cachedIncidents.prefix(max(0, limit)))
    }

    // MARK: - Private Persistence & `.ips` Parsing

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: incidentsFileURL),
           let decoded = try? makeDecoder().decode(DiagnosticIncidentArchive.self, from: data) {
            cachedIncidents = Array(decoded.incidents.prefix(Self.maxStoredIncidents))
        }
    }

    private func appendIncident(_ incident: DiagnosticIncidentRecord) {
        if let existingIdx = cachedIncidents.firstIndex(where: { $0.id == incident.id }) {
            cachedIncidents.remove(at: existingIdx)
        }
        cachedIncidents.insert(incident, at: 0)
        cachedIncidents.sort { $0.recordedAt > $1.recordedAt }
        if cachedIncidents.count > Self.maxStoredIncidents {
            cachedIncidents.removeSubrange(Self.maxStoredIncidents...)
        }
        writeIncidentsArchive()
    }

    private func readSessionState() -> DiagnosticSessionState? {
        guard let data = try? Data(contentsOf: sessionFileURL) else { return nil }
        return try? makeDecoder().decode(DiagnosticSessionState.self, from: data)
    }

    private func writeSessionState(_ state: DiagnosticSessionState) {
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let data = try makeEncoder().encode(state)
            try data.write(to: sessionFileURL, options: .atomic)
        } catch {
            Log.app.error("Failed to write diagnostics session state: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func writeIncidentsArchive() {
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let archive = DiagnosticIncidentArchive(incidents: cachedIncidents)
            let data = try makeEncoder().encode(archive)
            try data.write(to: incidentsFileURL, options: .atomic)
        } catch {
            Log.app.error("Failed to write diagnostics archive: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Scans `diagnosticReportsURL` for the newest `LynxBar*.ips` report created since `since - 60s` and extracts a sanitized header summary.
    private func scanMatchingIPSReport(
        since startDate: Date,
        fallbackVersion: String
    ) -> DiagnosticIncidentRecord? {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: diagnosticReportsURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let cutoff = startDate.addingTimeInterval(-60)
        let matching = urls
            .filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("LynxBar") && name.hasSuffix(".ips")
            }
            .compactMap { url -> (url: URL, modified: Date)? in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                guard let mod = values?.contentModificationDate, mod >= cutoff else { return nil }
                return (url, mod)
            }
            .sorted { $0.modified > $1.modified }

        guard let newest = matching.first else { return nil }
        return Self.parseIPSIncident(at: newest.url, modifiedAt: newest.modified, fallbackVersion: fallbackVersion)
    }

    /// Parses the JSON header and sanitized exception metadata from an Apple `.ips` v2 crash report without reading unbounded payloads.
    static func parseIPSIncident(
        at url: URL,
        modifiedAt: Date,
        fallbackVersion: String
    ) -> DiagnosticIncidentRecord? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let chunk = try? handle.read(upToCount: maxIPSReadBytes),
              !chunk.isEmpty,
              let text = String(data: chunk, encoding: .utf8) else {
            return nil
        }

        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        var version = fallbackVersion
        var bugType = "unknown"
        if let firstLine = lines.first,
           let headerData = firstLine.data(using: .utf8),
           let headerJSON = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any] {
            if let appVer = headerJSON["app_version"] as? String, !appVer.isEmpty {
                version = appVer
            }
            if let type = headerJSON["bug_type"] as? String, !type.isEmpty {
                bugType = type
            }
        }

        var parts: [String] = ["ips bug_type=\(bugType)"]
        if lines.count > 1,
           let bodyData = lines[1].data(using: .utf8),
           let bodyJSON = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
            if let exception = bodyJSON["exception"] as? [String: Any] {
                if let type = exception["type"] as? String {
                    parts.append("exception=\(type)")
                }
                if let signal = exception["signal"] as? String {
                    parts.append("signal=\(signal)")
                }
            }
            if let termination = bodyJSON["termination"] as? [String: Any],
               let indicator = termination["indicator"] as? String {
                parts.append("termination=\(indicator)")
            }
        }

        let rawSummary = parts.joined(separator: ", ")
        return DiagnosticIncidentRecord(
            id: "ips:\(url.lastPathComponent)",
            kind: .ipsCrashReport,
            recordedAt: modifiedAt,
            appVersion: DiagnosticSanitizer.sanitize(version, maxLength: 32),
            summary: DiagnosticSanitizer.sanitize(rawSummary)
        )
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Reads recent `error` / `fault` entries emitted by the current LynxBar process from `OSLogStore` and redacts sensitive fields.
enum OSLogRecentErrorReader {
    /// Collects up to `maxEntries` sanitized `error`/`fault` log lines from the current process within `lookbackSeconds`.
    static func readRecentErrors(
        subsystem: String = "com.swnb.LynxBar",
        lookbackSeconds: TimeInterval = 86_400,
        maxEntries: Int = 20
    ) -> [String] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let start = Date().addingTimeInterval(-max(60, lookbackSeconds))
            let position = store.position(date: start)
            let predicate = NSPredicate(format: "subsystem == %@", subsystem)
            let entries = try store.getEntries(with: [], at: position, matching: predicate)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withTime, .withColonSeparatorInTime]

            var collected: [String] = []
            for entry in entries {
                guard let logEntry = entry as? OSLogEntryLog,
                      logEntry.level == .error || logEntry.level == .fault else {
                    continue
                }
                let levelTag = logEntry.level == .fault ? "FAULT" : "ERROR"
                let timeTag = formatter.string(from: logEntry.date)
                let category = DiagnosticSanitizer.sanitize(logEntry.category, maxLength: 24)
                let message = DiagnosticSanitizer.sanitize(logEntry.composedMessage, maxLength: 140)
                collected.append("[\(timeTag)] \(levelTag) \(category): \(message)")
                if collected.count > maxEntries * 2 {
                    collected.removeFirst(collected.count - maxEntries)
                }
            }
            if collected.count > maxEntries {
                collected = Array(collected.suffix(maxEntries))
            }
            return collected
        } catch {
            return []
        }
    }
}

/// Bridges `MXMetricManagerSubscriber` callbacks into sanitized `DiagnosticIncidentRecord` values.
private final class MetricKitDiagnosticReceiver: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    private let onIncidents: @Sendable ([DiagnosticIncidentRecord]) -> Void

    init(onIncidents: @escaping @Sendable ([DiagnosticIncidentRecord]) -> Void) {
        self.onIncidents = onIncidents
        super.init()
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        var parsed: [DiagnosticIncidentRecord] = []
        let fallbackVersion = AppInfo.machineVersionString

        for payload in payloads {
            let stamp = payload.timeStampEnd
            let stampKey = Int64(stamp.timeIntervalSince1970)

            for (idx, crash) in (payload.crashDiagnostics ?? []).enumerated() {
                var parts: [String] = []
                if let signal = crash.signal { parts.append("signal=\(signal.intValue)") }
                if let excType = crash.exceptionType { parts.append("exceptionType=\(excType.intValue)") }
                if let excCode = crash.exceptionCode { parts.append("exceptionCode=\(excCode.intValue)") }
                if let reason = crash.terminationReason, !reason.isEmpty {
                    parts.append("reason=\(reason)")
                }
                let version = crash.metaData.applicationBuildVersion.isEmpty ? fallbackVersion : crash.metaData.applicationBuildVersion
                parsed.append(DiagnosticIncidentRecord(
                    id: "mx-crash:\(stampKey):\(idx)",
                    kind: .metricKitCrash,
                    recordedAt: stamp,
                    appVersion: DiagnosticSanitizer.sanitize(version, maxLength: 32),
                    summary: DiagnosticSanitizer.sanitize(parts.isEmpty ? "MetricKit crash diagnostic" : parts.joined(separator: ", "))
                ))
            }

            for (idx, hang) in (payload.hangDiagnostics ?? []).enumerated() {
                let seconds = hang.hangDuration.converted(to: .seconds).value
                let version = hang.metaData.applicationBuildVersion.isEmpty ? fallbackVersion : hang.metaData.applicationBuildVersion
                parsed.append(DiagnosticIncidentRecord(
                    id: "mx-hang:\(stampKey):\(idx)",
                    kind: .metricKitHang,
                    recordedAt: stamp,
                    appVersion: DiagnosticSanitizer.sanitize(version, maxLength: 32),
                    summary: DiagnosticSanitizer.sanitize(String(format: "Main thread hang %.2fs", seconds))
                ))
            }

            for (idx, cpu) in (payload.cpuExceptionDiagnostics ?? []).enumerated() {
                let cpuSeconds = cpu.totalCPUTime.converted(to: .seconds).value
                let version = cpu.metaData.applicationBuildVersion.isEmpty ? fallbackVersion : cpu.metaData.applicationBuildVersion
                parsed.append(DiagnosticIncidentRecord(
                    id: "mx-cpu:\(stampKey):\(idx)",
                    kind: .metricKitCPU,
                    recordedAt: stamp,
                    appVersion: DiagnosticSanitizer.sanitize(version, maxLength: 32),
                    summary: DiagnosticSanitizer.sanitize(String(format: "CPU exception %.1fs CPU time", cpuSeconds))
                ))
            }

            for (idx, disk) in (payload.diskWriteExceptionDiagnostics ?? []).enumerated() {
                let mb = disk.totalWritesCaused.converted(to: .megabytes).value
                let version = disk.metaData.applicationBuildVersion.isEmpty ? fallbackVersion : disk.metaData.applicationBuildVersion
                parsed.append(DiagnosticIncidentRecord(
                    id: "mx-disk:\(stampKey):\(idx)",
                    kind: .metricKitDiskWrite,
                    recordedAt: stamp,
                    appVersion: DiagnosticSanitizer.sanitize(version, maxLength: 32),
                    summary: DiagnosticSanitizer.sanitize(String(format: "Disk write exception %.1f MB", mb))
                ))
            }
        }

        if !parsed.isEmpty {
            onIncidents(parsed)
        }
    }
}

/// Process-lifetime local diagnostics coordinator managing MetricKit, clean-exit detection, and a low-overhead memory high-water watchdog.
@MainActor
final class AppDiagnosticsCoordinator: ObservableObject {
    static let shared = AppDiagnosticsCoordinator()
    /// Resident footprint threshold (512 MB) above which LynxBar logs a diagnostic warning and evicts hidden caches.
    static let defaultMemoryWarningThresholdBytes: UInt64 = 512 * 1_048_576
    private static let watchdogIntervalSeconds: TimeInterval = 60

    @Published private(set) var unacknowledgedIncident: DiagnosticIncidentRecord?

    let store: LocalDiagnosticsStore
    let processLaunchUptime: TimeInterval
    private let memoryWarningThresholdBytes: UInt64
    private var receiver: MetricKitDiagnosticReceiver?
    private var watchdogTask: Task<Void, Never>?
    private var didLogMemoryHighWaterThisSession = false
    private var isStarted = false

    init(
        store: LocalDiagnosticsStore = LocalDiagnosticsStore(),
        processLaunchUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        memoryWarningThresholdBytes: UInt64 = AppDiagnosticsCoordinator.defaultMemoryWarningThresholdBytes
    ) {
        self.store = store
        self.processLaunchUptime = processLaunchUptime
        self.memoryWarningThresholdBytes = memoryWarningThresholdBytes
    }

    /// Starts MetricKit subscription, checks the previous run's exit state, and begins the 60s self-memory watchdog.
    func start(
        appVersion: String = AppInfo.machineVersionString,
        onMemoryPressureEviction: @escaping @MainActor () -> Void
    ) {
        guard !isStarted else { return }
        isStarted = true

        let store = self.store
        let metricReceiver = MetricKitDiagnosticReceiver { incidents in
            Task {
                for incident in incidents {
                    await store.recordIncident(incident)
                }
            }
        }
        self.receiver = metricReceiver
        MXMetricManager.shared.add(metricReceiver)

        Task { [weak self] in
            let detected = await store.recordLaunch(appVersion: appVersion)
            await MainActor.run {
                if let detected {
                    self?.unacknowledgedIncident = detected
                    Log.app.warning("Detected prior abnormal termination: \(detected.kind.rawValue, privacy: .public)")
                }
            }
        }

        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.watchdogIntervalSeconds))
                guard !Task.isCancelled, let self else { return }
                await self.evaluateMemoryWatchdog(
                    appVersion: appVersion,
                    onMemoryPressureEviction: onMemoryPressureEviction
                )
            }
        }
    }

    /// Stops the watchdog, unsubscribes from MetricKit, and marks the current session as cleanly exited.
    func shutdownCleanly() async {
        watchdogTask?.cancel()
        watchdogTask = nil
        if let receiver {
            MXMetricManager.shared.remove(receiver)
            self.receiver = nil
        }
        await store.recordCleanExit()
    }

    /// Clears the unacknowledged incident indicator after the user opens `Report Issue…` or dismisses it.
    func acknowledgeIncident() {
        unacknowledgedIncident = nil
    }

    /// Reads the current process memory and uptime snapshot.
    func currentMemorySnapshot() -> ProcessSelfMemorySnapshot {
        ProcessSelfMemorySnapshot.current(processLaunchUptime: processLaunchUptime)
    }

    /// Evaluates current `phys_footprint` against the warning threshold, persists new peak tiers, and triggers safe hidden-cache eviction.
    private func evaluateMemoryWatchdog(
        appVersion: String,
        onMemoryPressureEviction: @escaping @MainActor () -> Void
    ) async {
        let snapshot = currentMemorySnapshot()
        let peakMB = Double(snapshot.peakFootprintBytes) / 1_048_576.0
        await store.updateSessionPeakFootprintMB(peakMB)

        guard snapshot.footprintBytes >= memoryWarningThresholdBytes else { return }
        onMemoryPressureEviction()

        guard !didLogMemoryHighWaterThisSession else { return }
        didLogMemoryHighWaterThisSession = true
        let summary = "Self footprint reached \(snapshot.formattedSummary) after \(snapshot.formattedUptime)"
        Log.app.warning("\(summary, privacy: .public)")
        let incident = DiagnosticIncidentRecord(
            id: "mem:\(Int64(Date().timeIntervalSince1970))",
            kind: .memoryHighWater,
            recordedAt: Date(),
            appVersion: appVersion,
            summary: DiagnosticSanitizer.sanitize(summary)
        )
        await store.recordIncident(incident)
    }
}
