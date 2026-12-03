import Foundation
import IOKit
import Metal

struct GPUDeviceSnapshot: Identifiable, Sendable, Equatable {
    let id: UInt64
    let name: String
    let hasUnifiedMemory: Bool
    let recommendedMaxWorkingSetBytes: UInt64
}

struct GPUPerformanceSample: Sendable, Equatable {
    let usage: Double?
    let rendererUsage: Double?
    let tilerUsage: Double?
    /// 当前 GPU 实际在用系统/驱动内存字节数（Apple Silicon 优先取 `"In use system memory"`，回退 `"In use system memory (driver)"`）。
    let driverMemoryBytes: UInt64?
    /// 当前 GPU 已分配的系统内存字节数（`"Alloc system memory"`）。
    let allocatedMemoryBytes: UInt64?
    /// `IOAccelerator` 节点报告的 GPU 核心数（`"gpu-core-count"`），不可用时为 `nil`。
    let gpuCoreCount: Int?

    /// 构造 GPU 性能采样记录；新增字段保留默认 `nil` 以兼容存量调用与单测。
    init(
        usage: Double?,
        rendererUsage: Double?,
        tilerUsage: Double?,
        driverMemoryBytes: UInt64?,
        allocatedMemoryBytes: UInt64? = nil,
        gpuCoreCount: Int? = nil
    ) {
        self.usage = usage
        self.rendererUsage = rendererUsage
        self.tilerUsage = tilerUsage
        self.driverMemoryBytes = driverMemoryBytes
        self.allocatedMemoryBytes = allocatedMemoryBytes
        self.gpuCoreCount = gpuCoreCount
    }
}

enum GPUAvailability: Sendable, Equatable {
    case available
    case noDevice
}

struct GPUSnapshot: Sendable, Equatable {
    var availability: GPUAvailability = .noDevice
    var devices: [GPUDeviceSnapshot] = []
    var usage: Double?
    var rendererUsage: Double?
    var tilerUsage: Double?
    var driverMemoryBytes: UInt64?
    var allocatedMemoryBytes: UInt64?
    var gpuCoreCount: Int?
}

/// GPU 设备信息来自公开 Metal API；系统级利用率来自 IOAccelerator 的兼容性字段。
///
/// `PerformanceStatistics` 并非 Apple 承诺跨版本稳定的公开监控接口，因此任何
/// 缺失、类型变化或越界值都必须降级为 `nil`，不能把“不知道”显示成 0%。
enum GPUProvider {
    private static let utilizationKeys = [
        "Device Utilization %",
        "GPU Activity(%)",
        "GPU Core Utilization",
    ]

    static func sample() -> GPUSnapshot {
        let devices = MTLCopyAllDevices().map { device in
            GPUDeviceSnapshot(
                id: device.registryID,
                name: device.name,
                hasUnifiedMemory: device.hasUnifiedMemory,
                recommendedMaxWorkingSetBytes: device.recommendedMaxWorkingSetSize
            )
        }
        guard !devices.isEmpty else { return GPUSnapshot() }

        let propertiesList = acceleratorProperties()
        let samples = propertiesList.compactMap(performanceSample(from:))
        let activeSample = samples
            .filter { $0.usage != nil }
            .max { ($0.usage ?? 0) < ($1.usage ?? 0) }
            ?? samples.first
        let coreCount = activeSample?.gpuCoreCount
            ?? samples.compactMap(\.gpuCoreCount).first
            ?? propertiesList.lazy.compactMap { positiveCoreCount($0["gpu-core-count"]) }.first

        return GPUSnapshot(
            availability: .available,
            devices: devices,
            usage: activeSample?.usage,
            rendererUsage: activeSample?.rendererUsage,
            tilerUsage: activeSample?.tilerUsage,
            driverMemoryBytes: activeSample?.driverMemoryBytes,
            allocatedMemoryBytes: activeSample?.allocatedMemoryBytes,
            gpuCoreCount: coreCount
        )
    }

    /// 单独保留纯映射入口，便于用不同机型的注册表 fixture 锁定兼容边界。
    ///
    /// Apple Silicon 上 `"In use system memory (driver)"` 仅计驱动开销（常为 0），真实显存占用位于
    /// `"In use system memory"`；此处优先读取前者并在缺失时回退至 driver 键以兼容旧架构与既有测试。
    static func performanceSample(from properties: [String: Any]) -> GPUPerformanceSample? {
        guard let statistics = properties["PerformanceStatistics"] as? [String: Any] else {
            return nil
        }

        let usage = utilizationKeys.lazy
            .compactMap { normalizedPercent(statistics[$0]) }
            .first
        let renderer = normalizedPercent(statistics["Renderer Utilization %"])
        let tiler = normalizedPercent(statistics["Tiler Utilization %"])
        let inUseMemory = unsignedInteger(statistics["In use system memory"])
            ?? unsignedInteger(statistics["In use system memory (driver)"])
        let allocatedMemory = unsignedInteger(statistics["Alloc system memory"])
        let coreCount = positiveCoreCount(properties["gpu-core-count"])

        guard usage != nil
                || renderer != nil
                || tiler != nil
                || inUseMemory != nil
                || allocatedMemory != nil else {
            return nil
        }
        return GPUPerformanceSample(
            usage: usage,
            rendererUsage: renderer,
            tilerUsage: tiler,
            driverMemoryBytes: inUseMemory,
            allocatedMemoryBytes: allocatedMemory,
            gpuCoreCount: coreCount
        )
    }

    private static func acceleratorProperties() -> [[String: Any]] {
        guard let matching = IOServiceMatching("IOAccelerator") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            matching,
            &iterator
        ) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var result: [[String: Any]] = []
        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            var unmanagedProperties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(
                service,
                &unmanagedProperties,
                kCFAllocatorDefault,
                0
            ) == KERN_SUCCESS,
               let properties = unmanagedProperties?.takeRetainedValue()
                    as? [String: Any] {
                result.append(properties)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return result
    }

    private static func normalizedPercent(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let percent = number.doubleValue
        guard percent.isFinite, (0...100).contains(percent) else { return nil }
        return percent / 100
    }

    private static func unsignedInteger(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let rawValue = number.doubleValue
        guard rawValue.isFinite,
              rawValue >= 0,
              // Double(UInt64.max) 会舍入到 2^64；使用严格小于避免转换陷阱。
              rawValue < Double(UInt64.max) else {
            return nil
        }
        return UInt64(rawValue)
    }

    /// 校验并解析正整数 GPU 核心数（排除布尔值与越界值，合理区间 `1...1024`）。
    private static func positiveCoreCount(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let raw = number.doubleValue
        guard raw.isFinite, raw >= 1, raw <= 1_024, raw.rounded() == raw else {
            return nil
        }
        return Int(raw)
    }
}
