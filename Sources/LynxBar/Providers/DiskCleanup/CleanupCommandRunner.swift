import Darwin
import Foundation
import os

// MARK: - Trusted Executable Resolver

/// Resolves allowed developer tool binaries deterministically from trusted paths without invoking any shell.
struct TrustedExecutableResolver: Sendable {
    private static let forbiddenExecutableNames: Set<String> = [
        "sh", "zsh", "bash", "dash", "csh", "tcsh", "ksh", "fish", "rm", "sudo", "osascript",
    ]

    let searchDirectories: [String]

    /// Initializes the resolver with static trusted macOS/Homebrew/toolchain directories plus current `PATH`.
    init(
        searchDirectories: [String]? = nil,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        pathEnvironment: String? = ProcessInfo.processInfo.environment["PATH"]
    ) {
        if let searchDirectories {
            self.searchDirectories = searchDirectories
        } else {
            let home = homeURL.standardizedFileURL.path
            var dirs: [String] = [
                "/usr/bin",
                "/opt/homebrew/bin",
                "/usr/local/bin",
                "/Applications/Docker.app/Contents/Resources/bin",
                "\(home)/.cargo/bin",
                "\(home)/.local/bin",
                "\(home)/.bun/bin",
                "\(home)/.volta/bin",
                "\(home)/.asdf/shims",
                "\(home)/.mise/shims",
            ]
            if let pathEnvironment, !pathEnvironment.isEmpty {
                for segment in pathEnvironment.split(separator: ":") {
                    let trimmed = String(segment).trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("/") {
                        dirs.append(trimmed)
                    }
                }
            }
            var seen = Set<String>()
            self.searchDirectories = dirs.filter { seen.insert($0).inserted }
        }
    }

    /// Resolves a bare executable name to a trusted, executable, non-world-writable regular binary.
    func resolve(_ executableName: String) -> URL? {
        let trimmed = executableName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains(".."),
              !Self.forbiddenExecutableNames.contains(trimmed.lowercased()) else {
            return nil
        }

        let manager = FileManager.default
        for directory in searchDirectories {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent(trimmed)
                .standardizedFileURL
            guard manager.isExecutableFile(atPath: candidate.path) else {
                continue
            }
            guard isSafeBinary(at: candidate) else {
                continue
            }
            return candidate
        }
        return nil
    }

    /// Verifies that the target file (and its resolved symlink destination, if any) is a regular non-world-writable executable.
    private func isSafeBinary(at url: URL) -> Bool {
        let resolvedURL = url.resolvingSymlinksInPath()
        var resolvedStat = stat()
        let statRC = resolvedURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &resolvedStat)
        }
        guard statRC == 0,
              (resolvedStat.st_mode & S_IFMT) == S_IFREG,
              (resolvedStat.st_mode & S_IWOTH) == 0 else {
            return false
        }
        return true
    }
}

// MARK: - Streaming Command Events & Protocol

/// Real-time lifecycle and output events emitted by `CleanupCommandRunner.run`.
enum ManagedCommandEvent: Sendable, Equatable {
    case started(commandPreview: String)
    case outputLine(String)
    case completed(exitCode: Int32, duration: TimeInterval)
    case timedOut(duration: TimeInterval)
    case cancelled
    case unavailable(String)
}

/// Abstraction for executing fixed-argument managed cleanup commands and read-only developer tool probes.
protocol CleanupCommandRunning: Sendable {
    func run(
        _ command: ManagedCleanupCommand,
        timeout: TimeInterval
    ) -> AsyncStream<ManagedCommandEvent>

    func probeDeveloperTools(
        homeURL: URL,
        scanner: FastDiskScanner
    ) async -> CleanToolProbeSnapshot
}

// MARK: - Single Process Boundary Runner

/// Sole production type inside DiskCleanup permitted to construct and launch `Process`.
///
/// Enforces fixed-argument execution (never invokes a shell), trusted binary resolution,
/// ANSI-stripped line-buffered output streaming (bounded to 500 lines), and `SIGTERM -> SIGKILL`
/// cancellation/timeout cleanup guarded by an atomic PID lock.
struct CleanupCommandRunner: CleanupCommandRunning {
    static let maxRetainedOutputLines = 500

    private let resolver: TrustedExecutableResolver
    private let processEnvironment: [String: String]

    /// Initializes the runner with a deterministic `TrustedExecutableResolver` and sanitized environment.
    init(
        resolver: TrustedExecutableResolver = TrustedExecutableResolver(),
        environment: [String: String]? = nil
    ) {
        self.resolver = resolver
        if let environment {
            self.processEnvironment = environment
        } else {
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? ""
            let mergedDirs = resolver.searchDirectories + existingPath.split(separator: ":").map(String.init)
            var seen = Set<String>()
            env["PATH"] = mergedDirs.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
            env["NO_COLOR"] = "1"
            env["CLICOLOR"] = "0"
            env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            env["HOMEBREW_NO_ENV_HINTS"] = "1"
            self.processEnvironment = env
        }
    }

    /// Streams output lines and completion status for a closed `ManagedCleanupCommand`.
    func run(
        _ command: ManagedCleanupCommand,
        timeout: TimeInterval = 120
    ) -> AsyncStream<ManagedCommandEvent> {
        if case .ollamaRemoveModel(let model) = command,
           ManagedCleanupCommand.validatedOllamaModelName(model) == nil {
            return AsyncStream { continuation in
                continuation.yield(.unavailable(
                    NSLocalizedString("Invalid Ollama model identifier.", comment: "")
                ))
                continuation.finish()
            }
        }

        guard let executableURL = resolver.resolve(command.executableName) else {
            let name = command.executableName
            return AsyncStream { continuation in
                continuation.yield(.unavailable(
                    String(
                        format: NSLocalizedString("Tool '%@' is not installed or unavailable.", comment: ""),
                        name
                    )
                ))
                continuation.finish()
            }
        }

        return streamProcess(
            executableURL: executableURL,
            arguments: command.arguments,
            preview: command.commandPreview,
            timeout: max(0.2, timeout)
        )
    }

    /// Runs lightweight read-only probes concurrently to populate `Clean` mode developer tool candidates.
    func probeDeveloperTools(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        scanner: FastDiskScanner = FastDiskScanner()
    ) async -> CleanToolProbeSnapshot {
        async let simctlProbe = probeUnavailableSimulators(scanner: scanner)
        async let brewProbe = probeHomebrewCacheSize(homeURL: homeURL, scanner: scanner)
        async let dockerProbe = probeDockerDiskUsage()
        async let ollamaProbe = probeOllamaModels()
        async let snapshotsProbe = probeLocalSnapshots()

        let (simctl, brew, docker, ollama, snapshots) = await (
            simctlProbe,
            brewProbe,
            dockerProbe,
            ollamaProbe,
            snapshotsProbe
        )

        return CleanToolProbeSnapshot(
            unavailableSimulatorCount: simctl.count,
            unavailableSimulatorBytes: simctl.bytes,
            homebrewAvailable: brew.available,
            homebrewCacheBytes: brew.bytes,
            npmAvailable: resolver.resolve("npm") != nil,
            pnpmAvailable: resolver.resolve("pnpm") != nil,
            yarnAvailable: resolver.resolve("yarn") != nil,
            bunAvailable: resolver.resolve("bun") != nil,
            uvAvailable: resolver.resolve("uv") != nil,
            pipAvailable: resolver.resolve("pip3") != nil,
            goAvailable: resolver.resolve("go") != nil,
            dockerBuilderReclaimableBytes: docker.builderBytes,
            dockerImagesReclaimableBytes: docker.imagesBytes,
            ollamaModels: ollama,
            localSnapshotTimestamps: snapshots
        )
    }

    // MARK: - Read-Only Tool Probes

    /// Queries `xcrun simctl list devices unavailable --json` and sums data sizes of unavailable simulator devices.
    func probeUnavailableSimulators(scanner: FastDiskScanner = FastDiskScanner()) async -> (count: Int, bytes: UInt64) {
        guard let xcrun = resolver.resolve("xcrun") else { return (0, 0) }
        guard let output = await runReadOnlyCapture(
            executableURL: xcrun,
            arguments: ["simctl", "list", "devices", "unavailable", "--json"],
            timeout: 8
        ), output.exitCode == 0 else {
            return (0, 0)
        }
        return await Self.parseUnavailableSimulatorsJSON(output.stdout, scanner: scanner)
    }

    /// Measures Homebrew's download cache directory when `brew` is installed.
    func probeHomebrewCacheSize(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        scanner: FastDiskScanner = FastDiskScanner()
    ) async -> (available: Bool, bytes: UInt64) {
        guard resolver.resolve("brew") != nil else { return (false, 0) }
        let defaultCache = homeURL.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
        let measured = await scanner.measureDirectoryBytes(at: defaultCache)
        return (true, measured.allocatedBytes)
    }

    /// Queries `docker system df` for reclaimable Build Cache and dangling Images without starting the daemon.
    func probeDockerDiskUsage() async -> (builderBytes: UInt64, imagesBytes: UInt64) {
        guard let docker = resolver.resolve("docker") else { return (0, 0) }
        guard let output = await runReadOnlyCapture(
            executableURL: docker,
            arguments: ["system", "df", "--format", "{{.Type}}\t{{.Reclaimable}}"],
            timeout: 4
        ), output.exitCode == 0 else {
            return (0, 0)
        }
        return Self.parseDockerSystemDF(output.stdout)
    }

    /// Queries `ollama list` to discover installed local LLM models and their disk footprints.
    func probeOllamaModels() async -> [OllamaModelProbeEntry] {
        guard let ollama = resolver.resolve("ollama") else { return [] }
        guard let output = await runReadOnlyCapture(
            executableURL: ollama,
            arguments: ["list"],
            timeout: 4
        ), output.exitCode == 0 else {
            return []
        }
        return Self.parseOllamaList(output.stdout)
    }

    /// Queries `tmutil listlocalsnapshots /` for read-only display of Time Machine local snapshot timestamps.
    func probeLocalSnapshots() async -> [String] {
        guard let tmutil = resolver.resolve("tmutil") else { return [] }
        guard let output = await runReadOnlyCapture(
            executableURL: tmutil,
            arguments: ["listlocalsnapshots", "/"],
            timeout: 4
        ), output.exitCode == 0 else {
            return []
        }
        return Self.parseLocalSnapshots(output.stdout)
    }

    // MARK: - Pure Output Parsers (Testable Without Subprocesses)

    /// Parses `xcrun simctl list devices unavailable --json` output into device count and byte size.
    static func parseUnavailableSimulatorsJSON(
        _ stdout: String,
        scanner: FastDiskScanner? = nil
    ) async -> (count: Int, bytes: UInt64) {
        guard let data = stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devicesByRuntime = root["devices"] as? [String: [[String: Any]]] else {
            return (0, 0)
        }
        var count = 0
        var totalBytes: UInt64 = 0
        for (_, devices) in devicesByRuntime {
            for device in devices {
                count += 1
                if let reported = device["dataPathSize"] as? NSNumber, reported.int64Value > 0 {
                    totalBytes = totalBytes.addingReportingOverflow(UInt64(reported.int64Value)).partialValue
                } else if let scanner, let dataPath = device["dataPath"] as? String, !dataPath.isEmpty {
                    let measured = await scanner.measureDirectoryBytes(at: URL(fileURLWithPath: dataPath))
                    totalBytes = totalBytes.addingReportingOverflow(measured.allocatedBytes).partialValue
                }
            }
        }
        return (count, totalBytes)
    }

    /// Parses tab-separated `docker system df` lines into reclaimable build-cache and image bytes.
    static func parseDockerSystemDF(_ stdout: String) -> (builderBytes: UInt64, imagesBytes: UInt64) {
        var builderBytes: UInt64 = 0
        var imagesBytes: UInt64 = 0
        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let kind = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let sizeToken = parts[1].split(separator: " ").first.map(String.init) ?? ""
            let bytes = parseHumanSizeBytes(sizeToken)
            if kind == "build cache" {
                builderBytes = bytes
            } else if kind == "images" {
                imagesBytes = bytes
            }
        }
        return (builderBytes, imagesBytes)
    }

    /// Parses `ollama list` table rows into validated `OllamaModelProbeEntry` entries.
    static func parseOllamaList(_ stdout: String) -> [OllamaModelProbeEntry] {
        var entries: [OllamaModelProbeEntry] = []
        let lines = stdout.split(whereSeparator: \.isNewline)
        for (index, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if index == 0 && trimmed.uppercased().hasPrefix("NAME") {
                continue
            }
            let columns = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard columns.count >= 4,
                  let validName = ManagedCleanupCommand.validatedOllamaModelName(columns[0]) else {
                continue
            }
            let sizeString = columns[2] + columns[3]
            let bytes = parseHumanSizeBytes(sizeString)
            entries.append(OllamaModelProbeEntry(name: validName, bytes: bytes))
        }
        return entries
    }

    /// Extracts local snapshot timestamps from `tmutil listlocalsnapshots /`.
    static func parseLocalSnapshots(_ stdout: String) -> [String] {
        var timestamps: [String] = []
        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("com.apple.TimeMachine.") else { continue }
            let withoutPrefix = line.dropFirst("com.apple.TimeMachine.".count)
            let stamp = withoutPrefix.hasSuffix(".local")
                ? String(withoutPrefix.dropLast(".local".count))
                : String(withoutPrefix)
            if !stamp.isEmpty {
                timestamps.append(stamp)
            }
        }
        return timestamps
    }

    /// Parses human-readable CLI byte strings such as `"2.45GB"`, `"512MB"`, `"12.3kB"`, or `"4.1GiB"`.
    static func parseHumanSizeBytes(_ token: String) -> UInt64 {
        let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return 0 }
        var numberPart = ""
        var unitPart = ""
        for ch in cleaned {
            if unitPart.isEmpty && (ch.isNumber || ch == ".") {
                numberPart.append(ch)
            } else {
                unitPart.append(ch)
            }
        }
        guard let value = Double(numberPart), value.isFinite, value > 0 else {
            return 0
        }
        let unit = unitPart.trimmingCharacters(in: .whitespaces).lowercased()
        let multiplier: Double
        switch unit {
        case "b", "": multiplier = 1
        case "kb", "k": multiplier = 1_000
        case "kib": multiplier = 1_024
        case "mb", "m": multiplier = 1_000_000
        case "mib": multiplier = 1_048_576
        case "gb", "g": multiplier = 1_000_000_000
        case "gib": multiplier = 1_073_741_824
        case "tb", "t": multiplier = 1_000_000_000_000
        case "tib": multiplier = 1_099_511_627_776
        default: multiplier = 1
        }
        let scaled = value * multiplier
        guard scaled.isFinite, scaled >= 0, scaled < Double(UInt64.max) else {
            return 0
        }
        return UInt64(scaled.rounded())
    }

    /// Strips ANSI CSI/OSC escape codes and control sequences from child process output lines.
    static func stripANSI(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        let scalars = Array(raw.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            if scalar.value == 0x1B { // ESC
                if i + 1 < scalars.count && scalars[i + 1] == "[" {
                    // CSI sequence: ESC [ ... final byte 0x40...0x7E
                    i += 2
                    while i < scalars.count {
                        let v = scalars[i].value
                        i += 1
                        if v >= 0x40 && v <= 0x7E {
                            break
                        }
                    }
                    continue
                } else if i + 1 < scalars.count && scalars[i + 1] == "]" {
                    // OSC sequence: ESC ] ... BEL or ST
                    i += 2
                    while i < scalars.count {
                        if scalars[i].value == 0x07 {
                            i += 1
                            break
                        }
                        if scalars[i].value == 0x1B && i + 1 < scalars.count && scalars[i + 1] == "\\" {
                            i += 2
                            break
                        }
                        i += 1
                    }
                    continue
                }
                i += 1
                continue
            }
            if scalar.value >= 0x20 || scalar == "\t" {
                result.unicodeScalars.append(scalar)
            }
            i += 1
        }
        return result
    }

    // MARK: - Internal Subprocess Lifecycle

    private struct ProcessControlState: Sendable {
        var pid: pid_t?
        var exited = false
        var timedOut = false
        var cancelled = false
    }

    /// Launches a fixed-argument process and streams line-buffered stdout/stderr with bounded retention and timeout/cancel termination.
    private func streamProcess(
        executableURL: URL,
        arguments: [String],
        preview: String,
        timeout: TimeInterval
    ) -> AsyncStream<ManagedCommandEvent> {
        let env = self.processEnvironment
        return AsyncStream(bufferingPolicy: .bufferingNewest(Self.maxRetainedOutputLines + 8)) { continuation in
            let state = OSAllocatedUnfairLock(initialState: ProcessControlState())
            let startedAt = ProcessInfo.processInfo.systemUptime

            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            process.environment = env
            process.standardInput = FileHandle.nullDevice

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            let terminateIfAlive: @Sendable (Bool) -> Void = { isTimeout in
                let targetPID: pid_t? = state.withLock { st in
                    guard !st.exited, let pid = st.pid else { return nil }
                    if isTimeout {
                        st.timedOut = true
                    } else {
                        st.cancelled = true
                    }
                    return pid
                }
                guard let pid = targetPID, pid > 0 else { return }
                _ = Darwin.kill(pid, SIGTERM)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                    let stillAlive: pid_t? = state.withLock { st in
                        guard !st.exited, let current = st.pid, current == pid else { return nil }
                        return current
                    }
                    if let stillAlive {
                        _ = Darwin.kill(stillAlive, SIGKILL)
                    }
                }
            }

            let timeoutTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timeoutTimer.schedule(deadline: .now() + timeout)
            timeoutTimer.setEventHandler {
                terminateIfAlive(true)
            }

            continuation.onTermination = { @Sendable _ in
                timeoutTimer.cancel()
                terminateIfAlive(false)
            }

            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try process.run()
                } catch {
                    timeoutTimer.cancel()
                    try? pipe.fileHandleForWriting.close()
                    try? pipe.fileHandleForReading.close()
                    continuation.yield(.unavailable(error.localizedDescription))
                    continuation.finish()
                    return
                }

                let pid = process.processIdentifier
                let alreadyCancelled = state.withLock { st -> Bool in
                    st.pid = pid
                    return st.cancelled
                }
                if alreadyCancelled {
                    terminateIfAlive(false)
                }

                timeoutTimer.resume()
                continuation.yield(.started(commandPreview: preview))

                // Close parent's write end immediately so reading EOF tracks child exit accurately.
                try? pipe.fileHandleForWriting.close()

                let readHandle = pipe.fileHandleForReading
                var pendingData = Data()
                var emittedLines = 0

                func emitLines(from chunk: Data, flushRemainder: Bool) {
                    pendingData.append(chunk)
                    while let newlineIdx = pendingData.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        let lineData = pendingData.prefix(upTo: newlineIdx)
                        pendingData.removeSubrange(...newlineIdx)
                        if let text = String(data: lineData, encoding: .utf8) {
                            let cleaned = Self.stripANSI(text).trimmingCharacters(in: .whitespaces)
                            if !cleaned.isEmpty, emittedLines < Self.maxRetainedOutputLines {
                                emittedLines += 1
                                continuation.yield(.outputLine(cleaned))
                            }
                        }
                    }
                    if flushRemainder, !pendingData.isEmpty {
                        if let text = String(data: pendingData, encoding: .utf8) {
                            let cleaned = Self.stripANSI(text).trimmingCharacters(in: .whitespaces)
                            if !cleaned.isEmpty, emittedLines < Self.maxRetainedOutputLines {
                                emittedLines += 1
                                continuation.yield(.outputLine(cleaned))
                            }
                        }
                        pendingData.removeAll()
                    }
                }

                while true {
                    let chunk = readHandle.availableData
                    if chunk.isEmpty {
                        break
                    }
                    emitLines(from: chunk, flushRemainder: false)
                }
                emitLines(from: Data(), flushRemainder: true)
                try? readHandle.close()

                process.waitUntilExit()
                timeoutTimer.cancel()

                let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
                let finalFlags = state.withLock { st -> (timedOut: Bool, cancelled: Bool) in
                    st.exited = true
                    return (st.timedOut, st.cancelled)
                }

                if finalFlags.cancelled {
                    continuation.yield(.cancelled)
                } else if finalFlags.timedOut {
                    continuation.yield(.timedOut(duration: elapsed))
                } else {
                    continuation.yield(.completed(exitCode: process.terminationStatus, duration: elapsed))
                }
                continuation.finish()
            }
        }
    }

    /// Executes a short read-only command and returns combined stdout and exit code within `timeout`.
    private func runReadOnlyCapture(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async -> (stdout: String, exitCode: Int32)? {
        let env = self.processEnvironment
        return await withCheckedContinuation { continuation in
            let state = OSAllocatedUnfairLock(initialState: ProcessControlState())
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            process.environment = env
            process.standardInput = FileHandle.nullDevice

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let timeoutTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timeoutTimer.schedule(deadline: .now() + max(0.5, timeout))
            timeoutTimer.setEventHandler {
                let pid: pid_t? = state.withLock { st in
                    guard !st.exited, let pid = st.pid else { return nil }
                    st.timedOut = true
                    return pid
                }
                if let pid, pid > 0 {
                    _ = Darwin.kill(pid, SIGTERM)
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                        let still: pid_t? = state.withLock { st in
                            st.exited ? nil : st.pid
                        }
                        if let still { _ = Darwin.kill(still, SIGKILL) }
                    }
                }
            }

            DispatchQueue.global(qos: .utility).async {
                do {
                    try process.run()
                } catch {
                    timeoutTimer.cancel()
                    try? outPipe.fileHandleForWriting.close()
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForReading.close()
                    continuation.resume(returning: nil)
                    return
                }

                state.withLock { $0.pid = process.processIdentifier }
                timeoutTimer.resume()

                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()

                // Drain stderr concurrently so large stderr never deadlocks stdout reads.
                DispatchQueue.global(qos: .utility).async {
                    _ = errPipe.fileHandleForReading.readDataToEndOfFile()
                    try? errPipe.fileHandleForReading.close()
                }

                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                try? outPipe.fileHandleForReading.close()

                process.waitUntilExit()
                timeoutTimer.cancel()

                let timedOut = state.withLock { st -> Bool in
                    st.exited = true
                    return st.timedOut
                }
                if timedOut {
                    continuation.resume(returning: nil)
                } else {
                    let stdout = String(data: data, encoding: .utf8) ?? ""
                    continuation.resume(returning: (stdout, process.terminationStatus))
                }
            }
        }
    }
}
