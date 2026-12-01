import Foundation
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
}

/// 使用公开 IOKit Power Sources 描述字典读取内置电池状态。
///
/// 循环次数、温度和 raw capacity 等 AppleSmartBattery 注册表字段不属于本模块
/// 的兼容承诺，避免为了更多字段把公开电源状态与未公开实现细节绑在一起。
enum BatteryProvider {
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
                  let snapshot = snapshot(
                    from: description,
                    lowPowerModeEnabled: lowPowerMode
                  ) else {
                continue
            }
            return snapshot
        }

        return BatterySnapshot(isLowPowerModeEnabled: lowPowerMode)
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
