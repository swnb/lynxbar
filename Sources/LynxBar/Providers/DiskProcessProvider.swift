import Darwin
import Foundation

/// 进程级磁盘 I/O 榜单排序维度：支持综合总速率、仅读取优先与仅写入优先切换。
enum DiskProcessSortMode: String, CaseIterable, Hashable, Sendable {
    case all = "All"
    case read = "Read"
    case write = "Write"
}

/// 进程级磁盘读写归因的可用性状态。
enum DiskProcessAttributionAvailability: Sendable, Equatable {
    /// 正在等待建立首次进程差值基线。
    case collecting
    /// 已产出当前用户进程的实时读写排行。
    case ready
    /// 当前环境无法枚举或读取任何进程磁盘计数。
    case unavailable
}

/// 单个进程当前打开的“可写普通文件”快照记录，用于「写入目标」按需检查。
struct ProcessWriteTarget: Sendable, Equatable, Identifiable {
    /// 规范化绝对路径，如 `/Users/alice/Downloads/archive.tar.gz`。
    let path: String
    /// 文件名，如 `archive.tar.gz`。
    let fileName: String
    /// 面向展示的父目录路径（自动将用户主目录折叠为 `~`）。
    let displayDirectory: String
    /// 文件当前字节大小（来自 `vnode_info.vi_stat.vst_size`）。
    let fileSizeBytes: UInt64
    /// 文件句柄当前偏移量（来自 `proc_fileinfo.fi_offset`）。
    let fileOffsetBytes: UInt64
    /// 文件最近修改时间（来自 `vnode_info.vi_stat.vst_mtime`）。
    let lastModifiedAt: Date?
    /// 相较上一次检查快照，该文件的体积、偏移或修改时间是否发生变化。
    let isGrowing: Bool

    var id: String { path }
}

/// 单进程写入目标检查结果状态。
enum ProcessWriteTargetInspectionState: Sendable, Equatable {
    case ready
    case exited
    case permissionDenied
}

/// 单进程「写入目标」按需检查快照。
struct ProcessWriteTargetSnapshot: Sendable, Equatable {
    let pid: Int32
    let state: ProcessWriteTargetInspectionState
    /// 进程当前工作目录（`PROC_PIDVNODEPATHINFO`）；短命临时文件场景下可作辅助定位。
    let currentWorkingDirectory: String?
    /// 当前进程持有的可写普通文件列表，已按活跃度排序。
    let targets: [ProcessWriteTarget]
    let sampledAt: Date
}

/// 进程级磁盘读写统计与单进程写入路径检查（纯 `libproc` 实现）。无状态，线程安全。
///
/// 权限边界说明：
/// - 在非 root 权限下，`proc_pid_rusage` 与 `proc_pidinfo(PROC_PIDLISTFDS)` 仅能读取当前登录用户拥有的进程；
///   `root` / 系统守护进程会返回 `EPERM`，不会伪装成 0 速率，UI 层会显式标注「当前用户进程」。
enum DiskProcessProvider {
    /// 单个进程在某一时刻的磁盘累计读写字节计数。
    struct Counter: Sendable, Equatable {
        let identity: ProcessProvider.ProcessIdentity
        let processName: String
        let readBytes: UInt64
        let writeBytes: UInt64

        var pid: Int32 { identity.pid }
    }

    /// 单个进程在采样窗口内的磁盘读写速率及本次观测会话累计读写字节数，供读写进程排行与详情弹窗展示。
    struct Usage: Sendable, Equatable, Identifiable {
        let identity: ProcessProvider.ProcessIdentity
        let name: String
        let readBytesPerSecond: Double
        let writeBytesPerSecond: Double
        /// 本次磁盘归因会话内该进程身份累计读取字节数。
        let sessionReadBytes: UInt64
        /// 本次磁盘归因会话内该进程身份累计写入字节数。
        let sessionWriteBytes: UInt64

        /// 构造进程磁盘速率与会话累计记录；会话累计字节默认为 `0` 以兼容存量测试。
        init(
            identity: ProcessProvider.ProcessIdentity,
            name: String,
            readBytesPerSecond: Double,
            writeBytesPerSecond: Double,
            sessionReadBytes: UInt64 = 0,
            sessionWriteBytes: UInt64 = 0
        ) {
            self.identity = identity
            self.name = name
            self.readBytesPerSecond = readBytesPerSecond
            self.writeBytesPerSecond = writeBytesPerSecond
            self.sessionReadBytes = sessionReadBytes
            self.sessionWriteBytes = sessionWriteBytes
        }

        var pid: Int32 { identity.pid }
        var id: ProcessProvider.ProcessIdentity { identity }
        var totalBytesPerSecond: Double {
            readBytesPerSecond + writeBytesPerSecond
        }

        /// 本次观测会话内的读取与写入累计总字节数（溢出饱和保护）。
        var sessionTotalBytes: UInt64 {
            let (sum, overflow) = sessionReadBytes.addingReportingOverflow(sessionWriteBytes)
            return overflow ? .max : sum
        }

        /// 用缓存解析出的应用本地化显示名替换底层进程名，并完整保留实时速率与会话累计字节。
        func replacingName(with displayName: String) -> Self {
            Self(
                identity: identity,
                name: displayName,
                readBytesPerSecond: readBytesPerSecond,
                writeBytesPerSecond: writeBytesPerSecond,
                sessionReadBytes: sessionReadBytes,
                sessionWriteBytes: sessionWriteBytes
            )
        }
    }

    /// 单次进程磁盘计数采样结果。
    enum Snapshot: Sendable, Equatable {
        case success([Counter])
        case unavailable
    }

    /// 用于纯函数单元测试的原始打开文件描述符信息。
    struct RawOpenVNode: Sendable, Equatable {
        let path: String
        let openFlags: UInt32
        let mode: UInt16
        let fileSizeBytes: UInt64
        let fileOffsetBytes: UInt64
        let modifiedTimeSeconds: Int64
    }

    /// XNU `bsd/sys/fcntl.h` 内核打开标志 `FWRITE`（写入权限位，覆盖 `O_WRONLY` 与 `O_RDWR`）。
    static let kernelWriteFlag: UInt32 = 0x0002

    /// 采样当前用户所有可读进程的累计磁盘读写字节数（`proc_pid_rusage` + `RUSAGE_INFO_V4`）。
    static func sampleCounters() -> Snapshot {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return .unavailable }

        let capacity = ProcessProvider.pidBufferCapacity(estimatedCount: estimatedCount)
        var pids = [Int32](repeating: 0, count: capacity)
        let bufferBytes = ProcessProvider.pidBufferByteSize(slotCount: capacity)
        let written = proc_listallpids(&pids, bufferBytes)
        let count = ProcessProvider.boundedPIDCount(written: written, capacity: capacity)
        guard count > 0 else { return .unavailable }

        var counters: [Counter] = []
        counters.reserveCapacity(count / 2)

        for index in 0..<count {
            let pid = pids[index]
            guard pid > 0 else { continue }

            var bsdInfo = proc_bsdinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize else {
                continue
            }

            var usage = rusage_info_v4()
            let rusageStatus = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePointer in
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePointer)
                }
            }
            guard rusageStatus == 0 else { continue }

            let name = processName(for: pid, bsdInfo: bsdInfo)
            let identity = ProcessProvider.ProcessIdentity(
                pid: pid,
                startTime: bsdInfo.pbi_start_tvsec
            )
            counters.append(Counter(
                identity: identity,
                processName: name,
                readBytes: usage.ri_diskio_bytesread,
                writeBytes: usage.ri_diskio_byteswritten
            ))
        }

        guard !counters.isEmpty else { return .unavailable }
        return .success(counters)
    }

    /// 纯函数：根据相邻两次进程累计读写字节与真实时间间隔，计算活跃读写进程排行并附带会话累计总量。
    ///
    /// 使用 `ProcessIdentity (pid + startTime)` 作为唯一键，防止 PID 被新进程复用时产出错误差值；
    /// 首次出现的进程或计数回退的进程不产出虚假速率。
    static func rates(
        current: [Counter],
        previous: [ProcessProvider.ProcessIdentity: Counter],
        elapsed: TimeInterval,
        sessionTotals: [ProcessProvider.ProcessIdentity: (read: UInt64, write: UInt64)] = [:]
    ) -> [Usage] {
        guard elapsed.isFinite, elapsed > 0 else { return [] }

        var active: [Usage] = []
        for counter in current {
            guard let prior = previous[counter.identity] else { continue }
            let readDelta = counter.readBytes >= prior.readBytes
                ? counter.readBytes - prior.readBytes
                : 0
            let writeDelta = counter.writeBytes >= prior.writeBytes
                ? counter.writeBytes - prior.writeBytes
                : 0
            guard readDelta > 0 || writeDelta > 0 else { continue }
            let totals = sessionTotals[counter.identity] ?? (0, 0)

            active.append(Usage(
                identity: counter.identity,
                name: counter.processName,
                readBytesPerSecond: Double(readDelta) / elapsed,
                writeBytesPerSecond: Double(writeDelta) / elapsed,
                sessionReadBytes: totals.read,
                sessionWriteBytes: totals.write
            ))
        }

        return sorted(active, by: .all)
    }

    /// 按指定排序维度（`All / Read / Write`）对进程磁盘活跃列表做严格弱序排序（NaN 安全，具备稳定次级排序与 PID 兜底）。
    static func sorted(_ usages: [Usage], by mode: DiskProcessSortMode) -> [Usage] {
        usages.sorted { lhs, rhs in
            let lhsTotal = sortableRate(lhs.totalBytesPerSecond)
            let rhsTotal = sortableRate(rhs.totalBytesPerSecond)
            let lhsRead = sortableRate(lhs.readBytesPerSecond)
            let rhsRead = sortableRate(rhs.readBytesPerSecond)
            let lhsWrite = sortableRate(lhs.writeBytesPerSecond)
            let rhsWrite = sortableRate(rhs.writeBytesPerSecond)

            switch mode {
            case .all:
                if lhsTotal != rhsTotal { return lhsTotal > rhsTotal }
                if lhsWrite != rhsWrite { return lhsWrite > rhsWrite }
                if lhsRead != rhsRead { return lhsRead > rhsRead }
                if lhs.sessionTotalBytes != rhs.sessionTotalBytes {
                    return lhs.sessionTotalBytes > rhs.sessionTotalBytes
                }
            case .read:
                if lhsRead != rhsRead { return lhsRead > rhsRead }
                if lhsTotal != rhsTotal { return lhsTotal > rhsTotal }
                if lhs.sessionReadBytes != rhs.sessionReadBytes {
                    return lhs.sessionReadBytes > rhs.sessionReadBytes
                }
            case .write:
                if lhsWrite != rhsWrite { return lhsWrite > rhsWrite }
                if lhsTotal != rhsTotal { return lhsTotal > rhsTotal }
                if lhs.sessionWriteBytes != rhs.sessionWriteBytes {
                    return lhs.sessionWriteBytes > rhs.sessionWriteBytes
                }
            }
            return lhs.pid < rhs.pid
        }
    }

    /// 将非有限速率映射为负无穷，保证 `Array.sorted` 严格弱序在极端浮点输入下永不崩溃。
    private static func sortableRate(_ value: Double) -> Double {
        value.isFinite ? value : -Double.infinity
    }

    /// 按需检查单个进程当前持有的可写普通文件句柄与工作目录（`PROC_PIDLISTFDS` + `PROC_PIDFDVNODEPATHINFO`）。
    ///
    /// 仅在用户点击具体进程打开「写入目标」检查面板时调用，不参与后台常驻轮询。
    static func inspectWriteTargets(
        pid: Int32,
        previousTargets: [String: ProcessWriteTarget] = [:],
        now: Date = Date(),
        homeDirectory: String = NSHomeDirectory()
    ) -> ProcessWriteTargetSnapshot {
        guard pid > 0 else {
            return ProcessWriteTargetSnapshot(
                pid: pid,
                state: .exited,
                currentWorkingDirectory: nil,
                targets: [],
                sampledAt: now
            )
        }

        // 先校验进程是否存活以及当前用户是否有访问权限。
        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        errno = 0
        let bsdResult = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
        if bsdResult <= 0 {
            let state: ProcessWriteTargetInspectionState = (errno == EPERM || errno == EACCES)
                ? .permissionDenied
                : .exited
            return ProcessWriteTargetSnapshot(
                pid: pid,
                state: state,
                currentWorkingDirectory: nil,
                targets: [],
                sampledAt: now
            )
        }

        // 读取进程工作目录（cwd）。
        var pathInfo = proc_vnodepathinfo()
        let pathInfoSize = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        let cwd: String?
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &pathInfo, pathInfoSize) == pathInfoSize {
            let rawCwd = cString(from: pathInfo.pvi_cdir.vip_path, capacity: Int(MAXPATHLEN))
            cwd = rawCwd.isEmpty ? nil : rawCwd
        } else {
            cwd = nil
        }

        // 枚举该进程打开的所有文件描述符。
        errno = 0
        let requiredBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard requiredBytes > 0 else {
            let state: ProcessWriteTargetInspectionState = (errno == EPERM || errno == EACCES)
                ? .permissionDenied
                : .ready
            return ProcessWriteTargetSnapshot(
                pid: pid,
                state: state,
                currentWorkingDirectory: cwd,
                targets: [],
                sampledAt: now
            )
        }

        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let slotCount = Int(requiredBytes) / fdStride + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: slotCount)
        let actualBytes = proc_pidinfo(
            pid,
            PROC_PIDLISTFDS,
            0,
            &fds,
            Int32(slotCount * fdStride)
        )
        let fdCount = max(0, min(Int(actualBytes) / fdStride, slotCount))

        var rawVNodes: [RawOpenVNode] = []
        let vnodeInfoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
        for index in 0..<fdCount {
            let fdInfo = fds[index]
            guard fdInfo.proc_fdtype == PROX_FDTYPE_VNODE else { continue }

            var vnodeInfo = vnode_fdinfowithpath()
            let readSize = proc_pidfdinfo(
                pid,
                fdInfo.proc_fd,
                PROC_PIDFDVNODEPATHINFO,
                &vnodeInfo,
                vnodeInfoSize
            )
            guard readSize == vnodeInfoSize else { continue }

            let path = cString(from: vnodeInfo.pvip.vip_path, capacity: Int(MAXPATHLEN))
            guard !path.isEmpty else { continue }

            rawVNodes.append(RawOpenVNode(
                path: path,
                openFlags: vnodeInfo.pfi.fi_openflags,
                mode: vnodeInfo.pvip.vip_vi.vi_stat.vst_mode,
                fileSizeBytes: vnodeInfo.pvip.vip_vi.vi_stat.vst_size >= 0
                    ? UInt64(vnodeInfo.pvip.vip_vi.vi_stat.vst_size)
                    : 0,
                fileOffsetBytes: vnodeInfo.pfi.fi_offset >= 0
                    ? UInt64(vnodeInfo.pfi.fi_offset)
                    : 0,
                modifiedTimeSeconds: vnodeInfo.pvip.vip_vi.vi_stat.vst_mtime
            ))
        }

        let targets = filterAndRankWriteTargets(
            rawVNodes,
            previousTargets: previousTargets,
            now: now,
            homeDirectory: homeDirectory
        )
        return ProcessWriteTargetSnapshot(
            pid: pid,
            state: .ready,
            currentWorkingDirectory: cwd,
            targets: targets,
            sampledAt: now
        )
    }

    /// 纯函数：过滤出可写常规文件句柄、按路径去重、标记活跃增长并按写入活跃度排序。
    static func filterAndRankWriteTargets(
        _ rawVNodes: [RawOpenVNode],
        previousTargets: [String: ProcessWriteTarget],
        now: Date = Date(),
        homeDirectory: String = NSHomeDirectory()
    ) -> [ProcessWriteTarget] {
        var dedupedByPath: [String: ProcessWriteTarget] = [:]

        for raw in rawVNodes {
            // 仅保留带有写入标志（FWRITE）的常规文件（S_IFREG），排除设备节点与只读文件。
            guard (raw.openFlags & kernelWriteFlag) != 0,
                  (UInt32(raw.mode) & UInt32(S_IFMT)) == UInt32(S_IFREG),
                  !raw.path.isEmpty,
                  !raw.path.hasPrefix("/dev/") else {
                continue
            }

            let normalizedPath = (raw.path as NSString).standardizingPath
            let url = URL(fileURLWithPath: normalizedPath)
            let fileName = url.lastPathComponent
            let directoryPath = url.deletingLastPathComponent().path
            let displayDirectory = abbreviatedPath(directoryPath, homeDirectory: homeDirectory)
            let modifiedAt = raw.modifiedTimeSeconds > 0
                ? Date(timeIntervalSince1970: TimeInterval(raw.modifiedTimeSeconds))
                : nil

            let prior = previousTargets[normalizedPath]
            let isGrowing: Bool
            if let prior {
                let sizeChanged = raw.fileSizeBytes != prior.fileSizeBytes
                let offsetChanged = raw.fileOffsetBytes != prior.fileOffsetBytes
                let mtimeAdvanced: Bool = {
                    guard let modifiedAt, let priorModified = prior.lastModifiedAt else {
                        return false
                    }
                    return modifiedAt > priorModified
                }()
                isGrowing = sizeChanged || offsetChanged || mtimeAdvanced
            } else {
                isGrowing = false
            }

            let candidate = ProcessWriteTarget(
                path: normalizedPath,
                fileName: fileName.isEmpty ? normalizedPath : fileName,
                displayDirectory: displayDirectory,
                fileSizeBytes: raw.fileSizeBytes,
                fileOffsetBytes: raw.fileOffsetBytes,
                lastModifiedAt: modifiedAt,
                isGrowing: isGrowing
            )

            // 同一进程以多个 FD 打开同一路径时，保留活跃度更高的那一条。
            if let existing = dedupedByPath[normalizedPath] {
                let preferCandidate = (candidate.isGrowing && !existing.isGrowing)
                    || (candidate.fileOffsetBytes > existing.fileOffsetBytes)
                    || (candidate.fileSizeBytes > existing.fileSizeBytes)
                if preferCandidate {
                    dedupedByPath[normalizedPath] = candidate
                }
            } else {
                dedupedByPath[normalizedPath] = candidate
            }
        }

        let recentThreshold = now.addingTimeInterval(-10)
        return dedupedByPath.values.sorted { lhs, rhs in
            if lhs.isGrowing != rhs.isGrowing { return lhs.isGrowing }
            let lhsRecent = (lhs.lastModifiedAt ?? .distantPast) >= recentThreshold
            let rhsRecent = (rhs.lastModifiedAt ?? .distantPast) >= recentThreshold
            if lhsRecent != rhsRecent { return lhsRecent }
            let lhsMtime = lhs.lastModifiedAt ?? .distantPast
            let rhsMtime = rhs.lastModifiedAt ?? .distantPast
            if lhsMtime != rhsMtime { return lhsMtime > rhsMtime }
            if lhs.fileSizeBytes != rhs.fileSizeBytes { return lhs.fileSizeBytes > rhs.fileSizeBytes }
            return lhs.path < rhs.path
        }
    }

    /// 将用户主目录前缀折叠为 `~`，方便在紧凑面板中完整阅读路径层级。
    static func abbreviatedPath(_ path: String, homeDirectory: String = NSHomeDirectory()) -> String {
        guard !homeDirectory.isEmpty else { return path }
        let trimmedHome = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        if path == trimmedHome { return "~" }
        if path.hasPrefix(trimmedHome + "/") {
            return "~" + path.dropFirst(trimmedHome.count)
        }
        return path
    }

    // MARK: - Private libproc Helpers

    /// 解析进程名称：优先取 `proc_name`（最长 32 字节），空值时回落到 `pbi_comm` 或 `PID`。
    private static func processName(for pid: Int32, bsdInfo: proc_bsdinfo) -> String {
        var nameBuffer = [CChar](repeating: 0, count: 64)
        let length = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
        if length > 0 {
            let name = String(decoding: nameBuffer.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        let comm = cString(from: bsdInfo.pbi_comm, capacity: Int(MAXCOMLEN))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return comm.isEmpty ? "PID \(pid)" : comm
    }

    /// 读取固定长度 C 字符串结构体字段为 Swift `String`。
    private static func cString<T>(from field: T, capacity: Int) -> String {
        withUnsafePointer(to: field) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                String(cString: $0)
            }
        }
    }
}

/// 进程级磁盘读写归因状态机，隔离冷启动基线、最小采样节流、按身份会话累计与失败降级。
struct DiskProcessAttributionTracker: Sendable {
    private struct SessionAccumulator: Sendable {
        var processName: String
        var readBytes: UInt64
        var writeBytes: UInt64
    }

    private(set) var availability: DiskProcessAttributionAvailability = .collecting
    private(set) var usages: [DiskProcessProvider.Usage] = []
    private(set) var sessionStartedAt: Date?

    private var previousCounters: [ProcessProvider.ProcessIdentity: DiskProcessProvider.Counter] = [:]
    private var sessionTotalsByIdentity: [ProcessProvider.ProcessIdentity: SessionAccumulator] = [:]
    private var lastSuccessAt: Date?
    private var lastAttemptAt: Date?
    private var inFlight = false

    /// 判断是否允许发起新一轮进程磁盘采样，并在允许时标记 `inFlight`（时钟回拨时不阻塞采样）。
    mutating func beginAttempt(
        at now: Date,
        minimumInterval: TimeInterval
    ) -> Bool {
        guard !inFlight else { return false }
        if let lastAttemptAt {
            let elapsed = now.timeIntervalSince(lastAttemptAt)
            if elapsed >= 0, elapsed < minimumInterval {
                return false
            }
        }
        inFlight = true
        lastAttemptAt = now
        return true
    }

    /// 采样被外部取消时复位 `inFlight`，不丢弃已有基线。
    mutating func cancelAttempt() {
        inFlight = false
    }

    /// 提交一次 `proc_pid_rusage` 快照结果，更新差值基线、活跃读写排行与本次会话累计读写字节数。
    /// 即使系统时钟短暂回拨（`elapsed <= 0`），仍按 `ProcessIdentity` 单调累加字节并清理已退出进程，仅跳过瞬时速率除法。
    mutating func finish(
        _ snapshot: DiskProcessProvider.Snapshot,
        at now: Date
    ) {
        inFlight = false
        switch snapshot {
        case let .success(counters):
            let byIdentity = Dictionary(uniqueKeysWithValues: counters.map { ($0.identity, $0) })
            if let lastSuccessAt {
                let currentTotals = accumulateSessionTotals(current: counters)
                let elapsed = now.timeIntervalSince(lastSuccessAt)
                if elapsed.isFinite, elapsed > 0 {
                    usages = DiskProcessProvider.rates(
                        current: counters,
                        previous: previousCounters,
                        elapsed: elapsed,
                        sessionTotals: currentTotals
                    )
                } else {
                    usages = []
                }
                availability = .ready
            } else {
                sessionStartedAt = now
                sessionTotalsByIdentity = [:]
                usages = []
                availability = .collecting
            }
            previousCounters = byIdentity
            lastSuccessAt = now
        case .unavailable:
            previousCounters = [:]
            sessionTotalsByIdentity = [:]
            sessionStartedAt = nil
            lastSuccessAt = nil
            usages = []
            availability = .unavailable
        }
    }

    /// 按进程身份查询当前归因会话中的最新读写状态：活跃返回实时速率与累计值，转空闲仍存活返回 `0 B/s` 与累计值，已退出返回 `nil`。
    func sessionUsage(identity: ProcessProvider.ProcessIdentity) -> DiskProcessProvider.Usage? {
        if let active = usages.first(where: { $0.identity == identity }) {
            return active
        }
        guard let accumulated = sessionTotalsByIdentity[identity] else { return nil }
        return DiskProcessProvider.Usage(
            identity: identity,
            name: accumulated.processName,
            readBytesPerSecond: 0,
            writeBytesPerSecond: 0,
            sessionReadBytes: accumulated.readBytes,
            sessionWriteBytes: accumulated.writeBytes
        )
    }

    /// 按 `ProcessIdentity (pid + startTime)` 累加存活进程会话读写字节数，自动清理已退出或被复用的进程条目。
    private mutating func accumulateSessionTotals(
        current: [DiskProcessProvider.Counter]
    ) -> [ProcessProvider.ProcessIdentity: (read: UInt64, write: UInt64)] {
        var nextTotals: [ProcessProvider.ProcessIdentity: SessionAccumulator] = [:]
        nextTotals.reserveCapacity(current.count)
        var projected: [ProcessProvider.ProcessIdentity: (read: UInt64, write: UInt64)] = [:]
        projected.reserveCapacity(current.count)

        for counter in current {
            var accumulated = sessionTotalsByIdentity[counter.identity] ?? SessionAccumulator(
                processName: counter.processName,
                readBytes: 0,
                writeBytes: 0
            )
            accumulated.processName = counter.processName
            if let baseline = previousCounters[counter.identity] {
                let readDelta = counter.readBytes >= baseline.readBytes
                    ? counter.readBytes - baseline.readBytes
                    : 0
                let writeDelta = counter.writeBytes >= baseline.writeBytes
                    ? counter.writeBytes - baseline.writeBytes
                    : 0
                let (nextRead, readOverflow) = accumulated.readBytes.addingReportingOverflow(readDelta)
                let (nextWrite, writeOverflow) = accumulated.writeBytes.addingReportingOverflow(writeDelta)
                accumulated.readBytes = readOverflow ? .max : nextRead
                accumulated.writeBytes = writeOverflow ? .max : nextWrite
            }
            nextTotals[counter.identity] = accumulated
            projected[counter.identity] = (accumulated.readBytes, accumulated.writeBytes)
        }

        sessionTotalsByIdentity = nextTotals
        return projected
    }
}
