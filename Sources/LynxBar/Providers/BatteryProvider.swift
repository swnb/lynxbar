import Foundation
import IOKit
import IOKit.ps

enum BatteryChargeState: Sendable, Equatable {
    case charging
    case charged
    case discharging
    case notCharging
    case unknown
}

enum BatteryPowerSource: Sendable, Equatable {
    case ac
    case battery
    case unknown
}

enum BatteryAvailability: Sendable, Equatable {
    case available
    case noInternalBattery
}

enum BatteryHealthState: Sendable, Equatable {
    case good
    case fair
    case poor
    case unknown
}

/// 只读可降级的 `AppleSmartBattery` 硬件诊断快照；任一字段缺失或越界均为 `nil`，不影响公开电源状态主链路。
struct BatteryHardwareTelemetry: Sendable, Equatable {
    /// 电池充放电循环次数（`AppleSmartBattery.CycleCount`）。
    var cycleCount: Int?
    /// 设计循环寿命参考值（`DesignCycleCount9C`，常见为 1000）。
    var designCycleCount: Int?
    /// 最大容量占设计容量比例（优先 `NominalChargeCapacity / DesignCapacity`，回退 `AppleRawMaxCapacity / DesignCapacity`）。
    var maximumCapacityRatio: Double?
    /// 电池实时充放电功率（瓦）：正值表示充入电池，负值表示电池放电。
    var batteryPowerWatts: Double?
    /// Apple Silicon 整机实时功耗（瓦，`PowerTelemetryData.SystemLoad / 1000`）。
    var systemLoadWatts: Double?
    /// 当前接入电源适配器额定功率（瓦，`AdapterDetails.Watts`）。
    var adapterWatts: Int?
    /// 电池温度（摄氏度，仅在系统暴露合法 `Temperature` 且位于 `1...80°C` 物理区间时填充）。
    var temperatureCelsius: Double?
}

struct BatterySnapshot: Sendable, Equatable {
    var availability: BatteryAvailability = .noInternalBattery
    var name: String?
    var level: Double?
    var chargeState: BatteryChargeState = .unknown
    var powerSource: BatteryPowerSource = .unknown
    var timeRemaining: TimeInterval?
    var health: BatteryHealthState = .unknown
    var healthCondition: String?
    var isLowPowerModeEnabled = false
    /// 可选硬件诊断详情（功率、循环次数、最大容量比、适配器瓦数与温度）；硬件节点不可用时自动降级为 `nil`。
    var hardware: BatteryHardwareTelemetry? = nil
}

/// 使用公开 IOKit Power Sources 描述字典作为内置电池状态权威来源，并按需附加可降级的 `AppleSmartBattery` 硬件诊断。
enum BatteryProvider {
    /// 采样内置电池公开电源状态，并在检测到内置电池时附加只读 `AppleSmartBattery` 硬件遥测。
    static func sample() -> BatterySnapshot {
        let powerSourcesInfo = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(powerSourcesInfo)
            .takeRetainedValue() as NSArray
        let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(
                powerSourcesInfo,
                source as CFTypeRef
            )?.takeUnretainedValue() as? [String: Any],
                  var snapshot = snapshot(
                    from: description,
                    lowPowerModeEnabled: lowPowerMode
                  ) else {
                continue
            }
            snapshot.hardware = readSmartBatteryTelemetry()
            return snapshot
        }

        return BatterySnapshot(isLowPowerModeEnabled: lowPowerMode)
    }

    /// 纯函数解析 `AppleSmartBattery` 注册表字典为硬件诊断快照，兼容 Apple Silicon 嵌套字典与 Intel 顶层键，严格防越界与无符号补码溢出。
    static func hardwareTelemetry(from properties: [String: Any]) -> BatteryHardwareTelemetry? {
        let batteryData = properties["BatteryData"] as? [String: Any]
        let powerTelemetry = properties["PowerTelemetryData"] as? [String: Any]
        let adapterDetails = properties["AdapterDetails"] as? [String: Any]

        let cycleCount = signedInt64(properties["CycleCount"]).flatMap { value in
            (0...20_000).contains(value) ? Int(value) : nil
        }
        let designCycleCount = validDesignCycleCount(properties["DesignCycleCount9C"])
            ?? validDesignCycleCount(batteryData?["DesignCycleCount9C"])

        let designCapacity = positiveInt64(batteryData?["DesignCapacity"])
            ?? positiveInt64(properties["DesignCapacity"])
        let maxCapacity = positiveInt64(batteryData?["NominalChargeCapacity"])
            ?? positiveInt64(properties["NominalChargeCapacity"])
            ?? positiveInt64(batteryData?["AppleRawMaxCapacity"])
            ?? positiveInt64(properties["AppleRawMaxCapacity"])
        let maximumCapacityRatio: Double?
        if let designCapacity, let maxCapacity, designCapacity > 0 {
            let ratio = Double(maxCapacity) / Double(designCapacity)
            maximumCapacityRatio = ratio.isFinite && (0.01...1.15).contains(ratio) ? ratio : nil
        } else {
            maximumCapacityRatio = nil
        }

        let batteryPowerWatts = resolvedBatteryPowerWatts(
            properties: properties,
            powerTelemetry: powerTelemetry
        )

        let systemLoadWatts = signedInt64(powerTelemetry?["SystemLoad"]).flatMap { milliwatts -> Double? in
            guard (0...400_000).contains(milliwatts) else { return nil }
            let watts = Double(milliwatts) / 1_000.0
            return watts.isFinite ? watts : nil
        }

        let adapterWatts = signedInt64(adapterDetails?["Watts"]).flatMap { value in
            (1...500).contains(value) ? Int(value) : nil
        }

        let temperatureCelsius = resolvedTemperatureCelsius(from: properties)

        let telemetry = BatteryHardwareTelemetry(
            cycleCount: cycleCount,
            designCycleCount: designCycleCount,
            maximumCapacityRatio: maximumCapacityRatio,
            batteryPowerWatts: batteryPowerWatts,
            systemLoadWatts: systemLoadWatts,
            adapterWatts: adapterWatts,
            temperatureCelsius: temperatureCelsius
        )
        guard telemetry.cycleCount != nil
                || telemetry.designCycleCount != nil
                || telemetry.maximumCapacityRatio != nil
                || telemetry.batteryPowerWatts != nil
                || telemetry.systemLoadWatts != nil
                || telemetry.adapterWatts != nil
                || telemetry.temperatureCelsius != nil else {
            return nil
        }
        return telemetry
    }

    /// 优先由 `Voltage(mV) × InstantAmperage(mA)` 计算电池实时功率（瓦），缺省时回退 `PowerTelemetryData.BatteryPower(mW)`。
    private static func resolvedBatteryPowerWatts(
        properties: [String: Any],
        powerTelemetry: [String: Any]?
    ) -> Double? {
        if let voltageMilliVolts = signedInt64(properties["Voltage"]),
           (5_000...30_000).contains(voltageMilliVolts),
           let amperageMilliAmps = signedInt64(properties["InstantAmperage"])
            ?? signedInt64(properties["Amperage"]) {
            let watts = (Double(voltageMilliVolts) * Double(amperageMilliAmps)) / 1_000_000.0
            if watts.isFinite, abs(watts) <= 300.0 {
                return watts
            }
        }
        if let batteryPowerMilliWatts = signedInt64(powerTelemetry?["BatteryPower"]) {
            let watts = Double(batteryPowerMilliWatts) / 1_000.0
            if watts.isFinite, abs(watts) <= 300.0 {
                return watts
            }
        }
        return nil
    }

    /// 枚举 IOKit `AppleSmartBattery` 节点并安全解析首条有效硬件诊断字典，不可用时返回 `nil`。
    private static func readSmartBatteryTelemetry() -> BatteryHardwareTelemetry? {
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery"),
            &iterator
        )
        guard status == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var unmanagedProperties: Unmanaged<CFMutableDictionary>?
            let result = IORegistryEntryCreateCFProperties(
                service,
                &unmanagedProperties,
                kCFAllocatorDefault,
                0
            )
            guard result == KERN_SUCCESS,
                  let properties = unmanagedProperties?.takeRetainedValue() as? [String: Any],
                  let telemetry = hardwareTelemetry(from: properties) else {
                continue
            }
            return telemetry
        }
        return nil
    }

    /// 纯映射入口让无电池、UPS、无效容量与充电时间可以脱离当前硬件测试。
    static func snapshot(
        from description: [String: Any],
        lowPowerModeEnabled: Bool
    ) -> BatterySnapshot? {
        guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              bool(description[kIOPSIsPresentKey], default: true) else {
            return nil
        }

        let currentCapacity = number(description[kIOPSCurrentCapacityKey])
        let maxCapacity = number(description[kIOPSMaxCapacityKey])
        let level: Double?
        if let currentCapacity,
           let maxCapacity,
           currentCapacity.isFinite,
           maxCapacity.isFinite,
           maxCapacity > 0,
           (0...maxCapacity).contains(currentCapacity) {
            level = currentCapacity / maxCapacity
        } else {
            level = nil
        }

        let isCharged = bool(description[kIOPSIsChargedKey])
        let isCharging = bool(description[kIOPSIsChargingKey])
        let source = powerSource(description[kIOPSPowerSourceStateKey])
        let state: BatteryChargeState
        if isCharged {
            state = .charged
        } else if isCharging {
            state = .charging
        } else if source == .battery {
            state = .discharging
        } else if source == .ac {
            state = .notCharging
        } else {
            state = .unknown
        }

        let timeKey = state == .charging
            ? kIOPSTimeToFullChargeKey
            : kIOPSTimeToEmptyKey
        let minutes = number(description[timeKey])
        let timeRemaining = minutes.flatMap {
            $0.isFinite && $0 > 0 ? $0 * 60 : nil
        }
        let health: BatteryHealthState
        switch description[kIOPSBatteryHealthKey] as? String {
        case kIOPSGoodValue: health = .good
        case kIOPSFairValue: health = .fair
        case kIOPSPoorValue: health = .poor
        default: health = .unknown
        }
        let healthCondition = (description[kIOPSBatteryHealthConditionKey] as? String)
            .flatMap { value in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }

        return BatterySnapshot(
            availability: .available,
            name: description[kIOPSNameKey] as? String,
            level: level,
            chargeState: state,
            powerSource: source,
            timeRemaining: timeRemaining,
            health: health,
            healthCondition: healthCondition,
            isLowPowerModeEnabled: lowPowerModeEnabled
        )
    }

    private static func powerSource(_ value: Any?) -> BatteryPowerSource {
        guard let value = value as? String else { return .unknown }
        if value == kIOPSACPowerValue { return .ac }
        if value == kIOPSBatteryPowerValue { return .battery }
        return .unknown
    }

    private static func bool(_ value: Any?, default defaultValue: Bool = false) -> Bool {
        (value as? NSNumber)?.boolValue ?? defaultValue
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return number.doubleValue
    }

    /// 将 IOKit 整数属性解码为有符号 64 位整数（保留 64 位寄存器二补码符号位），拒绝布尔值与非有限浮点数。
    private static func signedInt64(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        if CFNumberIsFloatType(number) {
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite,
                  doubleValue >= Double(Int64.min),
                  doubleValue < Double(Int64.max) else {
                return nil
            }
            return Int64(doubleValue.rounded())
        }
        return Int64(bitPattern: number.uint64Value)
    }

    /// 仅在值为严格正 64 位整数时返回，用于过滤容量类字段中的零值与负数。
    private static func positiveInt64(_ value: Any?) -> Int64? {
        guard let signed = signedInt64(value), signed > 0 else { return nil }
        return signed
    }

    /// 校验设计循环次数是否位于合法正整数区间（`1...20_000`），避免顶层无效 `0` 短路嵌套 `BatteryData` 回退。
    private static func validDesignCycleCount(_ value: Any?) -> Int? {
        guard let signed = signedInt64(value), (1...20_000).contains(signed) else { return nil }
        return Int(signed)
    }

    /// 优先解析 Apple Silicon 百分之一摄氏度字段 `VirtualTemperature`（`0.01 °C`），缺省时按标准 SBS 十分之一开尔文（`0.1 K`）解析 `Temperature`。
    private static func resolvedTemperatureCelsius(from properties: [String: Any]) -> Double? {
        if let virtualCentiCelsius = signedInt64(properties["VirtualTemperature"]),
           (100...8_000).contains(virtualCentiCelsius) {
            let celsius = Double(virtualCentiCelsius) / 100.0
            if celsius.isFinite {
                return celsius
            }
        }
        if let decikelvin = signedInt64(properties["Temperature"]),
           (2_742...3_532).contains(decikelvin) {
            let celsius = (Double(decikelvin) / 10.0) - 273.15
            if celsius.isFinite, (1.0...80.0).contains(celsius) {
                return celsius
            }
        }
        return nil
    }
}

/// 基于 `IOPSNotificationCreateRunLoopSource` 的零轮询系统电源事件监听器。
///
/// 仅在充电器插拔、充电状态变更或电量阶跃时由系统内核推送回调，平时不产生任何定时器唤醒功耗。
/// 所有 RunLoop 源注册、回调分发、停用标记与托管指针释放均严格串行在主线程（`CFRunLoopGetMain()`），
/// 从根源消除非主线程 `deinit` 释放上下文导致的 Use-After-Free 与 `stop()` 后幻影回调。
@MainActor
final class PowerSourceNotificationMonitor {
    private final class CallbackContext {
        var isActive = true
        let onChange: @MainActor () -> Void

        init(onChange: @escaping @MainActor () -> Void) {
            self.onChange = onChange
        }
    }

    /// 跨线程传递到主队列串行销毁的 CoreFoundation 句柄载荷。
    private struct TeardownPayload: @unchecked Sendable {
        let source: CFRunLoopSource?
        let pointer: UnsafeMutableRawPointer?

        /// 必须在主线程执行：同步关闭回调门控、移出主 RunLoop、失效源并释放托管指针。
        func releaseOnMainThread() {
            if let pointer {
                let box = Unmanaged<CallbackContext>.fromOpaque(pointer).takeUnretainedValue()
                box.isActive = false
            }
            if let source {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                CFRunLoopSourceInvalidate(source)
            }
            if let pointer {
                Unmanaged<CallbackContext>.fromOpaque(pointer).release()
            }
        }
    }

    /// 独立管理 CoreFoundation RunLoop 源与回调指针生命周期，确保在 `stop()` 或任意线程 `deinit` 中安全释放。
    private final class Registration: @unchecked Sendable {
        private let lock = NSLock()
        private var runLoopSource: CFRunLoopSource?
        private var contextPointer: UnsafeMutableRawPointer?

        init(source: CFRunLoopSource, contextPointer: UnsafeMutableRawPointer) {
            self.runLoopSource = source
            self.contextPointer = contextPointer
        }

        /// 幂等注销并失效 `CFRunLoopSource`，并确保回调指针始终在主线程串行释放。
        func invalidate() {
            lock.lock()
            let source = runLoopSource
            let pointer = contextPointer
            runLoopSource = nil
            contextPointer = nil
            lock.unlock()

            guard source != nil || pointer != nil else { return }
            let payload = TeardownPayload(source: source, pointer: pointer)
            if Thread.isMainThread {
                payload.releaseOnMainThread()
            } else {
                DispatchQueue.main.async {
                    payload.releaseOnMainThread()
                }
            }
        }

        deinit {
            invalidate()
        }
    }

    private var registration: Registration?

    /// 启动系统电源通知监听（幂等）；每次电源状态变更在主线程同步回调 `onChange`。
    func start(onChange: @escaping @MainActor () -> Void) {
        guard registration == nil else { return }
        let context = CallbackContext(onChange: onChange)
        let retained = Unmanaged.passRetained(context).toOpaque()
        let callback: IOPowerSourceCallbackType = { rawPointer in
            guard let rawPointer else { return }
            let box = Unmanaged<CallbackContext>.fromOpaque(rawPointer).takeUnretainedValue()
            MainActor.assumeIsolated {
                guard box.isActive else { return }
                box.onChange()
            }
        }
        guard let source = IOPSNotificationCreateRunLoopSource(callback, retained)?.takeRetainedValue() else {
            Unmanaged<CallbackContext>.fromOpaque(retained).release()
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        registration = Registration(source: source, contextPointer: retained)
    }

    /// 停止监听、同步关闭回调门控并释放 RunLoop 源与回调上下文（幂等）。
    func stop() {
        registration?.invalidate()
        registration = nil
    }
}
