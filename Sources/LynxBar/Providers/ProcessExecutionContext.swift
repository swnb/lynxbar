import Darwin
import Foundation
import os

/// 单个进程的命令行参数模型，严格仅保存 `exec_path` 与 `argv[0..<argc]`，绝不触碰或保留后续 `envp` 环境变量。
struct ProcessCommandArguments: Sendable, Equatable {
    /// 内核记录的可执行文件路径。
    let executablePath: String
    /// 完整的参数数组（含 `argv[0]`）。
    let argv: [String]
    /// 参数数量或总 UTF-8 字节数超出安全预算、或内核缓冲区不完整时置为 `true`。
    let isTruncated: Bool

    /// 去除 `argv[0]` 并过滤 macOS LaunchServices 注入的 `-psn_0_*` 伪参数后的用户参数列表。
    var userArguments: [String] {
        argv.dropFirst().filter { !$0.hasPrefix("-psn_0_") }
    }

    /// 生成面向紧凑详情页阅读的参数摘要：自动将主目录前缀缩写为 `~`、对含空白参数加引号，截断时追加 `" …"`；无用户参数时返回 `nil`。
    func argumentsSummary(homeDirectory: String = NSHomeDirectory()) -> String? {
        let filtered = userArguments
        guard !filtered.isEmpty else { return nil }
        let formatted = filtered.map { token in
            let abbreviated = Self.abbreviateHomeDirectory(in: token, homeDirectory: homeDirectory)
            return Self.quoteSummaryTokenIfNeeded(abbreviated)
        }
        let joined = formatted.joined(separator: " ")
        return isTruncated ? "\(joined) …" : joined
    }

    /// 生成可直接粘贴至终端执行的 POSIX Shell 转义完整命令（保留真实绝对路径，不做 `~` 缩写）。
    var shellEscapedCommand: String {
        let tokens: [String]
        if !argv.isEmpty {
            tokens = argv
        } else if !executablePath.isEmpty {
            tokens = [executablePath]
        } else {
            return ""
        }
        return tokens.map(Self.shellEscape).joined(separator: " ")
    }

    /// 对单个命令行 token 执行 POSIX 单引号安全转义：空串或包含 `[A-Za-z0-9_./:@%+=,-]` 之外字节时以 `'...'` 包裹并将 `'` 转义为 `'\''`。
    static func shellEscape(_ token: String) -> String {
        guard !token.isEmpty, token.utf8.allSatisfy(Self.isSafeShellASCIIByte) else {
            let escaped = token.replacingOccurrences(of: "'", with: "'\\''")
            return "'\(escaped)'"
        }
        return token
    }

    /// 判断单个 UTF-8 字节是否属于无需 Shell 引号包裹的安全 ASCII 子集 `[A-Za-z0-9_./:@%+=,-]`。
    private static func isSafeShellASCIIByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, // 0-9
             0x41...0x5A, // A-Z
             0x61...0x7A, // a-z
             0x5F, // _
             0x2E, // .
             0x2F, // /
             0x3A, // :
             0x40, // @
             0x25, // %
             0x2B, // +
             0x3D, // =
             0x2C, // ,
             0x2D: // -
            return true
        default:
            return false
        }
    }

    /// 将参数值中的用户主目录前缀折叠为 `~`，同时覆盖独立路径、`--key=/Users/...` 多段键值与 `-L/Users/...` 紧凑短参数。
    private static func abbreviateHomeDirectory(in token: String, homeDirectory: String) -> String {
        let trimmedHome = homeDirectory.hasSuffix("/") && homeDirectory.count > 1
            ? String(homeDirectory.dropLast())
            : homeDirectory
        guard trimmedHome.count > 1, trimmedHome.hasPrefix("/") else {
            return token
        }

        let direct = DiskProcessProvider.abbreviatedPath(token, homeDirectory: trimmedHome)
        if direct != token {
            return direct
        }

        if token.contains("=") {
            let parts = token.split(separator: "=", omittingEmptySubsequences: false).map(String.init)
            var changed = false
            let mapped = parts.enumerated().map { index, segment -> String in
                guard index > 0 else { return segment }
                let abbreviated = DiskProcessProvider.abbreviatedPath(segment, homeDirectory: trimmedHome)
                if abbreviated != segment {
                    changed = true
                }
                return abbreviated
            }
            if changed {
                return mapped.joined(separator: "=")
            }
        }

        if token.hasPrefix("-"), token.count > 2 {
            let secondIndex = token.index(after: token.startIndex)
            let flagChar = token[secondIndex]
            if flagChar.isASCII && (flagChar.isLetter || flagChar.isNumber) {
                let valueStart = token.index(after: secondIndex)
                let remainder = String(token[valueStart...])
                let abbreviatedRemainder = DiskProcessProvider.abbreviatedPath(
                    remainder,
                    homeDirectory: trimmedHome
                )
                if abbreviatedRemainder != remainder {
                    return String(token[...secondIndex]) + abbreviatedRemainder
                }
            }
        }

        return token
    }

    /// 在摘要展示中为空参数或含空白字符的参数添加双引号包裹，保证可读性。
    private static func quoteSummaryTokenIfNeeded(_ token: String) -> String {
        guard token.isEmpty || token.contains(where: \.isWhitespace) else {
            return token
        }
        let escaped = token
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

/// 按需读取并通过双重内核身份复验的单个进程执行上下文（工作目录与启动命令行）。
struct ProcessExecutionContext: Sendable, Equatable {
    /// 采集时绑定的精确进程身份 `(pid, startTime)`。
    let identity: ProcessProvider.ProcessIdentity
    /// 进程当前工作目录（`PROC_PIDVNODEPATHINFO`）。
    let workingDirectory: String?
    /// 进程启动命令与参数（`KERN_PROCARGS2`）。
    let command: ProcessCommandArguments?

    /// 返回标准化后的真实工作目录绝对路径（供剪贴板复制与 Finder 定位）；对 GUI 应用自动隐藏无信息量的 launchd 根目录 `"/"`。
    func rawWorkingDirectory(for kind: AppAttributionKind? = nil) -> String? {
        guard let workingDirectory else { return nil }
        let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let standardized = trimmed == "/" ? "/" : (trimmed as NSString).standardizingPath
        guard !standardized.isEmpty else { return nil }
        if standardized == "/" && kind == .application {
            return nil
        }
        return standardized
    }

    /// 返回面向界面展示的工作目录路径（将主目录前缀折叠为 `~`，并遵循与 `rawWorkingDirectory(for:)` 一致的 GUI `"/"` 过滤规则）。
    func displayWorkingDirectory(
        for kind: AppAttributionKind? = nil,
        homeDirectory: String = NSHomeDirectory()
    ) -> String? {
        guard let raw = rawWorkingDirectory(for: kind) else { return nil }
        return DiskProcessProvider.abbreviatedPath(raw, homeDirectory: homeDirectory)
    }
}

/// Darwin `libproc` / `sysctl(KERN_PROCARGS2)` 进程执行上下文边界检查器（纯函数解析 + TOCTOU 身份复验 + 有界目录缓存）。
enum ProcessExecutionContextInspector {
    /// 命令行进程工作目录有界缓存：以 `(pid, startTime)` 为键，负结果缓存为空串 `""` 以免对已退出或受限进程重复触发系统调用。
    private static let workingDirectoryCache = OSAllocatedUnfairLock(
        initialState: [ProcessProvider.ProcessIdentity: String]()
    )
    private static let workingDirectoryCacheCapacity = 512

    /// 纯函数：解析 XNU `KERN_PROCARGS2` 原始字节缓冲区。
    ///
    /// 内存布局：`[Int32 argc][exec_path\0][0...对齐填充][argv[0]\0]...[argv[argc-1]\0][envp...]`。
    /// 安全红线：一旦读满 `Int(argc)` 个参数立即终止扫描，绝不读取或解码 `argv[argc - 1]` 末尾 `\0` 之后的任何 `envp` 环境变量字节。
    static func parseProcArgs2Buffer(
        _ bytes: [UInt8],
        maxArguments: Int = 256,
        maxTotalUTF8Bytes: Int = 16_384
    ) -> ProcessCommandArguments? {
        guard bytes.count >= MemoryLayout<Int32>.size else { return nil }

        let rawArgc = UInt32(bytes[0])
            | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16)
            | (UInt32(bytes[3]) << 24)
        let argc32 = Int32(bitPattern: rawArgc)
        guard argc32 >= 1 else { return nil }
        let targetArgc = Int(argc32)

        var offset = MemoryLayout<Int32>.size
        guard offset < bytes.count,
              let execEnd = bytes[offset...].firstIndex(of: 0) else {
            return nil
        }

        let execPath = String(decoding: bytes[offset..<execEnd], as: UTF8.self)
        offset = execEnd + 1
        while offset < bytes.count && bytes[offset] == 0 {
            offset += 1
        }

        let argLimit = min(targetArgc, max(0, maxArguments))
        let byteBudget = max(0, maxTotalUTF8Bytes)
        var args: [String] = []
        args.reserveCapacity(min(argLimit, 32))
        var accumulatedBytes = 0
        var isTruncated = false

        while args.count < argLimit && offset < bytes.count {
            let argEnd: Int
            let hasTerminator: Bool
            if let nulIndex = bytes[offset...].firstIndex(of: 0) {
                argEnd = nulIndex
                hasTerminator = true
            } else {
                argEnd = bytes.count
                hasTerminator = false
                isTruncated = true
            }

            let argByteCount = argEnd - offset
            let remainingBudget = byteBudget - accumulatedBytes
            if argByteCount > remainingBudget {
                isTruncated = true
                if remainingBudget > 0 {
                    let prefixSlice = bytes[offset..<(offset + remainingBudget)]
                    let safePrefix = sliceValidUTF8Prefix(prefixSlice)
                    if !safePrefix.isEmpty {
                        args.append(safePrefix)
                    }
                }
                break
            }

            let decoded = String(decoding: bytes[offset..<argEnd], as: UTF8.self)
            args.append(decoded)
            accumulatedBytes += argByteCount
            offset = hasTerminator ? (argEnd + 1) : bytes.count

            if !hasTerminator {
                break
            }
        }

        if args.count < targetArgc {
            isTruncated = true
        }
        if args.isEmpty, !execPath.isEmpty {
            args = [execPath]
        }
        guard !execPath.isEmpty || !args.isEmpty else {
            return nil
        }

        return ProcessCommandArguments(
            executablePath: execPath.isEmpty ? (args.first ?? "") : execPath,
            argv: args,
            isTruncated: isTruncated
        )
    }

    /// 通过 `proc_pidinfo(PROC_PIDVNODEPATHINFO)` 读取指定 PID 的当前工作目录标准化绝对路径，失败或权限不足时返回 `nil`。
    static func readWorkingDirectory(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var pathInfo = proc_vnodepathinfo()
        let pathInfoSize = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &pathInfo, pathInfoSize) == pathInfoSize else {
            return nil
        }
        let rawPath = withUnsafePointer(to: &pathInfo.pvi_cdir.vip_path) { pointer -> String in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cCharPtr in
                let buffer = UnsafeBufferPointer(start: cCharPtr, count: Int(MAXPATHLEN))
                let utf8Bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                return String(decoding: utf8Bytes, as: UTF8.self)
            }
        }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let standardized = trimmed == "/" ? "/" : (trimmed as NSString).standardizingPath
        return standardized.isEmpty ? nil : standardized
    }

    /// 通过 `sysctl([CTL_KERN, KERN_PROCARGS2, pid])` 读取并解析指定 PID 的启动命令与参数，缓冲区严格限制在 `maxBufferBytes` 以内。
    static func readCommandArguments(
        pid: Int32,
        maxBufferBytes: Int = 1_048_576
    ) -> ProcessCommandArguments? {
        guard pid > 0, maxBufferBytes >= MemoryLayout<Int32>.size else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var requiredSize: Int = 0
        guard sysctl(&mib, 3, nil, &requiredSize, nil, 0) == 0,
              requiredSize >= MemoryLayout<Int32>.size,
              requiredSize <= maxBufferBytes else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: min(maxBufferBytes, requiredSize + 64))
        var actualSize = buffer.count
        let status = buffer.withUnsafeMutableBytes { rawBuffer in
            sysctl(&mib, 3, rawBuffer.baseAddress, &actualSize, nil, 0)
        }
        guard status == 0, actualSize >= MemoryLayout<Int32>.size else {
            return nil
        }
        let validLength = min(actualSize, buffer.count)
        return parseProcArgs2Buffer(Array(buffer.prefix(validLength)))
    }

    /// 按严格前后置 `PROC_PIDTBSDINFO` 双重校验读取指定 PID 的执行上下文，彻底阻断 PID 复用导致的跨进程信息错绑。
    static func inspect(
        pid: Int32,
        expectedIdentity: ProcessProvider.ProcessIdentity? = nil
    ) -> ProcessExecutionContext? {
        guard pid > 0,
              let currentIdentity = readProcessIdentity(pid: pid) else {
            return nil
        }
        if let expectedIdentity, currentIdentity != expectedIdentity {
            return nil
        }

        let cwd = readWorkingDirectory(pid: pid)
        let cmd = readCommandArguments(pid: pid)

        guard let postIdentity = readProcessIdentity(pid: pid),
              postIdentity == currentIdentity else {
            return nil
        }
        return ProcessExecutionContext(
            identity: currentIdentity,
            workingDirectory: cwd,
            command: cmd
        )
    }

    /// 按 `ProcessIdentity` 有界缓存读取进程工作目录，供前后台轻量追踪命令行工具近期活跃工程目录。
    static func cachedWorkingDirectory(for identity: ProcessProvider.ProcessIdentity) -> String? {
        guard identity.pid > 0 else { return nil }
        if let cached = workingDirectoryCache.withLock({ $0[identity] }) {
            return cached.isEmpty ? nil : cached
        }

        let resolved: String
        if readProcessIdentity(pid: identity.pid) == identity,
           let cwd = readWorkingDirectory(pid: identity.pid),
           readProcessIdentity(pid: identity.pid) == identity {
            resolved = cwd
        } else {
            resolved = ""
        }

        workingDirectoryCache.withLock { cache in
            if cache.count >= workingDirectoryCacheCapacity {
                cache.removeAll()
            }
            cache[identity] = resolved
        }
        return resolved.isEmpty ? nil : resolved
    }

    /// 仅保留当前存活进程身份的工作目录缓存条目，防止常驻运行期缓存无界增长。
    static func retainWorkingDirectoryCache(liveIdentities: Set<ProcessProvider.ProcessIdentity>) {
        workingDirectoryCache.withLock { cache in
            cache = cache.filter { liveIdentities.contains($0.key) }
        }
    }

    /// 读取指定 PID 当前的秒级内核身份 `(pid, pbi_start_tvsec)`。
    private static func readProcessIdentity(pid: Int32) -> ProcessProvider.ProcessIdentity? {
        guard pid > 0 else { return nil }
        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize,
              bsdInfo.pbi_start_tvsec > 0 else {
            return nil
        }
        return ProcessProvider.ProcessIdentity(pid: pid, startTime: bsdInfo.pbi_start_tvsec)
    }

    /// 在字节预算截断处向前回退至完整的 UTF-8 标量边界，避免在多字节字符中间截断产生替换符 ``。
    private static func sliceValidUTF8Prefix(_ slice: ArraySlice<UInt8>) -> String {
        guard !slice.isEmpty else { return "" }
        var end = slice.endIndex
        let lastIndex = slice.index(before: end)
        let lastByte = slice[lastIndex]

        if (lastByte & 0x80) != 0 {
            var cursor = lastIndex
            var steps = 0
            while cursor > slice.startIndex && (slice[cursor] & 0xC0) == 0x80 && steps < 3 {
                cursor = slice.index(before: cursor)
                steps += 1
            }
            let leadByte = slice[cursor]
            let expectedLength: Int
            if (leadByte & 0xE0) == 0xC0 {
                expectedLength = 2
            } else if (leadByte & 0xF0) == 0xE0 {
                expectedLength = 3
            } else if (leadByte & 0xF8) == 0xF0 {
                expectedLength = 4
            } else {
                expectedLength = 0
            }
            let actualLength = slice.distance(from: cursor, to: end)
            if expectedLength == 0 || actualLength < expectedLength {
                end = cursor
            }
        }

        guard end > slice.startIndex else { return "" }
        let validBytes = slice[slice.startIndex..<end]
        if let strict = String(bytes: validBytes, encoding: .utf8) {
            return strict
        }
        return String(decoding: validBytes, as: UTF8.self)
    }
}

/// 命令行工具在当前应用运行会话内观测到的单个工作目录活跃记录（纯内存，绝不写入磁盘）。
struct RecentWorkingDirectoryActivity: Sendable, Equatable, Identifiable {
    /// 标准化后的真实工作目录绝对路径。
    let path: String
    /// 本次会话内该工具在此目录下累计观测到的 CPU 秒数。
    let cpuSeconds: TimeInterval
    /// 最近一次观测到该目录产生活跃 CPU 消耗的时间戳。
    let lastObservedAt: Date
    /// 单次采样帧内同时在此目录下观测到的最大并发进程数。
    let maxConcurrentProcesses: Int

    var id: String { path }

    /// 返回将用户主目录前缀折叠为 `~` 后的展示路径。
    func displayPath(homeDirectory: String = NSHomeDirectory()) -> String {
        DiskProcessProvider.abbreviatedPath(path, homeDirectory: homeDirectory)
    }
}

/// 命令行工具近期活跃工作目录的纯内存有界台账：即使短生命周期进程（如 `rustc` / `clang`）已退出，仍能在本次会话的近期大头详情中展示其所属工程目录。
struct CommandLineDirectoryLedger: Sendable, Equatable {
    /// 单次采样中单个命令行进程的工作目录与 CPU 时间增量观测记录。
    struct SampleObservation: Sendable, Equatable {
        let key: AppAttributionKey
        let workingDirectory: String
        let cpuTimeNs: UInt64
        let pid: Int32
    }

    private struct ToolBucket: Sendable, Equatable {
        var lastObservedAt: Date
        var directories: [String: RecentWorkingDirectoryActivity]
    }

    /// 最多追踪的命令行工具主键数量上限。
    let maxTrackedTools: Int
    /// 单个命令行工具最多保留的近期活跃目录数量上限。
    let maxDirectoriesPerTool: Int

    private var bucketsByTool: [AppAttributionKey: ToolBucket] = [:]

    /// 创建具有有界容量限制的命令行工作目录内存台账。
    init(maxTrackedTools: Int = 64, maxDirectoriesPerTool: Int = 8) {
        self.maxTrackedTools = max(1, maxTrackedTools)
        self.maxDirectoriesPerTool = max(1, maxDirectoriesPerTool)
    }

    /// 记录一帧采样观测结果：仅采纳 `.commandLine`、非零 CPU 增量且非根目录 `"/"` 的有效工程路径，并执行有界淘汰。
    mutating func recordSample(_ observations: [SampleObservation], observedAt: Date) {
        guard !observations.isEmpty else { return }

        struct FrameDirectoryAccumulator {
            var cpuTimeNs: UInt64
            var pids: Set<Int32>
        }

        var grouped: [AppAttributionKey: [String: FrameDirectoryAccumulator]] = [:]

        for observation in observations {
            guard observation.key.kind == .commandLine,
                  observation.cpuTimeNs > 0 else {
                continue
            }
            let trimmed = observation.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let standardized = trimmed == "/" ? "/" : (trimmed as NSString).standardizingPath
            guard !standardized.isEmpty, standardized != "/" else { continue }

            var toolDirs = grouped[observation.key, default: [:]]
            if var existing = toolDirs[standardized] {
                let (sum, overflow) = existing.cpuTimeNs.addingReportingOverflow(observation.cpuTimeNs)
                existing.cpuTimeNs = overflow ? .max : sum
                existing.pids.insert(observation.pid)
                toolDirs[standardized] = existing
            } else {
                toolDirs[standardized] = FrameDirectoryAccumulator(
                    cpuTimeNs: observation.cpuTimeNs,
                    pids: [observation.pid]
                )
            }
            grouped[observation.key] = toolDirs
        }

        guard !grouped.isEmpty else { return }

        for (toolKey, frameDirectories) in grouped {
            var bucket = bucketsByTool[toolKey] ?? ToolBucket(
                lastObservedAt: observedAt,
                directories: [:]
            )
            bucket.lastObservedAt = max(bucket.lastObservedAt, observedAt)

            for (path, frameAcc) in frameDirectories {
                let deltaSeconds = Double(frameAcc.cpuTimeNs) / 1_000_000_000.0
                guard deltaSeconds.isFinite, deltaSeconds > 0 else { continue }
                let concurrentCount = max(1, frameAcc.pids.count)

                if let existing = bucket.directories[path] {
                    bucket.directories[path] = RecentWorkingDirectoryActivity(
                        path: path,
                        cpuSeconds: existing.cpuSeconds + deltaSeconds,
                        lastObservedAt: max(existing.lastObservedAt, observedAt),
                        maxConcurrentProcesses: max(existing.maxConcurrentProcesses, concurrentCount)
                    )
                } else {
                    bucket.directories[path] = RecentWorkingDirectoryActivity(
                        path: path,
                        cpuSeconds: deltaSeconds,
                        lastObservedAt: observedAt,
                        maxConcurrentProcesses: concurrentCount
                    )
                }
            }

            if bucket.directories.count > maxDirectoriesPerTool {
                let kept = Self.sortedActivities(bucket.directories.values)
                    .prefix(maxDirectoriesPerTool)
                bucket.directories = Dictionary(
                    uniqueKeysWithValues: kept.map { ($0.path, $0) }
                )
            }

            bucketsByTool[toolKey] = bucket
        }

        if bucketsByTool.count > maxTrackedTools {
            let keptTools = bucketsByTool
                .sorted { lhs, rhs in
                    if lhs.value.lastObservedAt != rhs.value.lastObservedAt {
                        return lhs.value.lastObservedAt > rhs.value.lastObservedAt
                    }
                    return lhs.key.rawKey < rhs.key.rawKey
                }
                .prefix(maxTrackedTools)
            bucketsByTool = Dictionary(uniqueKeysWithValues: keptTools.map { ($0.key, $0.value) })
        }
    }

    /// 查询指定归因主键在本次会话中累积的近期工作目录列表（按累计 CPU 秒数降序、最近观测时间降序、路径升序排列）。
    func activities(for key: AppAttributionKey) -> [RecentWorkingDirectoryActivity] {
        guard let bucket = bucketsByTool[key] else { return [] }
        return Self.sortedActivities(bucket.directories.values)
    }

    /// 清空全部内存工作目录记录（例如响应用户在设置中清空本地历史）。
    mutating func removeAll() {
        bucketsByTool.removeAll()
    }

    /// 按累计 CPU 秒数降序、最近观测时间降序与路径字典序升序对目录活动列表做稳定排序。
    private static func sortedActivities<S: Sequence>(
        _ activities: S
    ) -> [RecentWorkingDirectoryActivity] where S.Element == RecentWorkingDirectoryActivity {
        activities.sorted { lhs, rhs in
            if lhs.cpuSeconds != rhs.cpuSeconds { return lhs.cpuSeconds > rhs.cpuSeconds }
            if lhs.lastObservedAt != rhs.lastObservedAt { return lhs.lastObservedAt > rhs.lastObservedAt }
            return lhs.path < rhs.path
        }
    }
}
