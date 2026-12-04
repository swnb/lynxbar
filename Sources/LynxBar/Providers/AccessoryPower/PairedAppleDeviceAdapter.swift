import Darwin
import Foundation
import os

/// 已信任 iPhone / iPad 的原始电量描述（供纯映射与单测使用）。
struct PairedAppleDeviceDescriptor: Equatable, Sendable {
    let udid: String
    let displayName: String
    let deviceClass: String?
    /// `0...100` 电量百分比；读取失败时为 `nil`。
    let batteryPercent: Double?
    let isCharging: Bool?
    let isFullyCharged: Bool?
    let isConnected: Bool
}

/// 底层已信任 iOS/iPadOS 设备订阅客户端边界，隔离 `MobileDevice.framework` 动态加载实现。
@MainActor
protocol PairedAppleDeviceClient: AnyObject {
    var onSnapshot: (@MainActor ([PairedAppleDeviceDescriptor], _ isSupported: Bool) -> Void)? { get set }

    func start()
    func refresh()
    func stop()
}

/// Opt-in 的已信任 iPhone / iPad 电量适配器（USB 与 Finder 同 Wi-Fi）。
///
/// 参考 coconutBattery / Batteries 的零第三方二进制架构，通过 `dlopen` 软加载 macOS 自带的
/// `/System/Library/PrivateFrameworks/MobileDevice.framework` 查询 `com.apple.mobile.battery` 域；
/// 系统升级导致符号不可用、未曾 USB 信任或不在同一 Wi-Fi 时静默降级为不可用，绝不影响主功能。
@MainActor
final class PairedAppleDeviceAdapter: AccessoryPowerAdapter {
    /// 已信任 iPhone / iPad 电量轮询节流间隔（秒），减少无线唤醒开销。
    nonisolated static let refreshInterval: TimeInterval = 30

    let source: AccessoryPowerSource = .pairedAppleDevice

    private let client: PairedAppleDeviceClient
    private let now: @Sendable () -> Date
    private var receive: (@MainActor (AccessoryPowerSourceUpdate) -> Void)?
    private var isRunning = false
    private var lastRefreshAt: Date?
    private var generation: UInt64 = 0

    /// 创建已信任 Apple 设备适配器；支持注入客户端和时钟以便单元测试。
    init(
        client: PairedAppleDeviceClient = MobileDevicePairedAppleClient(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.now = now
    }

    /// 启动设备监听并立即尝试采样当前可达的 USB / 同 Wi-Fi 已信任设备。
    func start(
        receive: @escaping @MainActor (AccessoryPowerSourceUpdate) -> Void
    ) {
        guard !isRunning else { return }
        isRunning = true
        generation &+= 1
        let currentGeneration = generation
        self.receive = receive
        lastRefreshAt = now()
        client.onSnapshot = { [weak self] descriptors, isSupported in
            guard let self, self.isRunning, self.generation == currentGeneration else { return }
            self.publish(descriptors: descriptors, isSupported: isSupported)
        }
        client.start()
    }

    /// 按 `refreshInterval` 节流触发已发现 iPhone / iPad 的电量重查。
    func refresh() {
        guard isRunning else { return }
        let currentTime = now()
        if let lastRefreshAt,
           currentTime.timeIntervalSince(lastRefreshAt) < Self.refreshInterval {
            return
        }
        lastRefreshAt = currentTime
        client.refresh()
    }

    /// 绕过节流窗口立即重新查询当前可达的 USB / 同 Wi-Fi 已信任设备。
    func forceRefresh() {
        guard isRunning else { return }
        lastRefreshAt = now()
        client.refresh()
    }

    /// 停止监听、释放后台 RunLoop 并屏蔽旧代次回调。
    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation &+= 1
        lastRefreshAt = nil
        client.onSnapshot = nil
        client.stop()
        receive = nil
    }

    /// 将客户端快照转换为聚合更新并推送给 `AccessoryPowerViewModel`。
    private func publish(
        descriptors: [PairedAppleDeviceDescriptor],
        isSupported: Bool
    ) {
        let timestamp = now()
        guard isSupported else {
            receive?(AccessoryPowerSourceUpdate(
                source: source,
                availability: .unsupported,
                records: [],
                observedAt: timestamp
            ))
            return
        }
        let records = Self.records(
            from: descriptors,
            now: timestamp,
            staleAfter: Self.refreshInterval * 3
        )
        let availability: AccessoryPowerAvailability = records.contains {
            $0.availability == .available
        } ? .available : .batteryUnavailable
        receive?(AccessoryPowerSourceUpdate(
            source: source,
            availability: availability,
            records: records,
            observedAt: timestamp
        ))
    }

    /// 纯映射入口：将已信任设备描述符列表转换为 `AccessoryPowerRecord`。
    nonisolated static func records(
        from descriptors: [PairedAppleDeviceDescriptor],
        now: Date,
        staleAfter: TimeInterval = refreshInterval * 3
    ) -> [AccessoryPowerRecord] {
        descriptors.compactMap { descriptor in
            guard descriptor.isConnected else { return nil }
            let normalizedUDID = AccessoryPowerRecord.normalizedHardwareIdentifier(descriptor.udid)
            let stableID = normalizedUDID ?? descriptor.udid
            let category = classifyCategory(
                deviceClass: descriptor.deviceClass,
                displayName: descriptor.displayName
            )
            let identity = AccessoryPowerIdentity(
                source: .pairedAppleDevice,
                stableIdentifier: stableID
            )
            guard let percent = descriptor.batteryPercent,
                  percent.isFinite,
                  (0...100).contains(percent) else {
                return AccessoryPowerRecord(
                    identity: identity,
                    displayName: descriptor.displayName,
                    availability: .batteryUnavailable,
                    parts: [],
                    observedAt: now,
                    staleAfter: staleAfter,
                    hardwareIdentifier: normalizedUDID,
                    category: category
                )
            }
            let chargeState: AccessoryChargeState
            if descriptor.isFullyCharged == true {
                chargeState = .full
            } else if descriptor.isCharging == true {
                chargeState = .charging
            } else if descriptor.isCharging == false {
                chargeState = .discharging
            } else {
                chargeState = .unknown
            }
            return AccessoryPowerRecord(
                identity: identity,
                displayName: descriptor.displayName,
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
                hardwareIdentifier: normalizedUDID,
                category: category
            )
        }
    }

    /// 根据 `DeviceClass` 或名称区分 iPhone / iPad 图标类型。
    nonisolated private static func classifyCategory(
        deviceClass: String?,
        displayName: String
    ) -> AccessoryDeviceCategory {
        let lowerClass = deviceClass?.lowercased() ?? ""
        let lowerName = displayName.lowercased()
        if lowerClass.contains("ipad") || lowerName.contains("ipad") {
            return .iPad
        }
        if lowerClass.contains("iphone") || lowerName.contains("iphone") {
            return .iPhone
        }
        return .iPhone
    }
}

// MARK: - Dynamic MobileDevice.framework Bridge

/// 通过 `dlopen` 软加载 macOS 系统内置 `MobileDevice.framework` 的只读客户端实现。
/// 所有阻塞式 `AMDeviceConnect`/`AMDeviceCopyValue` 与 `CFRunLoop` 均隔离在独立后台线程运行。
@MainActor
final class MobileDevicePairedAppleClient: PairedAppleDeviceClient {
    var onSnapshot: (@MainActor ([PairedAppleDeviceDescriptor], _ isSupported: Bool) -> Void)?

    private var worker: MobileDeviceWorker?

    /// 启动后台订阅线程并回调初始快照。
    func start() {
        guard worker == nil else { return }
        let worker = MobileDeviceWorker { [weak self] descriptors, isSupported in
            Task { @MainActor [weak self] in
                self?.onSnapshot?(descriptors, isSupported)
            }
        }
        self.worker = worker
        worker.start()
    }

    /// 触发后台线程重新查询所有当前可达设备的电量。
    func refresh() {
        worker?.requestRefresh()
    }

    /// 停止后台线程、取消 `AMDevice` 订阅并释放句柄。
    func stop() {
        worker?.stop()
        worker = nil
    }
}

/// `AMDeviceNotificationSubscribe` 回调上下文结构布局。
private struct AMDeviceNotificationCallbackInfo {
    var dev: UnsafeMutableRawPointer?
    var msg: UInt32
}

/// 隔离在独立后台线程运行 `CFRunLoop` 的 `MobileDevice.framework` 软加载工作器。
private final class MobileDeviceWorker: @unchecked Sendable {
    private typealias AMDeviceRef = UnsafeMutableRawPointer
    private typealias AMDeviceNotificationRef = UnsafeMutableRawPointer
    private typealias NotificationCallback = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?
    ) -> Void

    private typealias SubscribeFunc = @convention(c) (
        NotificationCallback,
        UInt32,
        UInt32,
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<AMDeviceNotificationRef?>?
    ) -> Int32

    private typealias SubscribeWithOptionsFunc = @convention(c) (
        NotificationCallback,
        UInt32,
        UInt32,
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<AMDeviceNotificationRef?>?,
        CFDictionary?
    ) -> Int32

    private typealias UnsubscribeFunc = @convention(c) (AMDeviceNotificationRef?) -> Int32
    private typealias CopyDeviceIdentifierFunc = @convention(c) (AMDeviceRef?) -> Unmanaged<CFString>?
    private typealias SimpleDeviceFunc = @convention(c) (AMDeviceRef?) -> Int32
    private typealias CopyValueFunc = @convention(c) (
        AMDeviceRef?,
        CFString?,
        CFString?
    ) -> Unmanaged<CFTypeRef>?
    private typealias CreateDeviceListFunc = @convention(c) () -> Unmanaged<CFArray>?

    private struct Symbols {
        let handle: UnsafeMutableRawPointer
        let subscribe: SubscribeFunc
        let subscribeWithOptions: SubscribeWithOptionsFunc?
        let unsubscribe: UnsubscribeFunc?
        let createDeviceList: CreateDeviceListFunc?
        let copyDeviceIdentifier: CopyDeviceIdentifierFunc
        let connect: SimpleDeviceFunc
        let isPaired: SimpleDeviceFunc
        let validatePairing: SimpleDeviceFunc
        let startSession: SimpleDeviceFunc
        let stopSession: SimpleDeviceFunc
        let disconnect: SimpleDeviceFunc
        let copyValue: CopyValueFunc
    }

    private let onUpdate: @Sendable ([PairedAppleDeviceDescriptor], Bool) -> Void
    private let lock = NSLock()
    private var isStopped = false
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var symbols: Symbols?
    private var notificationRef: AMDeviceNotificationRef?
    private var activeDevices: [String: AMDeviceRef] = [:]

    /// 使用结果回调初始化后台工作器。
    init(onUpdate: @escaping @Sendable ([PairedAppleDeviceDescriptor], Bool) -> Void) {
        self.onUpdate = onUpdate
    }

    /// 启动独立后台线程加载 `MobileDevice.framework` 并订阅 USB / Wi-Fi 已信任设备。
    func start() {
        let workerThread = Thread { [weak self] in
            self?.runWorkerLoop()
        }
        workerThread.name = "com.swnb.LynxBar.MobileDeviceWorker"
        workerThread.qualityOfService = .utility
        lock.withLock {
            thread = workerThread
        }
        workerThread.start()
    }

    /// 在后台 RunLoop 上异步触发一次电量轮询。
    func requestRefresh() {
        let targetRunLoop: CFRunLoop? = lock.withLock {
            isStopped ? nil : runLoop
        }
        guard let targetRunLoop else { return }
        CFRunLoopPerformBlock(targetRunLoop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            self?.pollAllDevices()
        }
        CFRunLoopWakeUp(targetRunLoop)
    }

    /// 标记停止并唤醒后台 RunLoop 退出与清理资源。
    func stop() {
        let targetRunLoop: CFRunLoop? = lock.withLock {
            isStopped = true
            return runLoop
        }
        if let targetRunLoop {
            CFRunLoopPerformBlock(targetRunLoop, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopStop(targetRunLoop)
            }
            CFRunLoopWakeUp(targetRunLoop)
        }
    }

    /// 后台线程主入口：软加载符号、注册设备通知并运行 `CFRunLoop` 直至 `stop()`。
    private func runWorkerLoop() {
        guard let loaded = Self.loadSymbols() else {
            Log.sampling.debug("MobileDevice.framework unavailable on this macOS build")
            emit([], isSupported: false)
            return
        }
        symbols = loaded

        let currentRunLoop = CFRunLoopGetCurrent()
        let alreadyStopped: Bool = lock.withLock {
            runLoop = currentRunLoop
            return isStopped
        }
        guard !alreadyStopped else {
            dlclose(loaded.handle)
            symbols = nil
            return
        }

        let contextPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: NotificationCallback = { rawInfo, userInfo in
            guard let rawInfo, let userInfo else { return }
            let info = rawInfo.assumingMemoryBound(to: AMDeviceNotificationCallbackInfo.self).pointee
            let worker = Unmanaged<MobileDeviceWorker>.fromOpaque(userInfo).takeUnretainedValue()
            worker.handleNotification(device: info.dev, message: info.msg)
        }

        var ref: AMDeviceNotificationRef?
        var status: Int32 = -1
        if let subscribeWithOptions = loaded.subscribeWithOptions {
            let options = [
                "NotificationOptionSearchForPairedDevices": true,
                "NotificationOptionSearchForWiFiDevices": true,
            ] as CFDictionary
            status = subscribeWithOptions(callback, 0, 0, contextPtr, &ref, options)
        }
        if status != 0 || ref == nil {
            ref = nil
            status = loaded.subscribe(callback, 0, 0, contextPtr, &ref)
        }

        guard status == 0, let ref else {
            Log.sampling.debug("AMDeviceNotificationSubscribe failed with status \(status, privacy: .public)")
            emit([], isSupported: false)
            dlclose(loaded.handle)
            symbols = nil
            return
        }

        notificationRef = ref
        // 先扫描当前已挂接的 USB/Wi-Fi 设备并立即发布，再持续监听后续实时插拔事件。
        pollAllDevices()
        CFRunLoopRun()

        // 退出清理
        if let unsubscribe = loaded.unsubscribe {
            _ = unsubscribe(ref)
        }
        notificationRef = nil
        activeDevices.removeAll()
        lock.withLock {
            runLoop = nil
            thread = nil
        }
        dlclose(loaded.handle)
        symbols = nil
    }

    /// 处理 `AMDevice` 连接/断开事件并刷新设备列表（显式 `autoreleasepool` 防止裸 `CFRunLoop` 线程堆积临时对象）。
    private func handleNotification(device: AMDeviceRef?, message: UInt32) {
        autoreleasepool {
            guard !lock.withLock({ isStopped }),
                  let device,
                  let symbols else {
                return
            }
            guard let udid = symbols.copyDeviceIdentifier(device)?.takeRetainedValue() as String?,
                  !udid.isEmpty else {
                return
            }
            switch message {
            case 1: // Connected
                activeDevices[udid] = device
                pollAllDevices()
            case 2: // Disconnected
                activeDevices.removeValue(forKey: udid)
                pollAllDevices()
            default:
                break
            }
        }
    }

    /// 遍历当前可达的所有已信任 iPhone / iPad 并查询电量状态（保持 `retainedDeviceList` 存活至查询结束以避免悬空指针）。
    private func pollAllDevices() {
        autoreleasepool {
            guard !lock.withLock({ isStopped }),
                  let symbols else {
                return
            }
            var candidates = activeDevices
            let retainedDeviceList: [AnyObject]? = symbols.createDeviceList?()?.takeRetainedValue() as? [AnyObject]
            if let list = retainedDeviceList {
                for item in list {
                    let deviceRef = Unmanaged.passUnretained(item).toOpaque()
                    if let udid = symbols.copyDeviceIdentifier(deviceRef)?.takeRetainedValue() as String?,
                       !udid.isEmpty,
                       candidates[udid] == nil {
                        candidates[udid] = deviceRef
                    }
                }
            }
            var descriptors: [PairedAppleDeviceDescriptor] = []
            for (udid, device) in candidates {
                if let descriptor = queryDevice(udid: udid, device: device, symbols: symbols) {
                    descriptors.append(descriptor)
                }
            }
            withExtendedLifetime(retainedDeviceList) {}
            emit(descriptors, isSupported: true)
        }
    }

    /// 在单台设备上建立短暂只读 lockdown 会话，读取设备名称与 `com.apple.mobile.battery` 域。
    private func queryDevice(
        udid: String,
        device: AMDeviceRef,
        symbols: Symbols
    ) -> PairedAppleDeviceDescriptor? {
        guard symbols.connect(device) == 0 else { return nil }
        defer { _ = symbols.disconnect(device) }

        guard symbols.isPaired(device) == 1,
              symbols.validatePairing(device) == 0,
              symbols.startSession(device) == 0 else {
            return nil
        }
        defer { _ = symbols.stopSession(device) }

        let name = copyString(device: device, domain: nil, key: "DeviceName", symbols: symbols)
            ?? NSLocalizedString("Apple Device", comment: "")
        let deviceClass = copyString(device: device, domain: nil, key: "DeviceClass", symbols: symbols)
        let batteryDomain = "com.apple.mobile.battery" as CFString
        let capacity = copyDouble(
            device: device,
            domain: batteryDomain,
            key: "BatteryCurrentCapacity",
            symbols: symbols
        )
        let isCharging = copyBool(
            device: device,
            domain: batteryDomain,
            key: "BatteryIsCharging",
            symbols: symbols
        )
        let isFullyCharged = copyBool(
            device: device,
            domain: batteryDomain,
            key: "FullyCharged",
            symbols: symbols
        )

        return PairedAppleDeviceDescriptor(
            udid: udid,
            displayName: name,
            deviceClass: deviceClass,
            batteryPercent: capacity,
            isCharging: isCharging,
            isFullyCharged: isFullyCharged,
            isConnected: true
        )
    }

    /// 从 lockdown 读取字符串属性。
    private func copyString(
        device: AMDeviceRef,
        domain: CFString?,
        key: String,
        symbols: Symbols
    ) -> String? {
        guard let ref = symbols.copyValue(device, domain, key as CFString)?.takeRetainedValue() else {
            return nil
        }
        return ref as? String
    }

    /// 从 lockdown 读取数值属性，排除布尔值。
    private func copyDouble(
        device: AMDeviceRef,
        domain: CFString?,
        key: String,
        symbols: Symbols
    ) -> Double? {
        guard let ref = symbols.copyValue(device, domain, key as CFString)?.takeRetainedValue(),
              let number = ref as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return number.doubleValue
    }

    /// 从 lockdown 读取布尔属性。
    private func copyBool(
        device: AMDeviceRef,
        domain: CFString?,
        key: String,
        symbols: Symbols
    ) -> Bool? {
        guard let ref = symbols.copyValue(device, domain, key as CFString)?.takeRetainedValue(),
              let number = ref as? NSNumber else {
            return nil
        }
        return number.boolValue
    }

    /// 仅在未停止时向上层发送快照。
    private func emit(_ descriptors: [PairedAppleDeviceDescriptor], isSupported: Bool) {
        guard !lock.withLock({ isStopped }) else { return }
        onUpdate(descriptors, isSupported)
    }

    /// 动态加载 `MobileDevice.framework` 并解析必需的 `AMDevice*` C 符号；任一关键符号缺失返回 nil。
    private static func loadSymbols() -> Symbols? {
        let candidates = [
            "/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice",
            "/Library/Apple/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice",
        ]
        var openedHandle: UnsafeMutableRawPointer?
        for path in candidates {
            if let handle = dlopen(path, RTLD_LAZY) {
                openedHandle = handle
                break
            }
        }
        guard let handle = openedHandle else { return nil }

        func resolve<T>(_ name: String, as type: T.Type) -> T? {
            guard let symbol = dlsym(handle, name) else { return nil }
            return unsafeBitCast(symbol, to: T.self)
        }

        guard let subscribe = resolve("AMDeviceNotificationSubscribe", as: SubscribeFunc.self),
              let copyDeviceIdentifier = resolve("AMDeviceCopyDeviceIdentifier", as: CopyDeviceIdentifierFunc.self),
              let connect = resolve("AMDeviceConnect", as: SimpleDeviceFunc.self),
              let isPaired = resolve("AMDeviceIsPaired", as: SimpleDeviceFunc.self),
              let validatePairing = resolve("AMDeviceValidatePairing", as: SimpleDeviceFunc.self),
              let startSession = resolve("AMDeviceStartSession", as: SimpleDeviceFunc.self),
              let stopSession = resolve("AMDeviceStopSession", as: SimpleDeviceFunc.self),
              let disconnect = resolve("AMDeviceDisconnect", as: SimpleDeviceFunc.self),
              let copyValue = resolve("AMDeviceCopyValue", as: CopyValueFunc.self) else {
            dlclose(handle)
            return nil
        }

        return Symbols(
            handle: handle,
            subscribe: subscribe,
            subscribeWithOptions: resolve("AMDeviceNotificationSubscribeWithOptions", as: SubscribeWithOptionsFunc.self),
            unsubscribe: resolve("AMDeviceNotificationUnsubscribe", as: UnsubscribeFunc.self),
            createDeviceList: resolve("AMDCreateDeviceList", as: CreateDeviceListFunc.self),
            copyDeviceIdentifier: copyDeviceIdentifier,
            connect: connect,
            isPaired: isPaired,
            validatePairing: validatePairing,
            startSession: startSession,
            stopSession: stopSession,
            disconnect: disconnect,
            copyValue: copyValue
        )
    }
}
