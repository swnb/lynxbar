import Combine
import Foundation
import IOKit.ps

/// 外设电量的进程级聚合所有者。
///
/// 本机蓝牙（AirPods / 蓝牙耳机 / 键鼠）、IOKit HID 外设与游戏手柄随 `.accessoryPower` demand 自动启停；
/// 标准 BLE（`180F`）与已信任 iPhone / iPad（USB / Finder Wi-Fi）仅在用户显式 opt-in 且有 demand 时启动。
/// 跨来源仅按显式硬件标识去重，不靠名称猜测；每个来源三周期后丢弃旧百分比，停止 demand 拒绝所有旧代异步事件。
@MainActor
final class AccessoryPowerViewModel: ObservableObject, DemandDrivenModule {
    @Published private(set) var snapshot = AccessoryPowerSnapshot()

    private let settings: Settings
    private let bluetoothAdapter: any AccessoryPowerAdapter
    private let hidAdapter: any AccessoryPowerAdapter
    private let gameControllerAdapter: any AccessoryPowerAdapter
    private let standardBLEAdapter: any AccessoryPowerAdapter
    private let pairedAppleDeviceAdapter: any AccessoryPowerAdapter
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private var updates: [AccessoryPowerSource: AccessoryPowerSourceUpdate] = [:]
    private var refreshTask: Task<Void, Never>?
    private var eventDebounceTask: Task<Void, Never>?
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var cancellables = Set<AnyCancellable>()
    private var isRunning = false
    private var isBLERunning = false
    private var isPairedAppleRunning = false
    private var samplingGeneration: UInt64 = 0
    private var bleGeneration: UInt64 = 0
    private var pairedAppleGeneration: UInt64 = 0

    /// 初始化外设电量视图模型；所有适配器均可注入替身以支持纯单元测试。
    init(
        settings: Settings,
        bluetoothAdapter: (any AccessoryPowerAdapter)? = nil,
        hidAdapter: (any AccessoryPowerAdapter)? = nil,
        gameControllerAdapter: (any AccessoryPowerAdapter)? = nil,
        standardBLEAdapter: (any AccessoryPowerAdapter)? = nil,
        pairedAppleDeviceAdapter: (any AccessoryPowerAdapter)? = nil,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        }
    ) {
        self.settings = settings
        self.bluetoothAdapter = bluetoothAdapter ?? BluetoothAccessoryAdapter()
        self.hidAdapter = hidAdapter ?? HIDAccessoryAdapter()
        self.gameControllerAdapter = gameControllerAdapter ?? GameControllerAdapter()
        self.standardBLEAdapter = standardBLEAdapter ?? StandardBLEBatteryAdapter()
        self.pairedAppleDeviceAdapter = pairedAppleDeviceAdapter ?? PairedAppleDeviceAdapter()
        self.sleeper = sleeper

        settings.$standardBLEBatteryEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self, isRunning else { return }
                // @Published 在属性赋值前发布；必须使用参数，不能重读旧 settings 值。
                updateBLELifecycle(enabled: enabled)
            }
            .store(in: &cancellables)

        settings.$pairedAppleDeviceBatteryEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self, isRunning else { return }
                updatePairedAppleDeviceLifecycle(enabled: enabled)
            }
            .store(in: &cancellables)
    }

    /// 在 `.accessoryPower` demand 从 0 → 1 时启动所有已启用适配器与周期刷新循环。
    func startSampling() {
        guard !isRunning else { return }
        isRunning = true
        samplingGeneration &+= 1
        let generation = samplingGeneration

        bluetoothAdapter.start { [weak self] update in
            guard let self, isRunning, samplingGeneration == generation,
                  update.source == .systemBluetooth else { return }
            apply(update)
        }
        hidAdapter.start { [weak self] update in
            guard let self, isRunning, samplingGeneration == generation,
                  update.source == .hid else { return }
            apply(update)
        }
        gameControllerAdapter.start { [weak self] update in
            guard let self, isRunning, samplingGeneration == generation,
                  update.source == .gameController else { return }
            apply(update)
        }
        updateBLELifecycle(enabled: settings.standardBLEBatteryEnabled)
        updatePairedAppleDeviceLifecycle(enabled: settings.pairedAppleDeviceBatteryEnabled)
        startPowerSourceObserver()

        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await sleeper(SamplingPolicy.liveInterval(settings.updateInterval))
                } catch {
                    return
                }
                guard !Task.isCancelled, isRunning,
                      samplingGeneration == generation else { return }
                hidAdapter.refresh()
                gameControllerAdapter.refresh()
                bluetoothAdapter.refresh()
                if isPairedAppleRunning {
                    pairedAppleDeviceAdapter.refresh()
                }
                // 重新解析 freshness 不会触发 BLE 读取；其低频保底属于 BLE 适配器。
                reconcile(at: Date())
            }
        }
    }

    /// 立即刷新全部已启用外设来源（绕过蓝牙/iOS 节流间隔，供手动刷新按钮与电源事件使用）。
    func refreshNow() {
        guard isRunning else { return }
        hidAdapter.forceRefresh()
        gameControllerAdapter.forceRefresh()
        bluetoothAdapter.forceRefresh()
        if isBLERunning {
            standardBLEAdapter.forceRefresh()
        }
        if isPairedAppleRunning {
            pairedAppleDeviceAdapter.forceRefresh()
        }
        reconcile(at: Date())
    }

    /// 在 demand 归零时停止全部适配器并使所有在途异步回调失效，同时保留最后快照。
    func stopSampling() {
        guard isRunning else { return }
        isRunning = false
        samplingGeneration &+= 1
        bleGeneration &+= 1
        pairedAppleGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        eventDebounceTask?.cancel()
        eventDebounceTask = nil
        stopPowerSourceObserver()
        bluetoothAdapter.stop()
        hidAdapter.stop()
        gameControllerAdapter.stop()
        standardBLEAdapter.stop()
        pairedAppleDeviceAdapter.stop()
        isBLERunning = false
        isPairedAppleRunning = false
    }

    /// 注册 `IOPSNotificationCreateRunLoopSource`，在外设连接、断开或电量变化时实时触发刷新。
    private func startPowerSourceObserver() {
        guard powerSourceRunLoopSource == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { rawContext in
            guard let rawContext else { return }
            let viewModel = Unmanaged<AccessoryPowerViewModel>.fromOpaque(rawContext).takeUnretainedValue()
            Task { @MainActor [weak viewModel] in
                viewModel?.scheduleEventDrivenRefresh()
            }
        }
        guard let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() else {
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerSourceRunLoopSource = source
    }

    /// 注销 IOKit 电源变化通知源。
    private func stopPowerSourceObserver() {
        guard let source = powerSourceRunLoopSource else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        powerSourceRunLoopSource = nil
    }

    /// 对突发电源通知做 0.8s 去抖，避免单次插拔触发多次 `system_profiler` 子进程。
    private func scheduleEventDrivenRefresh() {
        guard isRunning else { return }
        let currentGeneration = samplingGeneration
        eventDebounceTask?.cancel()
        eventDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, !Task.isCancelled, self.isRunning,
                  self.samplingGeneration == currentGeneration else { return }
            self.refreshNow()
        }
    }

    /// 归一化单来源更新并按接收时钟重新聚合快照。
    private func apply(_ update: AccessoryPowerSourceUpdate) {
        updates[update.source] = normalized(update)
        // 使用接收时钟而非来源时间作为“现在”，未来时间不能成为当前读数。
        reconcile(at: Date())
    }

    /// 根据 opt-in 开关启停标准 BLE Battery Service 适配器。
    private func updateBLELifecycle(enabled: Bool) {
        if enabled, !isBLERunning {
            isBLERunning = true
            bleGeneration &+= 1
            let generation = bleGeneration
            standardBLEAdapter.start { [weak self] update in
                guard let self, isRunning, isBLERunning, update.source == .standardBLE,
                      bleGeneration == generation else { return }
                apply(update)
            }
        } else if !enabled {
            bleGeneration &+= 1
            if isBLERunning { standardBLEAdapter.stop() }
            isBLERunning = false
            let now = Date()
            updates[.standardBLE] = AccessoryPowerSourceUpdate(
                source: .standardBLE,
                availability: .optedOut,
                records: [],
                observedAt: now
            )
            reconcile(at: now)
        }
    }

    /// 根据 opt-in 开关启停已信任 iPhone / iPad 适配器。
    private func updatePairedAppleDeviceLifecycle(enabled: Bool) {
        if enabled, !isPairedAppleRunning {
            isPairedAppleRunning = true
            pairedAppleGeneration &+= 1
            let generation = pairedAppleGeneration
            pairedAppleDeviceAdapter.start { [weak self] update in
                guard let self, isRunning, isPairedAppleRunning,
                      update.source == .pairedAppleDevice,
                      pairedAppleGeneration == generation else { return }
                apply(update)
            }
        } else if !enabled {
            pairedAppleGeneration &+= 1
            if isPairedAppleRunning { pairedAppleDeviceAdapter.stop() }
            isPairedAppleRunning = false
            let now = Date()
            updates[.pairedAppleDevice] = AccessoryPowerSourceUpdate(
                source: .pairedAppleDevice,
                availability: .optedOut,
                records: [],
                observedAt: now
            )
            reconcile(at: now)
        }
    }

    /// 按当前时钟重算合并快照与过期状态。
    private func reconcile(at now: Date) {
        snapshot = AccessoryPowerMerger.merge(updates: updates, now: now)
    }

    /// 将每条记录的 `staleAfter` 统一归一化为对应来源采样周期的 3 倍。
    private func normalized(_ update: AccessoryPowerSourceUpdate) -> AccessoryPowerSourceUpdate {
        let sourceInterval: TimeInterval
        switch update.source {
        case .systemBluetooth:
            sourceInterval = BluetoothAccessoryAdapter.refreshInterval
        case .hid, .gameController:
            sourceInterval = SamplingPolicy.liveInterval(settings.updateInterval)
        case .standardBLE:
            sourceInterval = StandardBLEBatteryAdapter.refreshInterval
        case .pairedAppleDevice:
            sourceInterval = PairedAppleDeviceAdapter.refreshInterval
        }
        return AccessoryPowerSourceUpdate(
            source: update.source,
            availability: update.availability,
            records: update.records.map { record in
                AccessoryPowerRecord(
                    identity: record.identity,
                    displayName: record.displayName,
                    availability: record.availability,
                    parts: record.parts,
                    observedAt: record.observedAt,
                    staleAfter: sourceInterval * 3,
                    hardwareIdentifier: record.hardwareIdentifier,
                    category: record.category
                )
            },
            observedAt: update.observedAt
        )
    }
}
