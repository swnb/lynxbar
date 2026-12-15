import Foundation
import os

/// 进程实体归因分类，用于区分用户 GUI 应用、命令行工具与系统守护进程。
enum AppAttributionKind: String, Codable, Sendable, Equatable {
    case application
    case commandLine
    case systemDaemon
}

/// 三级回退的稳定应用归因主键，避免各处使用裸字符串拼装导致键冲突或口径漂移。
struct AppAttributionKey: Hashable, Codable, Sendable {
    /// 规范化稳定键，例如 `bundle:com.google.chrome`、`exec:/usr/bin/clang`、`proc:windowserver`。
    let rawKey: String
    /// 实体类别，用于展示徽标及区分系统进程与用户进程。
    let kind: AppAttributionKind

    /// 当归因主键对应本地命令行可执行文件（`exec:/...`）时，提取并返回其绝对路径。
    var fileSystemPath: String? {
        guard rawKey.hasPrefix("exec:") else { return nil }
        let candidate = String(rawKey.dropFirst(5))
        return candidate.hasPrefix("/") ? candidate : nil
    }

    /// 返回面向详情页展示、复制与访达定位的标识文本：优先取 `.app` 包路径，其次取 `exec:` 真实路径，最后回退 `rawKey`。
    func displayIdentifier(bundlePath: String?) -> String {
        if let bundlePath, !bundlePath.isEmpty {
            return bundlePath
        }
        return fileSystemPath ?? rawKey
    }
}

/// 单个进程解析出的应用级归因身份元数据。
struct AppAttributionIdentity: Sendable, Equatable {
    let key: AppAttributionKey
    let displayName: String
    /// 若归属于 `.app` 包则记录外层 `.app` 绝对路径，便于为已退出应用解析真实图标。
    let bundlePath: String?
}

/// 单次采样周期中某个应用实体对 CPU 时间的增量贡献。
struct AppCPUDeltaContribution: Sendable, Equatable {
    let key: AppAttributionKey
    let displayName: String
    let bundlePath: String?
    /// 本次增量内该应用全部子进程累计消耗的 CPU 纳秒数。
    let cpuTimeNs: UInt64
    /// 本次增量内该应用瞬时整机 CPU 占比（`0...1`），用于追踪窗口峰值。
    let instantRatio: Double
    /// 参与本次增量的不同 PID 数量。
    let processCount: Int
}

/// 一次采样周期产出的全机应用级 CPU 归因增量。
struct CPUAttributionDelta: Sendable, Equatable {
    let start: Date
    let end: Date
    /// 采样时的逻辑 CPU 核心数，作为窗口平均整机占比的计算分母。
    let logicalCores: Int
    let contributions: [AppCPUDeltaContribution]
    /// 全部参与统计进程（含尾部合并项）的 CPU 纳秒总量。
    let totalTrackedCPUTimeNs: UInt64

    /// 本次采样增量的有效持续时长（秒）。
    var duration: TimeInterval {
        end.timeIntervalSince(start)
    }
}

/// 近期大头应用统计的观测覆盖状态。
enum CPUAttributionCoverageStatus: Sendable, Equatable {
    case collecting
    case partial
    case complete
}

/// 持久化时间桶内的单个应用汇总记录。
struct CPUAttributionBucketEntry: Codable, Sendable, Equatable {
    let key: AppAttributionKey
    var displayName: String
    var bundlePath: String?
    var cpuTimeNs: UInt64
    var peakRatio: Double
    var maxProcessCount: Int
}

/// 有界持久化时间桶：记录一个固定时间槽内的有效覆盖时长、Top-K 应用消耗与长尾汇总。
struct CPUAttributionBucket: Codable, Sendable, Equatable {
    let timestamp: Date
    var observedDuration: TimeInterval
    var logicalCores: Int
    var entries: [CPUAttributionBucketEntry]
    var otherCPUTimeNs: UInt64
}

/// 单个应用在选定时间窗口内的聚合 CPU 消耗视图模型数据。
struct RecentAppCPUEntry: Identifiable, Sendable, Equatable {
    let key: AppAttributionKey
    let displayName: String
    let bundlePath: String?
    /// 窗口内累计 CPU 时间（秒，多核可累加，例如 4 核满载 1 分钟 = 240s）。
    let cpuSeconds: TimeInterval
    /// 窗口平均整机 CPU 占比（`0...1`），分母严格使用实际有效观测时长。
    let windowAverageRatio: Double
    /// 占窗口内所有已记录进程总 CPU 消耗的比例（`0...1`）。
    let shareOfTotalCPU: Double
    /// 窗口内观测到的最高单帧整机占比（`0...1`）。
    let peakRatio: Double
    /// 窗口内同时观测到的最大并发进程数。
    let maxProcessCount: Int
    /// 与最新实时快照交叉匹配后的当前运行状态。
    let isRunningNow: Bool
    /// 当前存活且归属该应用的实时进程列表（按 CPU 降序）。
    let activeProcesses: [DisplayProcess]
    /// 若存在满足安全动作边界的主 GUI 进程实例，用于直达 `ProcessRemediationSheet`。
    let primaryActionProcess: DisplayProcess?
    /// 本次运行会话内观测到的命令行工具近期活跃工作目录列表（纯内存附加，不持久化）。
    let recentWorkingDirectories: [RecentWorkingDirectoryActivity]

    var id: String { key.rawKey }

    /// 构造近期大头应用 CPU 消耗视图条目；`recentWorkingDirectories` 默认为空数组以兼容全部既有归档与测试调用。
    init(
        key: AppAttributionKey,
        displayName: String,
        bundlePath: String?,
        cpuSeconds: TimeInterval,
        windowAverageRatio: Double,
        shareOfTotalCPU: Double,
        peakRatio: Double,
        maxProcessCount: Int,
        isRunningNow: Bool,
        activeProcesses: [DisplayProcess],
        primaryActionProcess: DisplayProcess?,
        recentWorkingDirectories: [RecentWorkingDirectoryActivity] = []
    ) {
        self.key = key
        self.displayName = displayName
        self.bundlePath = bundlePath
        self.cpuSeconds = cpuSeconds
        self.windowAverageRatio = windowAverageRatio
        self.shareOfTotalCPU = shareOfTotalCPU
        self.peakRatio = peakRatio
        self.maxProcessCount = maxProcessCount
        self.isRunningNow = isRunningNow
        self.activeProcesses = activeProcesses
        self.primaryActionProcess = primaryActionProcess
        self.recentWorkingDirectories = recentWorkingDirectories
    }

    /// 使用实时存活进程集合与会话内近期工作目录记录丰富条目的在线状态与可处置实例。
    func enriching(
        isRunningNow: Bool,
        activeProcesses: [DisplayProcess],
        primaryActionProcess: DisplayProcess?,
        recentWorkingDirectories: [RecentWorkingDirectoryActivity]? = nil
    ) -> Self {
        Self(
            key: key,
            displayName: displayName,
            bundlePath: bundlePath,
            cpuSeconds: cpuSeconds,
            windowAverageRatio: windowAverageRatio,
            shareOfTotalCPU: shareOfTotalCPU,
            peakRatio: peakRatio,
            maxProcessCount: maxProcessCount,
            isRunningNow: isRunningNow,
            activeProcesses: activeProcesses,
            primaryActionProcess: primaryActionProcess,
            recentWorkingDirectories: recentWorkingDirectories ?? self.recentWorkingDirectories
        )
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
            && lhs.displayName == rhs.displayName
            && lhs.bundlePath == rhs.bundlePath
            && lhs.cpuSeconds == rhs.cpuSeconds
            && lhs.windowAverageRatio == rhs.windowAverageRatio
            && lhs.shareOfTotalCPU == rhs.shareOfTotalCPU
            && lhs.peakRatio == rhs.peakRatio
            && lhs.maxProcessCount == rhs.maxProcessCount
            && lhs.isRunningNow == rhs.isRunningNow
            && lhs.activeProcesses.map(\.pid) == rhs.activeProcesses.map(\.pid)
            && lhs.primaryActionProcess?.pid == rhs.primaryActionProcess?.pid
            && lhs.recentWorkingDirectories == rhs.recentWorkingDirectories
    }
}

/// 选定时间窗口内的近期大头应用排行榜与观测覆盖摘要。
struct RecentAppCPURanking: Sendable, Equatable {
    let range: HistoryRange
    let entries: [RecentAppCPUEntry]
    /// 窗口内实际有效采样覆盖时长（秒），绝不计入未运行或休眠空白期。
    let observedDuration: TimeInterval
    /// 归并至 "Other" 的长尾进程累计 CPU 秒数。
    let otherCPUSeconds: TimeInterval
    let status: CPUAttributionCoverageStatus

    /// 返回尚无有效观测数据的空排行结果。
    static func empty(_ range: HistoryRange) -> Self {
        Self(
            range: range,
            entries: [],
            observedDuration: 0,
            otherCPUSeconds: 0,
            status: .collecting
        )
    }
}

/// 此刻瞬时分布下的应用级聚合条目，用于“此刻瞬时”视图按应用归并多进程开销。
struct LiveAppCPUEntry: Identifiable, Sendable, Equatable {
    let key: AppAttributionKey
    let displayName: String
    let bundlePath: String?
    /// 当前帧归属该应用的全部存活进程瞬时 CPU 之和（整机 `0...1` 口径）；全未知时为 `nil`。
    let cpuUsage: Double?
    /// 当前帧归属该应用的全部存活进程常驻内存之和（字节）。
    let memoryBytes: UInt64
    /// 当前活跃归属该应用的进程数量。
    let processCount: Int
    /// 按 CPU 降序排列的活跃子进程列表。
    let processes: [DisplayProcess]
    /// 若存在可安全处置的主 GUI 进程实例，用于直达 `ProcessRemediationSheet`。
    let primaryActionProcess: DisplayProcess?

    var id: String { key.rawKey }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
            && lhs.displayName == rhs.displayName
            && lhs.bundlePath == rhs.bundlePath
            && lhs.cpuUsage == rhs.cpuUsage
            && lhs.memoryBytes == rhs.memoryBytes
            && lhs.processCount == rhs.processCount
            && lhs.processes.map(\.pid) == rhs.processes.map(\.pid)
            && lhs.primaryActionProcess?.pid == rhs.primaryActionProcess?.pid
    }
}

/// 内存页按应用聚合的实时占用条目，合并多进程应用（如浏览器/IDE 及其 Helper）的全部常驻物理内存。
struct LiveAppMemoryEntry: Identifiable, Sendable, Equatable {
    let key: AppAttributionKey
    let displayName: String
    let bundlePath: String?
    /// 当前帧归属该应用的全部存活进程常驻内存之和（字节，溢出饱和）。
    let memoryBytes: UInt64
    /// 辅助展示的瞬时 CPU 占比（整机 `0...1` 口径），不参与内存排行排序。
    let cpuUsage: Double?
    /// 当前活跃归属该应用的进程数量。
    let processCount: Int
    /// 按内存占用降序排列的活跃子进程列表。
    let processes: [DisplayProcess]
    /// 若存在可安全处置的主 GUI 进程实例，用于直达 `ProcessRemediationSheet`。
    let primaryActionProcess: DisplayProcess?

    var id: String { key.rawKey }

    /// 计算该应用内存占整机物理内存的比例（`0...1`）。
    func shareOfSystemMemory(totalSystemMemory: UInt64) -> Double {
        guard totalSystemMemory > 0 else { return 0 }
        return min(1.0, max(0.0, Double(memoryBytes) / Double(totalSystemMemory)))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
            && lhs.displayName == rhs.displayName
            && lhs.bundlePath == rhs.bundlePath
            && lhs.memoryBytes == rhs.memoryBytes
            && lhs.cpuUsage == rhs.cpuUsage
            && lhs.processCount == rhs.processCount
            && lhs.processes.map(\.pid) == rhs.processes.map(\.pid)
            && lhs.primaryActionProcess?.pid == rhs.primaryActionProcess?.pid
    }
}

/// 已解析的 `.app` 包元数据，缓存后避免高频重读磁盘 `Info.plist`。
struct AppBundleMetadata: Sendable, Equatable {
    let bundleIdentifier: String?
    let displayName: String?
}

/// 线程安全的 `.app` 包 `Info.plist` 元数据有界缓存。
final class AppBundleMetadataCache: Sendable {
    static let shared = AppBundleMetadataCache()

    private let capacity: Int
    private let storage = OSAllocatedUnfairLock(initialState: [String: AppBundleMetadata]())

    /// 创建指定容量的 `.app` 元数据缓存。
    init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    /// 读取并缓存位于 `bundlePath` 的 `.app` 包 `CFBundleIdentifier` 与显示名称。
    func metadata(forBundlePath bundlePath: String) -> AppBundleMetadata {
        let normalizedPath = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
        if let cached = storage.withLock({ $0[normalizedPath] }) {
            return cached
        }
        let parsed = Self.loadFromDisk(bundlePath: normalizedPath)
        storage.withLock { cache in
            if cache.count >= capacity {
                cache.removeAll()
            }
            cache[normalizedPath] = parsed
        }
        return parsed
    }

    /// 从磁盘读取 `Contents/Info.plist`，缺失或损坏时返回空字段而不抛出错误。
    private static func loadFromDisk(bundlePath: String) -> AppBundleMetadata {
        let plistURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
              ) as? [String: Any] else {
            return AppBundleMetadata(bundleIdentifier: nil, displayName: nil)
        }
        let bundleID = (plist["CFBundleIdentifier"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = [
            plist["CFBundleDisplayName"] as? String,
            plist["CFBundleName"] as? String,
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }

        return AppBundleMetadata(
            bundleIdentifier: bundleID?.isEmpty == false ? bundleID : nil,
            displayName: displayName
        )
    }
}

/// 三级回退的应用归因键解析器，全为纯函数以便离线单测。
enum AppAttributionResolver {
    /// 从可执行文件路径提取最外层 `.app` 包路径（要求后接 `Contents` 以排除普通 `.app` 目录）。
    ///
    /// Chrome、Electron、Xcode 等多进程应用的 Helper 通常位于
    /// `Foo.app/Contents/Frameworks/Foo Helper.app/Contents/MacOS/Foo Helper`，
    /// 取最外层 `.app` 可将主进程与全部 Helper 自动归并到同一个应用实体。
    static func outermostAppBundlePath(forExecutablePath path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL
        let components = standardized.pathComponents
        guard components.count >= 3 else { return nil }

        for index in 1..<(components.count - 1) {
            let component = components[index]
            if component.lowercased().hasSuffix(".app"),
               component.count > 4,
               components[index + 1] == "Contents" {
                let prefix = components[0...index]
                return NSString.path(withComponents: Array(prefix))
            }
        }
        return nil
    }

    /// 结合可执行路径、`.app` 元数据、运行中 GUI 应用信息与属主 UID 解析稳定的应用归因身份。
    static func resolve(
        executablePath: String?,
        processName: String,
        ownerUID: UInt32?,
        runningAppBundleID: String? = nil,
        runningAppName: String? = nil,
        runningAppBundlePath: String? = nil,
        bundleMetadataProvider: (String) -> AppBundleMetadata = {
            AppBundleMetadataCache.shared.metadata(forBundlePath: $0)
        }
    ) -> AppAttributionIdentity {
        let cleanedProcessName = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = cleanedProcessName.isEmpty ? "Unknown" : cleanedProcessName
        let isSystemOwner = ownerUID.map { $0 == 0 || $0 < 500 } ?? false

        // 1. 优先识别最外层 `.app` 包，将嵌套 Helper 归并至宿主应用。
        let outerBundlePath = executablePath.flatMap(outermostAppBundlePath(forExecutablePath:))
            ?? runningAppBundlePath.flatMap { normalizedBundlePath($0) }

        if let outerBundlePath {
            let metadata = bundleMetadataProvider(outerBundlePath)
            let resolvedBundleID = metadata.bundleIdentifier
                ?? normalizedNonEmpty(runningAppBundleID)
            let appNameFromBundle = URL(fileURLWithPath: outerBundlePath)
                .deletingPathExtension()
                .lastPathComponent
            let resolvedDisplayName = metadata.displayName
                ?? normalizedNonEmpty(runningAppName)
                ?? (appNameFromBundle.isEmpty ? fallbackName : appNameFromBundle)
            if let resolvedBundleID {
                return AppAttributionIdentity(
                    key: AppAttributionKey(
                        rawKey: "bundle:\(resolvedBundleID.lowercased())",
                        kind: .application
                    ),
                    displayName: resolvedDisplayName,
                    bundlePath: outerBundlePath
                )
            }
            return AppAttributionIdentity(
                key: AppAttributionKey(
                    rawKey: "app:\(outerBundlePath.lowercased())",
                    kind: .application
                ),
                displayName: resolvedDisplayName,
                bundlePath: outerBundlePath
            )
        }

        // 2. 无外层 `.app` 路径但有运行中 GUI 应用 Bundle ID。
        if let bundleID = normalizedNonEmpty(runningAppBundleID) {
            return AppAttributionIdentity(
                key: AppAttributionKey(
                    rawKey: "bundle:\(bundleID.lowercased())",
                    kind: .application
                ),
                displayName: normalizedNonEmpty(runningAppName) ?? fallbackName,
                bundlePath: runningAppBundlePath
            )
        }

        // 3. 当前用户命令行工具：按规范化可执行路径归因，保留工具粒度以便编译/脚本排障。
        // 系统内置路径（/System/、/sbin/、/usr/sbin/、/usr/libexec/）即便在进程刚退出导致 ownerUID 缺失时
        // 也应稳定归入 systemDaemon，避免同一守护进程在 `exec:` 与 `proc:` 两个主键间分裂。
        if !isSystemOwner,
           let rawExecPath = normalizedNonEmpty(executablePath),
           rawExecPath.hasPrefix("/") {
            let standardized = URL(fileURLWithPath: rawExecPath).standardizedFileURL.path
            if !isSystemExecutablePath(standardized) {
                let basename = URL(fileURLWithPath: standardized).lastPathComponent
                let displayName = cleanedProcessName.isEmpty
                    ? (basename.isEmpty ? fallbackName : basename)
                    : cleanedProcessName
                return AppAttributionIdentity(
                    key: AppAttributionKey(
                        rawKey: "exec:\(standardized)",
                        kind: .commandLine
                    ),
                    displayName: displayName,
                    bundlePath: nil
                )
            }
        }

        // 4. 跨用户系统守护进程或无路径元数据的进程。
        return AppAttributionIdentity(
            key: AppAttributionKey(
                rawKey: "proc:\(fallbackName.lowercased())",
                kind: .systemDaemon
            ),
            displayName: fallbackName,
            bundlePath: nil
        )
    }

    /// 判断标准化路径是否属于 macOS 系统守护进程目录前缀。
    private static func isSystemExecutablePath(_ standardizedPath: String) -> Bool {
        standardizedPath.hasPrefix("/System/")
            || standardizedPath.hasPrefix("/sbin/")
            || standardizedPath.hasPrefix("/usr/sbin/")
            || standardizedPath.hasPrefix("/usr/libexec/")
    }

    /// 规范化 `.app` 包路径；仅接受以 `.app` 结尾的绝对路径。
    private static func normalizedBundlePath(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        if let outer = outermostAppBundlePath(forExecutablePath: standardized) {
            return outer
        }
        guard standardized.lowercased().hasSuffix(".app") else { return nil }
        return standardized
    }

    /// 去除首尾空白并在为空时返回 `nil`。
    private static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// 累计 CPU 时间格式化扩展（例如 `"<1s"`、`"42s"`、`"14m 20s"`、`"2h 15m"`）。
extension Formatters {
    /// 将累计 CPU 秒数格式化为紧凑易读字符串，非有限值或负值返回 `"0s"`。
    static func cpuTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0s" }
        if seconds < 1 { return "<1s" }
        let clamped = min(seconds, maxDisplayDurationSeconds)
        let total = Int(clamped.rounded())
        if total < 60 { return "\(total)s" }
        if total < 3_600 {
            let minutes = total / 60
            let remSeconds = total % 60
            return remSeconds == 0 ? "\(minutes)m" : "\(minutes)m \(remSeconds)s"
        }
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
    }
}
