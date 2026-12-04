import Foundation
import IOKit

/// 单个逻辑 CPU 核心的集群类型。
enum CPUCoreKind: String, Sendable, Equatable {
    case performance
    case efficiency
    case unified
}

/// CPU 核心拓扑与 Apple Silicon P-Core / E-Core 映射信息。
struct CPUCoreTopology: Sendable, Equatable {
    /// 与 `host_processor_info` 返回顺序一一对应的每核类型；无法与系统核数交叉验证时为空数组（降级为统一核心矩阵）。
    let coreKindsByIndex: [CPUCoreKind]
    /// 通过 `sysctl hw.perflevel*` 读取的性能核（P-Core）数量。
    let performanceCoreCount: Int
    /// 通过 `sysctl hw.perflevel*` 读取的能效核（E-Core）数量。
    let efficiencyCoreCount: Int
    /// 逻辑核心总数。
    let totalLogicalCores: Int

    /// 未知或未探测拓扑的空占位值。
    static let empty = CPUCoreTopology(
        coreKindsByIndex: [],
        performanceCoreCount: 0,
        efficiencyCoreCount: 0,
        totalLogicalCores: 0
    )

    /// 指示是否已通过 `IODeviceTree` 与 `sysctl` 交叉验证建立了可靠的逐核 P/E 分组映射。
    var hasPerCoreClusterMapping: Bool {
        !coreKindsByIndex.isEmpty
            && coreKindsByIndex.contains(.performance)
            && coreKindsByIndex.contains(.efficiency)
    }

    /// 指示硬件是否具备可信且总和自洽的 P+E 异构核数摘要（即使逐核映射降级时仍可在标题展示 `6P + 6E`）。
    var hasHeterogeneousSummary: Bool {
        performanceCoreCount > 0
            && efficiencyCoreCount > 0
            && performanceCoreCount + efficiencyCoreCount == totalLogicalCores
    }
}

/// CPU 采样结果。`previous` 保存原始 tick 数据，用于下次计算使用率差值。
struct CPUSnapshot: Sendable {
    /// 总体 CPU 使用率（0.0 ... 1.0）。
    var usage: Double = 0
    /// 各逻辑核心使用率（0.0 ... 1.0）。
    var perCoreUsage: [Double] = []
    /// 核心拓扑与已验证的 P/E 核分组映射。
    var topology: CPUCoreTopology = .empty
    /// Load average（1 / 5 / 15 分钟）。
    var loadAverage: (one: Double, five: Double, fifteen: Double) = (0, 0, 0)
    /// 系统运行时间（秒）。
    var uptime: TimeInterval = 0
    /// 用于下次差值计算的原始 tick 快照。
    var previous: CPUProvider.Raw = .empty
}

/// CPU 使用率采集（Mach API）。无状态，所有方法线程安全。
enum CPUProvider {
    /// 每核心的原始 tick 计数（user / system / nice / idle）。
    struct Raw: Sendable, Equatable {
        var ticksPerCore: [[UInt64]]
        var timestamp: Date

        static let empty = Raw(ticksPerCore: [], timestamp: .distantPast)
    }

    /// 静态缓存本机 CPU 拓扑（核心拓扑在运行期间恒定，避免每 2 秒重复访问 sysctl 与 IOKit）。
    static let coreTopology: CPUCoreTopology = readCoreTopology()

    /// 采集一次 CPU 快照。传入上一次的 `Raw` 以计算使用率差值；
    /// 首次传入空快照时返回的使用率为 0。
    static func sample(previous: Raw) -> CPUSnapshot {
        var snapshot = CPUSnapshot()
        snapshot.previous = readPerCoreTicks()
        snapshot.topology = coreTopology
        snapshot.loadAverage = readLoadAverage()
        snapshot.uptime = readUptime()

        // 计算「上一次 -> 现在」的增量使用率。
        if previous != .empty {
            snapshot.perCoreUsage = perCoreUsage(previous: previous, current: snapshot.previous)
            snapshot.usage = averageUsage(previous: previous, current: snapshot.previous)
        }
        return snapshot
    }

    /// 解析单条 `IODeviceTree:/cpus/cpu*` 属性，提取逻辑核序号与 P/E 集群类型（纯函数，便于单测）。
    static func parseDeviceTreeCPUEntry(
        logicalCPUID: Any?,
        clusterType: Any?
    ) -> (index: Int, kind: CPUCoreKind)? {
        guard let index = parseLittleEndianInt(logicalCPUID), index >= 0 else {
            return nil
        }
        guard let clusterString = parseASCIIProperty(clusterType)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased() else {
            return nil
        }
        let kind: CPUCoreKind
        if clusterString.hasPrefix("P") {
            kind = .performance
        } else if clusterString.hasPrefix("E") {
            kind = .efficiency
        } else {
            return nil
        }
        return (index, kind)
    }

    /// 交叉校验 `sysctl hw.perflevel*` 核数与 `IODeviceTree` 逐核映射，校验通过才启用 P/E 分组，否则安全降级。
    static func resolveTopology(
        totalLogicalCores: Int,
        perfLevels: [(name: String, logicalCores: Int)],
        deviceTreeEntries: [(index: Int, kind: CPUCoreKind)]
    ) -> CPUCoreTopology {
        let safeTotal = max(0, totalLogicalCores)
        var performanceCount = 0
        var efficiencyCount = 0
        for level in perfLevels where level.logicalCores > 0 {
            let lower = level.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.contains("performance") {
                performanceCount += level.logicalCores
            } else if lower.contains("efficiency") {
                efficiencyCount += level.logicalCores
            }
        }

        guard safeTotal > 0,
              performanceCount > 0,
              efficiencyCount > 0,
              performanceCount + efficiencyCount == safeTotal else {
            return CPUCoreTopology(
                coreKindsByIndex: [],
                performanceCoreCount: performanceCount,
                efficiencyCoreCount: efficiencyCount,
                totalLogicalCores: safeTotal
            )
        }

        var kindsByIndex = [Int: CPUCoreKind]()
        for entry in deviceTreeEntries where (0..<safeTotal).contains(entry.index) {
            kindsByIndex[entry.index] = entry.kind
        }

        guard kindsByIndex.count == safeTotal else {
            return CPUCoreTopology(
                coreKindsByIndex: [],
                performanceCoreCount: performanceCount,
                efficiencyCoreCount: efficiencyCount,
                totalLogicalCores: safeTotal
            )
        }

        let ordered = (0..<safeTotal).compactMap { kindsByIndex[$0] }
        let dtPerfCount = ordered.filter { $0 == .performance }.count
        let dtEffCount = ordered.filter { $0 == .efficiency }.count
        guard ordered.count == safeTotal,
              dtPerfCount == performanceCount,
              dtEffCount == efficiencyCount else {
            return CPUCoreTopology(
                coreKindsByIndex: [],
                performanceCoreCount: performanceCount,
                efficiencyCoreCount: efficiencyCount,
                totalLogicalCores: safeTotal
            )
        }

        return CPUCoreTopology(
            coreKindsByIndex: ordered,
            performanceCoreCount: performanceCount,
            efficiencyCoreCount: efficiencyCount,
            totalLogicalCores: safeTotal
        )
    }

    private static func perCoreUsage(previous: Raw, current: Raw) -> [Double] {
        guard previous.ticksPerCore.count == current.ticksPerCore.count else {
            return Array(repeating: 0, count: current.ticksPerCore.count)
        }
        return zip(previous.ticksPerCore, current.ticksPerCore).map { oldTicks, newTicks in
            usageRatio(old: oldTicks, new: newTicks)
        }
    }

    private static func averageUsage(previous: Raw, current: Raw) -> Double {
        let cores = perCoreUsage(previous: previous, current: current)
        guard !cores.isEmpty else { return 0 }
        return cores.reduce(0, +) / Double(cores.count)
    }

    private static func usageRatio(old: [UInt64], new: [UInt64]) -> Double {
        guard old.count == new.count, old.count == 4 else { return 0 }
        let user = diff(old[0], new[0])
        let system = diff(old[1], new[1])
        let nice = diff(old[2], new[2])
        let idle = diff(old[3], new[3])
        let total = user + system + nice + idle
        guard total > 0 else { return 0 }
        return Double(total - idle) / Double(total)
    }

    private static func diff(_ a: UInt64, _ b: UInt64) -> UInt64 {
        b >= a ? b - a : 0
    }

    // MARK: - 底层读取

    private static func readPerCoreTicks() -> Raw {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t!
        var numCPUInfo: mach_msg_type_number_t = 0
        let hostPort = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, hostPort) }
        let result = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCPUInfo
        )
        guard result == KERN_SUCCESS, let info = cpuInfo else { return .empty }

        let stride = Int(CPU_STATE_MAX)
        var ticksPerCore: [[UInt64]] = []
        for index in 0..<Int(numCPUs) {
            let base = stride * index
            ticksPerCore.append([
                UInt64(info[base + Int(CPU_STATE_USER)]),
                UInt64(info[base + Int(CPU_STATE_SYSTEM)]),
                UInt64(info[base + Int(CPU_STATE_NICE)]),
                UInt64(info[base + Int(CPU_STATE_IDLE)]),
            ])
        }

        let size = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)

        return Raw(ticksPerCore: ticksPerCore, timestamp: Date())
    }

    private static func readLoadAverage() -> (Double, Double, Double) {
        var loads = [Double](repeating: 0, count: 3)
        let count = getloadavg(&loads, 3)
        guard count == 3 else { return (0, 0, 0) }
        return (loads[0], loads[1], loads[2])
    }

    private static func readUptime() -> TimeInterval {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        let result = sysctl(&mib, 2, &bootTime, &size, nil, 0)
        guard result == 0 else { return 0 }
        let bootDate = Date(timeIntervalSince1970: TimeInterval(bootTime.tv_sec))
        return max(0, Date().timeIntervalSince(bootDate))
    }

    /// 综合读取 `sysctl hw.perflevel*` 与 `IODeviceTree:/cpus` 构建本机核心拓扑。
    private static func readCoreTopology() -> CPUCoreTopology {
        let totalLogical = readSysctlInt("hw.logicalcpu") ?? 0
        let levelCount = readSysctlInt("hw.nperflevels") ?? 0
        var levels: [(name: String, logicalCores: Int)] = []
        if levelCount > 0 {
            for level in 0..<levelCount {
                let name = readSysctlString("hw.perflevel\(level).name") ?? ""
                let cores = readSysctlInt("hw.perflevel\(level).logicalcpu") ?? 0
                levels.append((name, cores))
            }
        }
        let deviceTreeEntries = readDeviceTreeCPUClusters()
        return resolveTopology(
            totalLogicalCores: totalLogical,
            perfLevels: levels,
            deviceTreeEntries: deviceTreeEntries
        )
    }

    /// 遍历 `IODeviceTree:/cpus` 子节点，提取各核心的 `logical-cpu-id` 与 `cluster-type`。
    private static func readDeviceTreeCPUClusters() -> [(index: Int, kind: CPUCoreKind)] {
        let cpusEntry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpusEntry != 0 else { return [] }
        defer { IOObjectRelease(cpusEntry) }

        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpusEntry, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var entries: [(index: Int, kind: CPUCoreKind)] = []
        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }
            let logicalID = IORegistryEntryCreateCFProperty(
                child,
                "logical-cpu-id" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue()
            let clusterType = IORegistryEntryCreateCFProperty(
                child,
                "cluster-type" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue()
            if let parsed = parseDeviceTreeCPUEntry(logicalCPUID: logicalID, clusterType: clusterType) {
                entries.append(parsed)
            }
        }
        return entries
    }

    /// 读取整型 `sysctlbyname` 键值。
    private static func readSysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    /// 读取字符串型 `sysctlbyname` 键值。
    private static func readSysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 将 IODeviceTree 中的小端字节 `Data` 或 `NSNumber` 解析为非负整数。
    private static func parseLittleEndianInt(_ property: Any?) -> Int? {
        if let number = property as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.intValue
        }
        guard let data = property as? Data else { return nil }
        if data.count == 4 {
            let value = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            return Int(UInt32(littleEndian: value))
        }
        if data.count == 8 {
            let value = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            return Int(clamping: UInt64(littleEndian: value))
        }
        return nil
    }

    /// 将 IODeviceTree 中的以 `\0` 结尾的 `Data` 或 `String` 解码为 ASCII 文本。
    private static func parseASCIIProperty(_ property: Any?) -> String? {
        if let text = property as? String {
            return text
        }
        guard let data = property as? Data else { return nil }
        let trimmed = data.prefix { $0 != 0 }
        guard !trimmed.isEmpty else { return nil }
        return String(decoding: trimmed, as: UTF8.self)
    }
}
