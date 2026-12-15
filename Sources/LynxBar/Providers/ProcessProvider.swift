import Foundation
import os

/// 进程采集（`/bin/ps` + `libproc` 混合模式，失败时自动降级回纯 `libproc`）。无状态，线程安全。
enum ProcessProvider {
    /// 进程身份。仅用 pid 不足以识别 —— pid 会被复用，
    /// 沿用旧进程的 CPU 时间基线会算出错误的差值（且因 current < previous
    /// 而静默变成 0%，把「不知道」显示成「空闲」）。
    /// 口径与 design.md 既定的「PID + start time」一致。
    struct ProcessIdentity: Hashable, Sendable {
        let pid: Int32
        /// 进程启动时刻（秒）。来自 `proc_bsdinfo.pbi_start_tvsec`。
        let startTime: UInt64
    }

    /// `/bin/ps` 单行快照数据（覆盖所有用户与短生命周期进程）。
    struct PSSnapshotRow: Sendable, Equatable {
        let pid: Int32
        /// 内核调度器报告的原始 `%CPU`（单核 100% 口径，如 120.0 表示 1.2 核）。
        let cpuPercent: Double
        /// 驻留内存字节数（由 `ps` 输出的 KiB 换算）。
        let rssBytes: UInt64
        /// 清洗后的进程可读名称（保留空格与括号，不被 16 字节截断）。
        let name: String
        /// 当 `comm` 为绝对路径时保留完整可执行路径，供应用级归因提取 `.app` 包归属。
        let executablePath: String?

        /// 构造 `/bin/ps` 单行解析记录，兼容不提供绝对路径的既有调用。
        init(
            pid: Int32,
            cpuPercent: Double,
            rssBytes: UInt64,
            name: String,
            executablePath: String? = nil
        ) {
            self.pid = pid
            self.cpuPercent = cpuPercent
            self.rssBytes = rssBytes
            self.name = name
            self.executablePath = executablePath
        }
    }

    struct RawProcess: Sendable {
        let pid: Int32
        /// 可选的完整缓存身份；无法读取 `PROC_PIDTBSDINFO` 的内核/受保护进程为 `nil`。
        let identity: ProcessIdentity?
        let name: String
        let cpuTimeNs: UInt64
        let prevCpuTimeNs: UInt64?
        /// 来自 `/bin/ps` 的瞬时整机 CPU 占比（`0...1`）；为 `nil` 时回落到 `cpuTimeNs` 差值计算。
        let instantCPUUsage: Double?
        let memoryBytes: UInt64
        /// 动作精确身份；存量测试/网络显示/不可读系统进程可省略，不能用秒级缓存 identity 伪造。
        let actionIdentity: ProcessKernelIdentity?
        /// 可选规范化可执行文件绝对路径，用于低开销解析 `.app` 包或 CLI 工具归因主键。
        let executablePath: String?

        /// 使用完整 `ProcessIdentity` 构造原始采样记录（兼容存量调用与测试）。
        init(
            identity: ProcessIdentity,
            name: String,
            cpuTimeNs: UInt64,
            prevCpuTimeNs: UInt64?,
            memoryBytes: UInt64,
            actionIdentity: ProcessKernelIdentity? = nil,
            instantCPUUsage: Double? = nil,
            executablePath: String? = nil
        ) {
            self.pid = identity.pid
            self.identity = identity
            self.name = name
            self.cpuTimeNs = cpuTimeNs
            self.prevCpuTimeNs = prevCpuTimeNs
            self.instantCPUUsage = instantCPUUsage
            self.memoryBytes = memoryBytes
            self.actionIdentity = actionIdentity
            self.executablePath = executablePath
        }

        /// 使用显式 `pid` 与可选 `identity` 构造原始采样记录，允许仅可只读展示的系统/内核进程。
        init(
            pid: Int32,
            identity: ProcessIdentity?,
            name: String,
            cpuTimeNs: UInt64,
            prevCpuTimeNs: UInt64?,
            memoryBytes: UInt64,
            actionIdentity: ProcessKernelIdentity? = nil,
            instantCPUUsage: Double? = nil,
            executablePath: String? = nil
        ) {
            self.pid = pid
            self.identity = identity
            self.name = name
            self.cpuTimeNs = cpuTimeNs
            self.prevCpuTimeNs = prevCpuTimeNs
            self.instantCPUUsage = instantCPUUsage
            self.memoryBytes = memoryBytes
            self.actionIdentity = actionIdentity
            self.executablePath = executablePath
        }
    }

    /// Cached Mach timebase numerator/denominator (`numer / denom` nanoseconds per tick).
    /// On Apple Silicon this is typically `125 / 3` (~41.67 ns/tick); falls back to 1:1 if unavailable.
    private static let machTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom > 0 else {
            return mach_timebase_info_data_t(numer: 1, denom: 1)
        }
        return info
    }()

    /// Extra PID slots reserved between sizing (`proc_listallpids(nil, 0)`) and buffer population
    /// so processes spawned in the gap are not truncated.
    static let pidBufferHeadroom = 64

    /// `/bin/ps` 子进程超时上限（秒），防止极端高负载下阻塞采样循环。
    static let psCommandTimeout: TimeInterval = 2.0

    /// 查询当前系统的逻辑 CPU 核心数（下限为 1）。
    static var logicalCores: Int {
        var num: Int32 = 0
        var size = MemoryLayout<Int32>.size
        sysctlbyname("hw.logicalcpu", &num, &size, nil, 0)
        return max(1, Int(num))
    }

    /// Computes the Int32 element capacity to allocate for `proc_listallpids` given its initial estimate.
    /// Adds `pidBufferHeadroom` slots to absorb processes created between the sizing and fill calls.
    static func pidBufferCapacity(estimatedCount: Int32) -> Int {
        guard estimatedCount > 0 else { return 0 }
        return Int(estimatedCount) + pidBufferHeadroom
    }

    /// Converts an Int32 PID slot count into the byte size expected by `proc_listallpids(&pids, bufferByteSize)`.
    /// Unlike `proc_listpids`, `proc_listallpids` accepts a byte count in `buffersize` while returning a PID count,
    /// so passing `pidCount` directly truncates ~75% of running processes. Saturates safely on overflow.
    static func pidBufferByteSize(slotCount: Int) -> Int32 {
        guard slotCount > 0 else { return 0 }
        let stride = MemoryLayout<Int32>.stride
        let maxAlignedBytes = Int32(Int(Int32.max) / stride * stride)
        let (byteCount, overflow) = slotCount.multipliedReportingOverflow(by: stride)
        if overflow || byteCount > Int(maxAlignedBytes) {
            return maxAlignedBytes
        }
        return Int32(byteCount)
    }

    /// Bounds the PID loop count to `min(Int(written), capacity)` (clamped below at `0`) so kernel
    /// return values never index past the allocated `pids` array.
    static func boundedPIDCount(written: Int32, capacity: Int) -> Int {
        guard written > 0, capacity > 0 else { return 0 }
        return min(Int(written), capacity)
    }

    /// Converts Mach absolute time `ticks` (`pti_total_user &+ pti_total_system`) to nanoseconds using
    /// overflow-safe quotient/remainder arithmetic, saturating to `UInt64.max` rather than trapping.
    static func machTicksToNanoseconds(_ ticks: UInt64, numer: UInt32, denom: UInt32) -> UInt64 {
        guard denom > 0 else { return 0 }
        if numer == denom { return ticks }
        let d = UInt64(denom)
        let n = UInt64(numer)
        let quotient = ticks / d
        let remainder = ticks % d
        let (highPart, mulOverflow) = quotient.multipliedReportingOverflow(by: n)
        if mulOverflow { return .max }
        // `remainder < d <= UInt32.max` and `n <= UInt32.max`, so `remainder * n` never overflows `UInt64`.
        let lowPart = (remainder * n) / d
        let (total, addOverflow) = highPart.addingReportingOverflow(lowPart)
        return addOverflow ? .max : total
    }

    /// 将 `/bin/ps` 的单核百分比 `pcpu`（例如 `100.0` 表示占满 1 个核）按逻辑核心数归一化为整机 `0...1` 占比。
    static func normalizedCPUUsage(psPercent: Double, cores: Int) -> Double? {
        guard psPercent.isFinite, psPercent >= 0, cores > 0 else { return nil }
        let normalized = (psPercent / 100.0) / Double(cores)
        return min(max(normalized, 0), 1)
    }

    /// 计算单个进程在 `elapsed` 秒内的 CPU 占用（0...1）。
    ///
    /// 无基线（进程首次出现）返回 nil —— 此时 `current` 是进程自启动以来的
    /// 全部 CPU 时间，当作本次窗口的用量会得到 100%，是错的。
    static func cpuUsage(
        current: UInt64,
        previous: UInt64?,
        elapsed: TimeInterval,
        cores: Int
    ) -> Double? {
        guard let previous, elapsed.isFinite, elapsed > 0, cores > 0 else { return nil }
        let delta = current > previous ? current - previous : 0
        let capacity = elapsed * 1_000_000_000 * Double(cores)
        guard capacity > 0 else { return nil }
        return min(max(Double(delta) / capacity, 0), 1)
    }

    /// 解析单个 `RawProcess` 的最终 CPU 占比：优先使用 `/bin/ps` 瞬时占比，缺失时回落到 `libproc` 差值计算。
    static func resolvedCPUUsage(
        for raw: RawProcess,
        elapsed: TimeInterval,
        cores: Int
    ) -> Double? {
        if let instant = raw.instantCPUUsage, instant.isFinite {
            return min(max(instant, 0), 1)
        }
        return cpuUsage(
            current: raw.cpuTimeNs,
            previous: raw.prevCpuTimeNs,
            elapsed: elapsed,
            cores: cores
        )
    }

    /// 解析 `/bin/ps -Axo pid=,pcpu=,rss=,comm=` 的输出文本。
    ///
    /// 前三列为无空白数值字段，行尾剩余部分整体视为命令路径/名称，从而完整支持含空格与括号的进程名。
    static func parsePSOutput(_ text: String) -> [PSSnapshotRow] {
        var rowsByPID: [Int32: PSSnapshotRow] = [:]
        var orderedPIDs: [Int32] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.drop(while: isASCIIWhitespace)
            guard !line.isEmpty else { continue }

            guard let (pidToken, afterPID) = nextToken(in: line),
                  let (cpuToken, afterCPU) = nextToken(in: afterPID),
                  let (rssToken, afterRSS) = nextToken(in: afterCPU),
                  let pid = Int32(pidToken), pid >= 0,
                  let cpuPercent = Double(cpuToken), cpuPercent.isFinite, cpuPercent >= 0,
                  let rssKiB = UInt64(rssToken) else {
                continue
            }

            let (rssBytes, overflow) = rssKiB.multipliedReportingOverflow(by: 1_024)
            let execPath = normalizedPSExecutablePath(afterRSS)
            let name = normalizedPSCommandName(afterRSS, pid: pid)
            let row = PSSnapshotRow(
                pid: pid,
                cpuPercent: cpuPercent,
                rssBytes: overflow ? .max : rssBytes,
                name: name,
                executablePath: execPath
            )
            if rowsByPID[pid] == nil {
                orderedPIDs.append(pid)
            }
            rowsByPID[pid] = row
        }

        return orderedPIDs.compactMap { rowsByPID[$0] }
    }

    /// 提取并清洗 `/bin/ps` 的绝对可执行路径（去除尾部多余 `/`），非绝对路径返回 `nil`。
    static func normalizedPSExecutablePath(_ rawCommand: Substring) -> String? {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        var end = trimmed.endIndex
        while end > trimmed.index(after: trimmed.startIndex),
              trimmed[trimmed.index(before: end)] == "/" {
            end = trimmed.index(before: end)
        }
        return String(trimmed[..<end])
    }

    /// 清洗 `/bin/ps` 输出的 `comm` 字段：绝对路径提取最后一段可执行文件名，非路径文本原样保留。
    static func normalizedPSCommandName(_ rawCommand: Substring, pid: Int32) -> String {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "pid \(pid)" }

        if trimmed.hasPrefix("/") {
            var end = trimmed.endIndex
            while end > trimmed.startIndex, trimmed[trimmed.index(before: end)] == "/" {
                end = trimmed.index(before: end)
            }
            let cleaned = trimmed[..<end]
            if let slash = cleaned.lastIndex(of: "/") {
                let basename = cleaned[cleaned.index(after: slash)...]
                if !basename.isEmpty {
                    return String(basename)
                }
            }
        }
        return trimmed
    }

    /// 合并 `/bin/ps` 全量进程快照与 `libproc` 元数据，保留全用户/短命进程可见性与当前用户精确身份/内存。
    static func merge(
        psRows: [PSSnapshotRow],
        libprocSample: (raw: [RawProcess], cpuTimes: [ProcessIdentity: UInt64]),
        cores: Int,
        bsdMetadataLookup: (Int32) -> (identity: ProcessIdentity, actionIdentity: ProcessKernelIdentity?)? =
            ProcessProvider.bsdMetadata(for:)
    ) -> (raw: [RawProcess], cpuTimes: [ProcessIdentity: UInt64]) {
        var libprocByPID: [Int32: RawProcess] = [:]
        libprocByPID.reserveCapacity(libprocSample.raw.count)
        for process in libprocSample.raw {
            libprocByPID[process.pid] = process
        }

        var merged: [RawProcess] = []
        merged.reserveCapacity(psRows.count)

        for row in psRows {
            let instantUsage = normalizedCPUUsage(psPercent: row.cpuPercent, cores: cores)
            if let libproc = libprocByPID[row.pid] {
                let fallbackPIDName = "pid \(row.pid)"
                let displayName = row.name == fallbackPIDName ? libproc.name : row.name
                let memoryBytes = libproc.memoryBytes > 0 ? libproc.memoryBytes : row.rssBytes
                merged.append(RawProcess(
                    pid: row.pid,
                    identity: libproc.identity,
                    name: displayName,
                    cpuTimeNs: libproc.cpuTimeNs,
                    prevCpuTimeNs: libproc.prevCpuTimeNs,
                    memoryBytes: memoryBytes,
                    actionIdentity: libproc.actionIdentity,
                    instantCPUUsage: instantUsage,
                    executablePath: libproc.executablePath ?? row.executablePath
                ))
            } else {
                let metadata = row.pid > 0 ? bsdMetadataLookup(row.pid) : nil
                merged.append(RawProcess(
                    pid: row.pid,
                    identity: metadata?.identity,
                    name: row.name,
                    cpuTimeNs: 0,
                    prevCpuTimeNs: nil,
                    memoryBytes: row.rssBytes,
                    actionIdentity: metadata?.actionIdentity,
                    instantCPUUsage: instantUsage,
                    executablePath: row.executablePath
                ))
            }
        }

        return (merged, libprocSample.cpuTimes)
    }

    /// 进程可执行路径缓存：同一 `(pid, startTime)` 存活期间路径不变，避免后台归因每轮重复调用 `proc_pidpath`。
    private static let executablePathCache = OSAllocatedUnfairLock(
        initialState: [ProcessIdentity: String]()
    )
    private static let executablePathCacheCapacity = 512

    /// 后台轻量采样入口：空闲期仅运行零 fork 的 `libproc` 增量采样；系统总 CPU 升高时按需补充 `/bin/ps` 以覆盖跨用户系统进程与短命子进程。
    static func sampleBackground(
        previous: [ProcessIdentity: UInt64],
        includeCrossUserPS: Bool,
        cores: Int = ProcessProvider.logicalCores
    ) -> (raw: [RawProcess], cpuTimes: [ProcessIdentity: UInt64]) {
        if includeCrossUserPS {
            return sample(previous: previous, cores: cores)
        }
        return sampleLibproc(previous: previous)
    }

    /// 将单帧原始进程快照聚合为应用级 `CPUAttributionDelta`（纯函数，可用于离线单测）。
    ///
    /// - 优先使用 `libproc` 单调累计 `cpuTimeNs` 差值实现跨长间隔的无损积分；
    /// - 对无 `prevCpuTimeNs` 的跨用户系统进程或新短命进程，使用 `/bin/ps` 瞬时占比乘以窗口容量估算本周期贡献；
    /// - 绝不将无基线的首次进程全生命周期 `cpuTimeNs` 计入本窗口。
    static func buildAttributionDelta(
        from raw: [RawProcess],
        start: Date,
        end: Date,
        cores: Int,
        bundleMetadataProvider: (String) -> AppBundleMetadata = {
            AppBundleMetadataCache.shared.metadata(forBundlePath: $0)
        }
    ) -> CPUAttributionDelta? {
        let elapsed = end.timeIntervalSince(start)
        guard elapsed.isFinite, elapsed > 0, cores > 0, !raw.isEmpty else { return nil }

        struct AppAccumulator {
            let key: AppAttributionKey
            var displayName: String
            var bundlePath: String?
            var cpuTimeNs: UInt64
            var instantRatioSum: Double
            var pids: Set<Int32>
        }

        let capacityNs = elapsed * 1_000_000_000.0 * Double(cores)
        var byApp: [AppAttributionKey: AppAccumulator] = [:]
        var totalTrackedNs: UInt64 = 0

        for process in raw {
            let deltaNs: UInt64
            let instantRatio: Double

            if let previous = process.prevCpuTimeNs {
                deltaNs = process.cpuTimeNs >= previous ? process.cpuTimeNs - previous : 0
                if let psInstant = process.instantCPUUsage, psInstant.isFinite {
                    instantRatio = min(max(psInstant, 0), 1)
                } else {
                    instantRatio = capacityNs > 0 ? min(max(Double(deltaNs) / capacityNs, 0), 1) : 0
                }
            } else if let psInstant = process.instantCPUUsage, psInstant.isFinite, psInstant > 0 {
                let clampedInstant = min(max(psInstant, 0), 1)
                instantRatio = clampedInstant
                let estimated = clampedInstant * capacityNs
                deltaNs = estimated.isFinite && estimated > 0
                    ? UInt64(min(estimated, Double(UInt64.max / 2)).rounded())
                    : 0
            } else {
                deltaNs = 0
                instantRatio = 0
            }

            guard deltaNs > 0 || instantRatio > 0 else { continue }

            let identity = AppAttributionResolver.resolve(
                executablePath: process.executablePath,
                processName: process.name,
                ownerUID: process.actionIdentity?.ownerUID,
                bundleMetadataProvider: bundleMetadataProvider
            )
            let (nextTotal, overflow) = totalTrackedNs.addingReportingOverflow(deltaNs)
            totalTrackedNs = overflow ? .max : nextTotal

            if var existing = byApp[identity.key] {
                let (sum, addOverflow) = existing.cpuTimeNs.addingReportingOverflow(deltaNs)
                existing.cpuTimeNs = addOverflow ? .max : sum
                existing.instantRatioSum = min(1.0, existing.instantRatioSum + instantRatio)
                existing.pids.insert(process.pid)
                if existing.bundlePath == nil, let path = identity.bundlePath {
                    existing.bundlePath = path
                }
                byApp[identity.key] = existing
            } else {
                byApp[identity.key] = AppAccumulator(
                    key: identity.key,
                    displayName: identity.displayName,
                    bundlePath: identity.bundlePath,
                    cpuTimeNs: deltaNs,
                    instantRatioSum: min(1.0, instantRatio),
                    pids: [process.pid]
                )
            }
        }

        let contributions = byApp.values
            .map { item in
                AppCPUDeltaContribution(
                    key: item.key,
                    displayName: item.displayName,
                    bundlePath: item.bundlePath,
                    cpuTimeNs: item.cpuTimeNs,
                    instantRatio: item.instantRatioSum,
                    processCount: item.pids.count
                )
            }
            .sorted { lhs, rhs in
                if lhs.cpuTimeNs != rhs.cpuTimeNs { return lhs.cpuTimeNs > rhs.cpuTimeNs }
                return lhs.key.rawKey < rhs.key.rawKey
            }

        return CPUAttributionDelta(
            start: start,
            end: end,
            logicalCores: cores,
            contributions: contributions,
            totalTrackedCPUTimeNs: totalTrackedNs
        )
    }

    /// 从单帧原始进程快照提取命令行工具的工作目录与 CPU 时间增量观测值（纯函数，支持离线单测）。
    ///
    /// 与 `buildAttributionDelta` 采用完全一致的 `deltaNs` 口径，且仅对拥有精确 `ProcessIdentity`、
    /// `deltaNs > 0` 且归因类别为 `.commandLine` 的进程查询 `workingDirectoryResolver`，避免对空闲进程或 GUI 应用产生额外开销。
    static func buildCommandLineDirectoryObservations(
        from raw: [RawProcess],
        start: Date,
        end: Date,
        cores: Int,
        workingDirectoryResolver: (ProcessIdentity) -> String?,
        bundleMetadataProvider: (String) -> AppBundleMetadata = {
            AppBundleMetadataCache.shared.metadata(forBundlePath: $0)
        }
    ) -> [CommandLineDirectoryLedger.SampleObservation] {
        let elapsed = end.timeIntervalSince(start)
        guard elapsed.isFinite, elapsed > 0, cores > 0, !raw.isEmpty else { return [] }

        let capacityNs = elapsed * 1_000_000_000.0 * Double(cores)
        var observations: [CommandLineDirectoryLedger.SampleObservation] = []

        for process in raw {
            guard let procIdentity = process.identity else { continue }

            let deltaNs: UInt64
            if let previous = process.prevCpuTimeNs {
                deltaNs = process.cpuTimeNs >= previous ? process.cpuTimeNs - previous : 0
            } else if let psInstant = process.instantCPUUsage, psInstant.isFinite, psInstant > 0 {
                let clampedInstant = min(max(psInstant, 0), 1)
                let estimated = clampedInstant * capacityNs
                deltaNs = estimated.isFinite && estimated > 0
                    ? UInt64(min(estimated, Double(UInt64.max / 2)).rounded())
                    : 0
            } else {
                deltaNs = 0
            }
            guard deltaNs > 0 else { continue }

            let attribution = AppAttributionResolver.resolve(
                executablePath: process.executablePath,
                processName: process.name,
                ownerUID: process.actionIdentity?.ownerUID,
                bundleMetadataProvider: bundleMetadataProvider
            )
            guard attribution.key.kind == .commandLine,
                  let cwd = workingDirectoryResolver(procIdentity),
                  !cwd.isEmpty else {
                continue
            }

            observations.append(
                CommandLineDirectoryLedger.SampleObservation(
                    key: attribution.key,
                    workingDirectory: cwd,
                    cpuTimeNs: deltaNs,
                    pid: process.pid
                )
            )
        }

        return observations
    }

    /// 枚举全部进程，返回原始数据及最新 `libproc` CPU 时间表（供降级路径差值）。
    ///
    /// 优先通过 `setuid root` 的 `/bin/ps` 获取所有用户与短生命周期进程的即时 `%CPU` 与 RSS，
    /// 并与 `libproc` 精确身份/内存融合；若 `/bin/ps` 失败或超时，自动无缝降级回纯 `libproc` 采样。
    static func sample(
        previous: [ProcessIdentity: UInt64],
        cores: Int = ProcessProvider.logicalCores
    ) -> (raw: [RawProcess], cpuTimes: [ProcessIdentity: UInt64]) {
        let libprocSample = sampleLibproc(previous: previous)
        guard let psRows = readPSSnapshot(timeout: psCommandTimeout) else {
            return libprocSample
        }
        return merge(psRows: psRows, libprocSample: libprocSample, cores: cores)
    }

    /// 纯 `libproc` 采样实现：作为 `/bin/ps` 不可用时的降级数据源，并为混合模式提供当前用户的精确身份与内存。
    static func sampleLibproc(
        previous: [ProcessIdentity: UInt64]
    ) -> (raw: [RawProcess], cpuTimes: [ProcessIdentity: UInt64]) {
        let pidCount = proc_listallpids(nil, 0)
        let capacity = pidBufferCapacity(estimatedCount: pidCount)
        guard capacity > 0 else { return ([], [:]) }

        var pids = [Int32](repeating: 0, count: capacity)
        let bufferByteSize = pidBufferByteSize(slotCount: pids.count)
        let written = proc_listallpids(&pids, bufferByteSize)
        let count = boundedPIDCount(written: written, capacity: pids.count)
        guard count > 0 else { return ([], [:]) }

        var raw: [RawProcess] = []
        raw.reserveCapacity(count)
        var cpuTimes: [ProcessIdentity: UInt64] = [:]
        cpuTimes.reserveCapacity(count)

        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
        let timebase = Self.machTimebase

        for index in 0..<count {
            let pid = pids[index]
            guard pid > 0 else { continue }

            var bsdInfo = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize else { continue }
            // start time 读不到（内核字段本身就是 0）时只能跳过这个进程本次采样，
            // 不能退化成仅用 pid 当身份 —— 那等于放弃了 PID 复用防护，
            // 见 design.md 风险矩阵「PID 重用」条目的剩余风险描述。
            guard bsdInfo.pbi_start_tvsec > 0 else { continue }

            var taskInfo = proc_taskinfo()
            guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, taskSize) > 0 else { continue }

            let identity = ProcessIdentity(pid: pid, startTime: bsdInfo.pbi_start_tvsec)

            let name = withUnsafePointer(to: &bsdInfo.pbi_name) { namePtr -> String in
                namePtr.withMemoryRebound(to: CChar.self, capacity: 33) {
                    String(cString: $0)
                }
            }
            let rawTicks = UInt64(taskInfo.pti_total_user &+ taskInfo.pti_total_system)
            let cpuTime = machTicksToNanoseconds(
                rawTicks,
                numer: timebase.numer,
                denom: timebase.denom
            )
            let memoryBytes = UInt64(taskInfo.pti_resident_size)
            let previousTime = previous[identity]
            let executablePath = cachedExecutablePath(for: identity)

            raw.append(RawProcess(
                identity: identity,
                name: name.isEmpty ? "pid \(pid)" : name,
                cpuTimeNs: cpuTime,
                prevCpuTimeNs: previousTime,
                memoryBytes: memoryBytes,
                actionIdentity: kernelIdentity(pid: pid, bsdInfo: &bsdInfo, name: name),
                executablePath: executablePath
            ))
            cpuTimes[identity] = cpuTime
        }
        let liveIdentities = Set(cpuTimes.keys)
        retainExecutablePathCache(liveIdentities: liveIdentities)
        ProcessExecutionContextInspector.retainWorkingDirectoryCache(liveIdentities: liveIdentities)
        return (raw, cpuTimes)
    }

    /// 按 `(pid, startTime)` 读取并缓存当前用户进程的可执行文件路径（`proc_pidpath`）。
    private static func cachedExecutablePath(for identity: ProcessIdentity) -> String? {
        if let cached = executablePathCache.withLock({ $0[identity] }) {
            return cached.isEmpty ? nil : cached
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(identity.pid, &buffer, UInt32(buffer.count))
        let resolved: String
        if length > 0 {
            let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
            resolved = String(decoding: bytes, as: UTF8.self)
        } else {
            resolved = ""
        }
        executablePathCache.withLock { cache in
            if cache.count >= executablePathCacheCapacity {
                cache.removeAll()
            }
            cache[identity] = resolved
        }
        return resolved.isEmpty ? nil : resolved
    }

    /// 驱逐已退出进程的可执行路径缓存，保持常驻内存有界。
    private static func retainExecutablePathCache(liveIdentities: Set<ProcessIdentity>) {
        executablePathCache.withLock { cache in
            cache = cache.filter { liveIdentities.contains($0.key) }
        }
    }

    /// 调用系统 `/bin/ps` 采集全用户进程快照；带超时看门狗与 `LC_ALL=C`，失败返回 `nil` 供上层降级。
    private static func readPSSnapshot(timeout: TimeInterval) -> [PSSnapshotRow]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-Axo", "pid=,pcpu=,rss=,comm="]
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment

        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            Log.sampling.warning(
                "Failed to launch /bin/ps, falling back to libproc: \(error.localizedDescription, privacy: .private)"
            )
            return nil
        }

        let childPID = process.processIdentifier
        let guardState = OSAllocatedUnfairLock(initialState: (finished: false, timedOut: false))
        let timeoutWorkItem = DispatchWorkItem {
            guardState.withLock { state in
                guard !state.finished else { return }
                state.timedOut = true
                if childPID > 0 {
                    _ = Darwin.kill(childPID, SIGTERM)
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + max(0.1, timeout),
            execute: timeoutWorkItem
        )

        // 先持续排空 stdout，再标记结束并等待退出，避免输出超过管道缓冲导致互等。
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let didTimeOut = guardState.withLock { state -> Bool in
            state.finished = true
            return state.timedOut
        }
        timeoutWorkItem.cancel()
        process.waitUntilExit()

        guard !didTimeOut,
              process.terminationReason == .exit,
              process.terminationStatus == 0 else {
            Log.sampling.warning(
                "/bin/ps snapshot unavailable (timedOut=\(didTimeOut, privacy: .public), status=\(process.terminationStatus, privacy: .public)); falling back to libproc"
            )
            return nil
        }

        // 使用容错 UTF-8 解码，避免单个进程名含非法字节导致整份快照被丢弃。
        let text = String(decoding: data, as: UTF8.self)
        let rows = parsePSOutput(text)
        guard !rows.isEmpty else {
            Log.sampling.warning("/bin/ps returned empty process list; falling back to libproc")
            return nil
        }
        return rows
    }

    /// 尝试通过 `PROC_PIDTBSDINFO` 补齐未进入 `libproc` task 采样的进程身份与动作边界元数据。
    private static func bsdMetadata(
        for pid: Int32
    ) -> (identity: ProcessIdentity, actionIdentity: ProcessKernelIdentity?)? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_start_tvsec > 0 else {
            return nil
        }
        let name = withUnsafePointer(to: &info.pbi_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 33) { String(cString: $0) }
        }
        let identity = ProcessIdentity(pid: pid, startTime: info.pbi_start_tvsec)
        let actionIdentity = kernelIdentity(pid: pid, bsdInfo: &info, name: name)
        return (identity, actionIdentity)
    }

    /// 判断字符是否为 ASCII 空白符（空格或制表符），用于拆分 `/bin/ps` 前三列数值字段。
    private static func isASCIIWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    /// 从子串头部提取下一个非空白 token 及剩余子串。
    private static func nextToken(in input: Substring) -> (token: Substring, remainder: Substring)? {
        let trimmed = input.drop(while: isASCIIWhitespace)
        guard !trimmed.isEmpty else { return nil }
        let token = trimmed.prefix { !isASCIIWhitespace($0) }
        let remainder = trimmed[token.endIndex...]
        return (token, remainder)
    }

    /// 只读动作边界：必须拿到完整 BSD 结构，缺失/权限失败返回 nil。
    static func identity(for pid: Int32) -> ProcessKernelIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let name = withUnsafePointer(to: &info.pbi_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 33) { String(cString: $0) }
        }
        return kernelIdentity(pid: pid, bsdInfo: &info, name: name)
    }

    /// 按需单次读取指定 PID 的可执行文件绝对路径（`proc_pidpath`），供网络进程详情等单点检查复用，不触发后台轮询。
    static func executablePath(for pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        let resolved = String(decoding: bytes, as: UTF8.self)
        return resolved.isEmpty ? nil : resolved
    }

    /// 按需单次读取指定 PID 的当前常驻物理内存字节数（`PROC_PIDTASKINFO`），不可读或已退出时返回 `nil`，绝不伪造为 0。
    static func residentMemoryBytes(for pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        var taskInfo = proc_taskinfo()
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, taskSize) > 0 else {
            return nil
        }
        return UInt64(taskInfo.pti_resident_size)
    }

    private static func kernelIdentity(pid: Int32, bsdInfo: inout proc_bsdinfo, name: String) -> ProcessKernelIdentity? {
        guard bsdInfo.pbi_start_tvsec > 0, bsdInfo.pbi_start_tvusec < 1_000_000 else { return nil }
        return ProcessKernelIdentity(pid: pid,
            startTime: ProcessStartTime(seconds: bsdInfo.pbi_start_tvsec, microseconds: bsdInfo.pbi_start_tvusec),
            ownerUID: bsdInfo.pbi_uid, parentPID: Int32(bsdInfo.pbi_ppid), name: name)
    }

}
