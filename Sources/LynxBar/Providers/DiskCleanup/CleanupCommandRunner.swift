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
    let allowStickyTempAncestors: Bool

    /// Initializes the resolver with static trusted macOS/Homebrew/toolchain directories plus sanitized `PATH` directories.
    init(
        searchDirectories: [String]? = nil,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        pathEnvironment: String? = ProcessInfo.processInfo.environment["PATH"]
    ) {
        if let searchDirectories {
            self.allowStickyTempAncestors = true
            var seen = Set<String>()
            self.searchDirectories = searchDirectories.filter { dir in
                let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.hasPrefix("/")
                    && Self.isTrustedSearchDirectory(trimmed, allowStickyTempAncestors: true)
                    && seen.insert(trimmed).inserted
            }
        } else {
            self.allowStickyTempAncestors = false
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
                    if trimmed.hasPrefix("/"),
                       Self.isTrustedSearchDirectory(trimmed, allowStickyTempAncestors: false) {
                        dirs.append(trimmed)
                    }
                }
            }
            var seen = Set<String>()
            self.searchDirectories = dirs.filter { seen.insert($0).inserted }
        }
    }

    /// Verifies that a directory path is absolute, exists as a directory, is owned by root or current user,
    /// is not world-writable, and has trusted ancestors up to `/` (preserving Apple Silicon Homebrew `0775` permissions).
    static func isTrustedSearchDirectory(
        _ directoryPath: String,
        allowStickyTempAncestors: Bool = false
    ) -> Bool {
        guard directoryPath.hasPrefix("/") else { return false }
        let currentUID = Darwin.getuid()
        let standardized = URL(fileURLWithPath: directoryPath, isDirectory: true).standardizedFileURL

        var rawStat = stat()
        let rawRC = standardized.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &rawStat)
        }
        guard rawRC == 0 else { return false }
        guard rawStat.st_uid == 0 || rawStat.st_uid == currentUID else { return false }
        if (rawStat.st_mode & S_IFMT) != S_IFLNK {
            guard (rawStat.st_mode & S_IFMT) == S_IFDIR,
                  (rawStat.st_mode & S_IWOTH) == 0 else {
                return false
            }
        }

        guard let resolvedPath = standardized.withUnsafeFileSystemRepresentation({ cPath -> String? in
            guard let cPath, let resolved = Darwin.realpath(cPath, nil) else { return nil }
            defer { Darwin.free(resolved) }
            return String(cString: resolved)
        }) else {
            return false
        }

        return areDirectoryAndAncestorsTrusted(
            resolvedDirectoryPath: resolvedPath,
            currentUID: currentUID,
            allowStickyTempAncestors: allowStickyTempAncestors
        )
    }

    /// Walks `resolvedDirectoryPath` (from `Darwin.realpath`) and every parent up to `/`,
    /// requiring root/current-user ownership and no world-writable bit. Uses raw path strings so
    /// Foundation's `URL.standardizedFileURL` does not rewrite `/private/var` back to the `/var` symlink.
    private static func areDirectoryAndAncestorsTrusted(
        resolvedDirectoryPath: String,
        currentUID: uid_t,
        allowStickyTempAncestors: Bool
    ) -> Bool {
        var cursor = resolvedDirectoryPath
        while cursor.count > 1 && cursor.hasSuffix("/") {
            cursor.removeLast()
        }
        var isLeaf = true
        while true {
            var st = stat()
            let rc = cursor.withCString { Darwin.lstat($0, &st) }
            guard rc == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == 0 || st.st_uid == currentUID else {
                return false
            }
            if (st.st_mode & S_IWOTH) != 0 {
                // Only permit sticky root-owned temp ancestors (e.g. /private/tmp) when explicitly injected in tests.
                let allowedStickyAncestor = !isLeaf
                    && allowStickyTempAncestors
                    && st.st_uid == 0
                    && (st.st_mode & S_ISVTX) != 0
                guard allowedStickyAncestor else {
                    return false
                }
            }
            if cursor == "/" {
                return true
            }
            guard let lastSlash = cursor.lastIndex(of: "/") else {
                return false
            }
            cursor = lastSlash == cursor.startIndex ? "/" : String(cursor[..<lastSlash])
            isLeaf = false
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

    /// Verifies that the candidate, its resolved regular-file target, and their ancestor directories are trusted and non-world-writable.
    private func isSafeBinary(at url: URL) -> Bool {
        let currentUID = Darwin.getuid()
        var candidateStat = stat()
        let candRC = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &candidateStat)
        }
        guard candRC == 0,
              candidateStat.st_uid == 0 || candidateStat.st_uid == currentUID else {
            return false
        }
        if (candidateStat.st_mode & S_IFMT) != S_IFLNK {
            guard (candidateStat.st_mode & S_IWOTH) == 0 else { return false }
        }
        guard Self.isTrustedSearchDirectory(
            url.deletingLastPathComponent().path,
            allowStickyTempAncestors: allowStickyTempAncestors
        ) else {
            return false
        }

        guard let resolvedPath = url.withUnsafeFileSystemRepresentation({ cPath -> String? in
            guard let cPath, let resolved = Darwin.realpath(cPath, nil) else { return nil }
            defer { Darwin.free(resolved) }
            return String(cString: resolved)
        }) else {
            return false
        }
        let resolvedURL = URL(fileURLWithPath: resolvedPath)
        var resolvedStat = stat()
        let statRC = resolvedURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &resolvedStat)
        }
        guard statRC == 0,
              (resolvedStat.st_mode & S_IFMT) == S_IFREG,
              resolvedStat.st_uid == 0 || resolvedStat.st_uid == currentUID,
              (resolvedStat.st_mode & S_IWOTH) == 0 else {
            return false
        }
        return Self.isTrustedSearchDirectory(
            resolvedURL.deletingLastPathComponent().path,
            allowStickyTempAncestors: allowStickyTempAncestors
        )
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
            let trustedExisting = existingPath
                .split(separator: ":")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter {
                    TrustedExecutableResolver.isTrustedSearchDirectory(
                        $0,
                        allowStickyTempAncestors: false
                    )
                }
            let trustedResolverDirs = resolver.searchDirectories.filter {
                TrustedExecutableResolver.isTrustedSearchDirectory(
                    $0,
                    allowStickyTempAncestors: resolver.allowStickyTempAncestors
                )
            }
            let mergedDirs = trustedResolverDirs + trustedExisting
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
            guard columns.count >= 3,
                  let validName = ManagedCleanupCommand.validatedOllamaModelName(columns[0]) else {
                continue
            }
            let sizeString: String
            if columns[2].last?.isLetter == true {
                sizeString = columns[2]
            } else if columns.count >= 4 {
                sizeString = columns[2] + columns[3]
            } else {
                sizeString = columns[2]
            }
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
                } else if i + 1 < scalars.count && (scalars[i + 1] == "(" || scalars[i + 1] == ")") {
                    // 3-byte charset designation sequence: ESC ( X or ESC ) X
                    i += min(3, scalars.count - i)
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

    private final class SendableTimerRef: @unchecked Sendable {
        let timer: DispatchSourceTimer
        init(_ timer: DispatchSourceTimer) { self.timer = timer }
    }

    private final class SendableProcessRef: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    private struct ProcessIdentity: Hashable, Sendable {
        let pid: pid_t
        let startSec: UInt64
        let startUsec: UInt64
    }

    private struct ProcessControlState: Sendable {
        var pid: pid_t?
        var exited = false
        var timedOut = false
        var cancelled = false
        var activeTimer: SendableTimerRef?
    }

    private static let maxPendingLineBytes = 65_536

    /// Reads the process start timestamp via `proc_pidinfo` so delayed descendant signals cannot hit a reused PID.
    private static func processStartIdentity(for pid: pid_t) -> ProcessIdentity? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let bytesRead = Darwin.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard bytesRead == expectedSize else { return nil }
        return ProcessIdentity(
            pid: pid,
            startSec: info.pbi_start_tvsec,
            startUsec: info.pbi_start_tvusec
        )
    }

    /// Collects live descendant processes beneath `rootPID` via `proc_listchildpids`, deepest-first and bounded against loops.
    private static func collectDescendantIdentities(rootPID: pid_t) -> [ProcessIdentity] {
        guard rootPID > 1 else { return [] }
        let selfPID = Darwin.getpid()
        var visited: Set<pid_t> = [rootPID, selfPID]
        var frontier: [pid_t] = [rootPID]
        var collected: [ProcessIdentity] = []
        let maxDepth = 8
        let maxDescendants = 256

        for _ in 0..<maxDepth {
            guard !frontier.isEmpty, collected.count < maxDescendants else { break }
            var nextFrontier: [pid_t] = []
            for parentPID in frontier {
                let estimatedBytes = Darwin.proc_listchildpids(parentPID, nil, 0)
                guard estimatedBytes > 0 else { continue }
                let capacity = max(Int(estimatedBytes) / MemoryLayout<pid_t>.stride + 8, 16)
                var childPIDs = [pid_t](repeating: 0, count: capacity)
                let actualBytes = childPIDs.withUnsafeMutableBytes { rawBuf -> Int32 in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.proc_listchildpids(parentPID, base, Int32(rawBuf.count))
                }
                guard actualBytes > 0 else { continue }
                let count = min(Int(actualBytes) / MemoryLayout<pid_t>.stride, childPIDs.count)
                for idx in 0..<count {
                    let childPID = childPIDs[idx]
                    guard childPID > 1,
                          visited.insert(childPID).inserted,
                          let identity = processStartIdentity(for: childPID) else {
                        continue
                    }
                    collected.append(identity)
                    nextFrontier.append(childPID)
                    if collected.count >= maxDescendants {
                        break
                    }
                }
                if collected.count >= maxDescendants {
                    break
                }
            }
            frontier = nextFrontier
        }
        return collected.reversed()
    }

    /// Sends `signal` only when `identity.pid` still matches its original kernel start timestamp.
    private static func killVerified(_ identity: ProcessIdentity, signal: Int32) {
        guard processStartIdentity(for: identity.pid) == identity else { return }
        _ = Darwin.kill(identity.pid, signal)
    }

    /// Terminates `rootPID` and its verified descendant tree with `SIGTERM`, escalating survivors to `SIGKILL` after `killGraceSeconds`.
    private static func terminateProcessTree(
        rootPID: pid_t,
        processRef: SendableProcessRef,
        state: OSAllocatedUnfairLock<ProcessControlState>,
        killGraceSeconds: TimeInterval
    ) {
        let initialDescendants = collectDescendantIdentities(rootPID: rootPID)
        for descendant in initialDescendants {
            killVerified(descendant, signal: SIGTERM)
        }
        _ = Darwin.kill(rootPID, SIGTERM)

        var seen = Set(initialDescendants)
        var allDescendants = initialDescendants
        for straggler in collectDescendantIdentities(rootPID: rootPID) where seen.insert(straggler).inserted {
            killVerified(straggler, signal: SIGTERM)
            allDescendants.append(straggler)
        }

        let trackedDescendants = allDescendants
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + killGraceSeconds) {
            let stillAliveRoot: pid_t? = state.withLock { st in
                guard !st.exited, let current = st.pid, current == rootPID, processRef.process.isRunning else {
                    return nil
                }
                return current
            }
            if let stillAliveRoot {
                let lateDescendants = collectDescendantIdentities(rootPID: stillAliveRoot)
                for descendant in lateDescendants {
                    killVerified(descendant, signal: SIGKILL)
                }
                _ = Darwin.kill(stillAliveRoot, SIGKILL)
            }
            for descendant in trackedDescendants {
                killVerified(descendant, signal: SIGKILL)
            }
        }
    }

    /// Reads bytes from a pipe file descriptor using `poll(2)` so an aborted child whose grandchild still holds the write end cannot stall EOF.
    private static func readPipeChunks(
        fileDescriptor: Int32,
        shouldStopAfterAbort: () -> Bool,
        onChunk: (Data) -> Void
    ) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            var pfd = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 50)
            if rc < 0 {
                if errno == EINTR {
                    continue
                }
                break
            }
            if rc == 0 {
                if shouldStopAfterAbort() {
                    break
                }
                continue
            }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return Darwin.read(fileDescriptor, base, rawBuf.count)
                }
                if bytesRead > 0 {
                    onChunk(Data(buffer.prefix(bytesRead)))
                    continue
                }
                if bytesRead == 0 {
                    break
                }
                if errno == EINTR {
                    continue
                }
                break
            }
            if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
        }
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

            let processRef = SendableProcessRef(Process())
            processRef.process.executableURL = executableURL
            processRef.process.arguments = arguments
            processRef.process.environment = env
            processRef.process.standardInput = FileHandle.nullDevice

            let pipe = Pipe()
            processRef.process.standardOutput = pipe
            processRef.process.standardError = pipe

            let terminateIfAlive: @Sendable (Bool) -> Void = { isTimeout in
                let action: (pid: pid_t?, timer: SendableTimerRef?) = state.withLock { st in
                    guard !st.exited else { return (nil, nil) }
                    if isTimeout {
                        st.timedOut = true
                    } else {
                        st.cancelled = true
                    }
                    let timer = st.activeTimer
                    st.activeTimer = nil
                    guard let pid = st.pid, pid > 0, processRef.process.isRunning else {
                        return (nil, timer)
                    }
                    return (pid, timer)
                }
                action.timer?.timer.cancel()
                guard let pid = action.pid else { return }
                Self.terminateProcessTree(
                    rootPID: pid,
                    processRef: processRef,
                    state: state,
                    killGraceSeconds: 2.0
                )
            }

            processRef.process.terminationHandler = { _ in
                let timer = state.withLock { st -> SendableTimerRef? in
                    st.exited = true
                    let active = st.activeTimer
                    st.activeTimer = nil
                    return active
                }
                timer?.timer.cancel()
            }

            continuation.onTermination = { @Sendable _ in
                terminateIfAlive(false)
            }

            DispatchQueue.global(qos: .userInitiated).async {
                if state.withLock({ $0.cancelled }) {
                    try? pipe.fileHandleForWriting.close()
                    try? pipe.fileHandleForReading.close()
                    continuation.yield(.cancelled)
                    continuation.finish()
                    return
                }

                do {
                    try processRef.process.run()
                } catch {
                    try? pipe.fileHandleForWriting.close()
                    try? pipe.fileHandleForReading.close()
                    continuation.yield(.unavailable(error.localizedDescription))
                    continuation.finish()
                    return
                }

                let pid = processRef.process.processIdentifier
                let shouldKillNow = state.withLock { st -> Bool in
                    st.pid = pid
                    if st.cancelled {
                        return true
                    }
                    if !st.exited {
                        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                        timer.schedule(deadline: .now() + timeout)
                        timer.setEventHandler {
                            terminateIfAlive(true)
                        }
                        timer.resume()
                        st.activeTimer = SendableTimerRef(timer)
                    }
                    return false
                }
                if shouldKillNow {
                    terminateIfAlive(false)
                }

                continuation.yield(.started(commandPreview: preview))

                // Close parent's write end immediately so reading EOF tracks child exit accurately.
                try? pipe.fileHandleForWriting.close()

                let readHandle = pipe.fileHandleForReading
                var pendingData = Data()
                var emittedLines = 0

                func yieldCleanedLine(from data: Data) {
                    guard emittedLines < Self.maxRetainedOutputLines else { return }
                    let text = String(decoding: data, as: UTF8.self)
                    let cleaned = Self.stripANSI(text).trimmingCharacters(in: .whitespaces)
                    if !cleaned.isEmpty {
                        emittedLines += 1
                        continuation.yield(.outputLine(cleaned))
                    }
                }

                func emitLines(from chunk: Data, flushRemainder: Bool) {
                    if emittedLines < Self.maxRetainedOutputLines {
                        pendingData.append(chunk)
                    }
                    while let newlineIdx = pendingData.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        let lineData = Data(pendingData[pendingData.startIndex..<newlineIdx])
                        pendingData.removeSubrange(pendingData.startIndex...newlineIdx)
                        yieldCleanedLine(from: lineData)
                    }
                    if pendingData.count > Self.maxPendingLineBytes {
                        let truncated = Data(pendingData.prefix(Self.maxPendingLineBytes))
                        pendingData.removeAll(keepingCapacity: false)
                        yieldCleanedLine(from: truncated)
                    }
                    if flushRemainder, !pendingData.isEmpty {
                        yieldCleanedLine(from: pendingData)
                        pendingData.removeAll()
                    }
                }

                Self.readPipeChunks(
                    fileDescriptor: readHandle.fileDescriptor,
                    shouldStopAfterAbort: {
                        state.withLock { $0.exited && ($0.cancelled || $0.timedOut) }
                    },
                    onChunk: { chunk in
                        emitLines(from: chunk, flushRemainder: false)
                    }
                )
                emitLines(from: Data(), flushRemainder: true)
                try? readHandle.close()

                processRef.process.waitUntilExit()

                let activeTimer = state.withLock { st -> SendableTimerRef? in
                    st.exited = true
                    let active = st.activeTimer
                    st.activeTimer = nil
                    return active
                }
                activeTimer?.timer.cancel()

                let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
                let finalFlags = state.withLock { st -> (timedOut: Bool, cancelled: Bool) in
                    (st.timedOut, st.cancelled)
                }

                if finalFlags.cancelled {
                    continuation.yield(.cancelled)
                } else if finalFlags.timedOut {
                    continuation.yield(.timedOut(duration: elapsed))
                } else {
                    continuation.yield(.completed(exitCode: processRef.process.terminationStatus, duration: elapsed))
                }
                continuation.finish()
            }
        }
    }

    /// Executes a short read-only command and returns stdout and exit code within `timeout`, honoring Task cancellation.
    private func runReadOnlyCapture(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async -> (stdout: String, exitCode: Int32)? {
        guard !Task.isCancelled else { return nil }
        let env = self.processEnvironment
        let state = OSAllocatedUnfairLock(initialState: ProcessControlState())
        let processRef = SendableProcessRef(Process())
        processRef.process.executableURL = executableURL
        processRef.process.arguments = arguments
        processRef.process.environment = env
        processRef.process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        processRef.process.standardOutput = outPipe
        processRef.process.standardError = errPipe

        let terminateIfAlive: @Sendable (Bool) -> Void = { isTimeout in
            let action: (pid: pid_t?, timer: SendableTimerRef?) = state.withLock { st in
                guard !st.exited else { return (nil, nil) }
                if isTimeout {
                    st.timedOut = true
                } else {
                    st.cancelled = true
                }
                let active = st.activeTimer
                st.activeTimer = nil
                guard let pid = st.pid, pid > 0, processRef.process.isRunning else {
                    return (nil, active)
                }
                return (pid, active)
            }
            action.timer?.timer.cancel()
            guard let pid = action.pid else { return }
            Self.terminateProcessTree(
                rootPID: pid,
                processRef: processRef,
                state: state,
                killGraceSeconds: 1.0
            )
        }

        processRef.process.terminationHandler = { _ in
            let active = state.withLock { st -> SendableTimerRef? in
                st.exited = true
                let timer = st.activeTimer
                st.activeTimer = nil
                return timer
            }
            active?.timer.cancel()
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    if state.withLock({ $0.cancelled }) {
                        try? outPipe.fileHandleForWriting.close()
                        try? outPipe.fileHandleForReading.close()
                        try? errPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForReading.close()
                        continuation.resume(returning: nil)
                        return
                    }

                    do {
                        try processRef.process.run()
                    } catch {
                        try? outPipe.fileHandleForWriting.close()
                        try? outPipe.fileHandleForReading.close()
                        try? errPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForReading.close()
                        continuation.resume(returning: nil)
                        return
                    }

                    let pid = processRef.process.processIdentifier
                    let shouldKillNow = state.withLock { st -> Bool in
                        st.pid = pid
                        if st.cancelled {
                            return true
                        }
                        if !st.exited {
                            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                            timer.schedule(deadline: .now() + max(0.5, timeout))
                            timer.setEventHandler {
                                terminateIfAlive(true)
                            }
                            timer.resume()
                            st.activeTimer = SendableTimerRef(timer)
                        }
                        return false
                    }
                    if shouldKillNow {
                        terminateIfAlive(false)
                    }

                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()

                    let shouldStopAfterAbort: @Sendable () -> Bool = {
                        state.withLock { $0.exited && ($0.cancelled || $0.timedOut) }
                    }

                    // Drain stderr concurrently so large stderr never deadlocks stdout reads.
                    DispatchQueue.global(qos: .utility).async {
                        let errHandle = errPipe.fileHandleForReading
                        Self.readPipeChunks(
                            fileDescriptor: errHandle.fileDescriptor,
                            shouldStopAfterAbort: shouldStopAfterAbort,
                            onChunk: { _ in }
                        )
                        try? errHandle.close()
                    }

                    let maxCaptureBytes = 4 * 1_048_576
                    var data = Data()
                    let outHandle = outPipe.fileHandleForReading
                    Self.readPipeChunks(
                        fileDescriptor: outHandle.fileDescriptor,
                        shouldStopAfterAbort: shouldStopAfterAbort,
                        onChunk: { chunk in
                            let remaining = maxCaptureBytes - data.count
                            if remaining > 0 {
                                data.append(chunk.prefix(remaining))
                            }
                        }
                    )
                    try? outHandle.close()

                    processRef.process.waitUntilExit()

                    let activeTimer = state.withLock { st -> SendableTimerRef? in
                        st.exited = true
                        let timer = st.activeTimer
                        st.activeTimer = nil
                        return timer
                    }
                    activeTimer?.timer.cancel()

                    let aborted = state.withLock { $0.timedOut || $0.cancelled }
                    if aborted {
                        continuation.resume(returning: nil)
                    } else {
                        let stdout = String(decoding: data, as: UTF8.self)
                        continuation.resume(returning: (stdout, processRef.process.terminationStatus))
                    }
                }
            }
        } onCancel: {
            terminateIfAlive(false)
        }
    }
}
