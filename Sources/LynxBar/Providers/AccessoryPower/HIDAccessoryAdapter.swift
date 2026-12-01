import Foundation
import IOKit
import os

/// 基于公开 IOKit 注册表 `AppleDeviceManagementHIDEventService` 的外设电量适配器。
///
/// 覆盖 Magic Trackpad、Magic Keyboard、Magic Mouse 及支持 HID 电量上报的无线/有线键鼠，
/// 读取 `BatteryPercent` 等公开属性，毫秒级响应且无需子进程或蓝牙授权弹窗。
@MainActor
final class HIDAccessoryAdapter: AccessoryPowerAdapter {
    let source: AccessoryPowerSource = .hid

    private let servicePropertiesProvider: @Sendable () -> [[String: Any]]
    private let now: @Sendable () -> Date
    private var receive: (@MainActor (AccessoryPowerSourceUpdate) -> Void)?
    private var isRunning = false
    private var generation: UInt64 = 0

    /// 创建 HID 外设适配器；支持注入注册表属性快照与时钟以便纯单元测试。
    init(
        servicePropertiesProvider: @escaping @Sendable () -> [[String: Any]] = HIDAccessoryAdapter.readHIDDeviceProperties,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.servicePropertiesProvider = servicePropertiesProvider
        self.now = now
    }

    /// 启动适配器并立即采样一次 IOKit HID 外设电量。
    func start(
        receive: @escaping @MainActor (AccessoryPowerSourceUpdate) -> Void
    ) {
        guard !isRunning else { return }
        isRunning = true
        generation &+= 1
        self.receive = receive
        refresh()
    }

    /// 执行一次 IOKit HID 外设电量采样并推送最新快照。
    func refresh() {
        guard isRunning, let receive else { return }
        let timestamp = now()
        let entries = servicePropertiesProvider()
        let records = Self.records(from: entries, now: timestamp)
        let availability: AccessoryPowerAvailability = records.contains {
            $0.availability == .available
        } ? .available : .batteryUnavailable
        receive(AccessoryPowerSourceUpdate(
            source: source,
            availability: availability,
            records: records,
            observedAt: timestamp
        ))
    }

    /// 停止采样并清理回调引用。
    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation &+= 1
        receive = nil
    }

    /// 遍历 IOKit `AppleDeviceManagementHIDEventService` 服务树并读取公开属性字典。
    nonisolated static func readHIDDeviceProperties() -> [[String: Any]] {
        guard let matching = IOServiceMatching("AppleDeviceManagementHIDEventService") else {
            return []
        }
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard status == KERN_SUCCESS else {
            Log.sampling.debug("AppleDeviceManagementHIDEventService lookup failed: \(status, privacy: .public)")
            return []
        }
        defer { IOObjectRelease(iterator) }

        var results: [[String: Any]] = []
        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            var unmanagedProperties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(
                service,
                &unmanagedProperties,
                kCFAllocatorDefault,
                0
            ) == KERN_SUCCESS,
               let properties = unmanagedProperties?.takeRetainedValue() as? [String: Any] {
                results.append(properties)
            }
        }
        return results
    }

    /// 纯映射入口：将 IOKit HID 服务属性列表转换为 `AccessoryPowerRecord`，过滤无电量或越界条目。
    nonisolated static func records(
        from entries: [[String: Any]],
        now: Date,
        staleAfter: TimeInterval = 15
    ) -> [AccessoryPowerRecord] {
        var byStableID: [String: AccessoryPowerRecord] = [:]

        for properties in entries {
            guard let percent = numericPercent(properties["BatteryPercent"]) else {
                continue
            }
            let product = (properties["Product"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (product?.isEmpty == false ? product : nil)
                ?? NSLocalizedString("HID Accessory", comment: "")
            let address = (properties["DeviceAddress"] as? String)
                .flatMap(AccessoryPowerRecord.normalizedHardwareIdentifier)
            let serial = (properties["SerialNumber"] as? String)
                .flatMap(AccessoryPowerRecord.normalizedHardwareIdentifier)
            let hardwareID = address ?? serial
            let stableID = hardwareID
                ?? (properties["LocationID"] as? NSNumber).map { "hid-loc-\($0.int64Value)" }
                ?? "hid-\(displayName)"

            let chargeState = parseChargeState(properties)
            let category = classifyCategory(displayName: displayName, properties: properties)

            let record = AccessoryPowerRecord(
                identity: AccessoryPowerIdentity(
                    source: .hid,
                    stableIdentifier: stableID
                ),
                displayName: displayName,
                availability: .available,
                parts: [
                    AccessoryBatteryPart(
                        kind: .main,
                        level: percent / 100.0,
                        chargeState: chargeState,
                        observedAt: now
                    ),
                ],
                observedAt: now,
                staleAfter: staleAfter,
                hardwareIdentifier: hardwareID,
                category: category
            )
            byStableID[stableID] = record
        }

        return Array(byStableID.values)
    }

    /// 提取 `0...100` 范围内的数值电量百分比，排除布尔值和非有限数。
    nonisolated private static func numericPercent(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, (0...100).contains(doubleValue) else {
            return nil
        }
        return doubleValue
    }

    /// 映射 HID `BatteryStatusFlags`（当存在时）；未提供时保持 `.unknown` 以免臆测充电状态。
    nonisolated private static func parseChargeState(_ properties: [String: Any]) -> AccessoryChargeState {
        if let flags = properties["BatteryStatusFlags"] as? NSNumber,
           CFGetTypeID(flags) != CFBooleanGetTypeID() {
            let value = flags.intValue
            // Apple HID 设备中 bit 0 通常表示正在充电（0x01）。
            if (value & 0x01) != 0 {
                return .charging
            }
        }
        return .unknown
    }

    /// 根据产品名称与 HID PrimaryUsage 推断键盘、鼠标、触控板或手柄形态分类。
    nonisolated private static func classifyCategory(
        displayName: String,
        properties: [String: Any]
    ) -> AccessoryDeviceCategory {
        let lowerName = displayName.lowercased()
        if lowerName.contains("trackpad") || lowerName.contains("触控板") {
            return .trackpad
        }
        if lowerName.contains("keyboard") || lowerName.contains("键盘") {
            return .keyboard
        }
        if lowerName.contains("mouse") || lowerName.contains("鼠标") {
            return .mouse
        }
        if let usage = (properties["PrimaryUsage"] as? NSNumber)?.intValue {
            switch usage {
            case 2: return .mouse
            case 5: return .gameController
            case 6: return .keyboard
            default: break
            }
        }
        return .generic
    }
}
