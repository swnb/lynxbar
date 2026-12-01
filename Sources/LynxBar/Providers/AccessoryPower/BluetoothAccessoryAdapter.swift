import Foundation
import os

/// 已连接 macOS 蓝牙外设（AirPods、Beats、第三方蓝牙耳机与键鼠）电量适配器。
///
/// 通过官方系统工具 `/usr/sbin/system_profiler SPBluetoothDataType -json` 在后台异步采样，
/// 无需蓝牙权限弹窗、不干扰蓝牙连接，并在 `AccessoryPower` 有需求时按低频节流刷新。
@MainActor
final class BluetoothAccessoryAdapter: AccessoryPowerAdapter {
    /// 蓝牙系统报告保底刷新间隔（秒）；收到系统电源变化事件或手动点击刷新时会立即触发。
    nonisolated static let refreshInterval: TimeInterval = 10

    /// `system_profiler` 子进程超时上限（秒），避免异常阻塞采样循环。
    nonisolated static let commandTimeout: TimeInterval = 5.0

    /// `system_profiler SPBluetoothDataType -json` 解析结果。
    enum ParseResult: Equatable, Sendable {
        case poweredOff
        case devices([AccessoryPowerRecord])
        case unavailable
    }

    let source: AccessoryPowerSource = .systemBluetooth

    private let fetcher: @Sendable () -> Data?
    private let now: @Sendable () -> Date
    private var receive: (@MainActor (AccessoryPowerSourceUpdate) -> Void)?
    private var isRunning = false
    private var isSamplingInFlight = false
    private var lastSampleStartedAt: Date?
    private var generation: UInt64 = 0
    private var samplingTask: Task<Void, Never>?

    /// 创建蓝牙外设适配器；允许测试注入自定义 JSON 抓取器与时钟。
    init(
        fetcher: @escaping @Sendable () -> Data? = BluetoothAccessoryAdapter.fetchSystemProfilerJSON,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fetcher = fetcher
        self.now = now
    }

    /// 启动适配器并立即触发一次后台蓝牙电量采样。
    func start(
        receive: @escaping @MainActor (AccessoryPowerSourceUpdate) -> Void
    ) {
        guard !isRunning else { return }
        isRunning = true
        generation &+= 1
        self.receive = receive
        lastSampleStartedAt = nil
        triggerSample(force: true)
    }

    /// 按 `refreshInterval` 节流触发后台刷新，避免在秒级主循环中频繁 fork 子进程。
    func refresh() {
        guard isRunning else { return }
        triggerSample(force: false)
    }

    /// 绕过节流窗口立即触发一次后台蓝牙电量采样（用于电源事件通知或手动刷新）。
    func forceRefresh() {
        guard isRunning else { return }
        triggerSample(force: true)
    }

    /// 停止采样、取消在途任务并使旧代次回调失效。
    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation &+= 1
        samplingTask?.cancel()
        samplingTask = nil
        isSamplingInFlight = false
        lastSampleStartedAt = nil
        receive = nil
    }

    /// 根据节流窗口与单飞门控调度一次后台 `system_profiler` 采集。
    private func triggerSample(force: Bool) {
        guard isRunning, !isSamplingInFlight else { return }
        let currentTime = now()
        if !force, let lastSampleStartedAt,
           currentTime.timeIntervalSince(lastSampleStartedAt) < Self.refreshInterval {
            return
        }
        isSamplingInFlight = true
        lastSampleStartedAt = currentTime
        let currentGeneration = generation
        let fetcher = self.fetcher
        let nowProvider = self.now
        samplingTask = Task.detached(priority: .utility) { [weak self] in
            let data = fetcher()
            let sampleTime = nowProvider()
            let parsed: ParseResult = data.map {
                Self.parse(
                    jsonData: $0,
                    now: sampleTime,
                    staleAfter: Self.refreshInterval * 3
                )
            } ?? .unavailable
            await MainActor.run { [weak self] in
                guard let self, self.isRunning, self.generation == currentGeneration else { return }
                self.isSamplingInFlight = false
                self.publish(parsed, at: sampleTime)
            }
        }
    }

    /// 将解析后的蓝牙外设快照发布给聚合所有者。
    private func publish(_ result: ParseResult, at timestamp: Date) {
        switch result {
        case .poweredOff:
            receive?(AccessoryPowerSourceUpdate(
                source: source,
                availability: .bluetoothPoweredOff,
                records: [],
                observedAt: timestamp
            ))
        case .unavailable:
            receive?(AccessoryPowerSourceUpdate(
                source: source,
                availability: .batteryUnavailable,
                records: [],
                observedAt: timestamp
            ))
        case .devices(let records):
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
    }

    /// 执行 `/usr/sbin/system_profiler SPBluetoothDataType -json` 并带超时返回原始 JSON 字节。
    nonisolated static func fetchSystemProfilerJSON() -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPBluetoothDataType", "-json"]

        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let timeoutWorkItem = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
            }
        }

        do {
            try process.run()
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + commandTimeout,
                execute: timeoutWorkItem
            )
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeoutWorkItem.cancel()
            guard process.terminationStatus == 0, !data.isEmpty else {
                Log.sampling.debug(
                    "system_profiler SPBluetoothDataType failed (status \(process.terminationStatus, privacy: .public))"
                )
                return nil
            }
            return data
        } catch {
            timeoutWorkItem.cancel()
            Log.sampling.debug(
                "Failed to run system_profiler SPBluetoothDataType: \(error.localizedDescription, privacy: .private)"
            )
            return nil
        }
    }

    /// 纯解析入口：从 `system_profiler SPBluetoothDataType -json` 输出提取已连接外设电量与形态分类。
    nonisolated static func parse(
        jsonData: Data,
        now: Date,
        staleAfter: TimeInterval = refreshInterval * 3
    ) -> ParseResult {
        guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let entries = root["SPBluetoothDataType"] as? [[String: Any]],
              !entries.isEmpty else {
            return .unavailable
        }

        var sawControllerInfo = false
        var allPoweredOff = true
        var records: [AccessoryPowerRecord] = []

        for entry in entries {
            if let controller = entry["controller_properties"] as? [String: Any],
               let state = controller["controller_state"] as? String {
                sawControllerInfo = true
                if state != "attrib_off" {
                    allPoweredOff = false
                }
            }
            guard let connectedList = entry["device_connected"] as? [[String: Any]] else {
                continue
            }
            allPoweredOff = false

            for deviceMap in connectedList {
                for (rawName, rawValue) in deviceMap {
                    guard let properties = rawValue as? [String: Any] else { continue }
                    if let record = record(
                        displayName: rawName,
                        properties: properties,
                        now: now,
                        staleAfter: staleAfter
                    ) {
                        records.append(record)
                    }
                }
            }
        }

        if sawControllerInfo, allPoweredOff, records.isEmpty {
            return .poweredOff
        }
        return .devices(records)
    }

    /// 将单台已连接蓝牙设备的属性字典映射为 `AccessoryPowerRecord`；无任何有效电量字段时返回 nil。
    nonisolated private static func record(
        displayName: String,
        properties: [String: Any],
        now: Date,
        staleAfter: TimeInterval
    ) -> AccessoryPowerRecord? {
        let partSpecs: [(AccessoryBatteryPartKind, String)] = [
            (.main, "device_batteryLevelMain"),
            (.left, "device_batteryLevelLeft"),
            (.right, "device_batteryLevelRight"),
            (.case, "device_batteryLevelCase"),
        ]

        var parts: [AccessoryBatteryPart] = []
        for (kind, key) in partSpecs {
            if let level = parseBatteryRatio(properties[key]) {
                parts.append(AccessoryBatteryPart(
                    kind: kind,
                    level: level,
                    chargeState: .unknown,
                    observedAt: now
                ))
            }
        }

        guard !parts.isEmpty else { return nil }

        let address = (properties["device_address"] as? String)
            .flatMap(AccessoryPowerRecord.normalizedHardwareIdentifier)
        let serial = (properties["device_serialNumber"] as? String)
            .flatMap(AccessoryPowerRecord.normalizedHardwareIdentifier)
        let stableID = address ?? serial ?? "bt:\(displayName)"
        let category = classifyCategory(
            displayName: displayName,
            properties: properties,
            parts: parts
        )

        return AccessoryPowerRecord(
            identity: AccessoryPowerIdentity(
                source: .systemBluetooth,
                stableIdentifier: stableID
            ),
            displayName: displayName,
            availability: .available,
            parts: parts,
            observedAt: now,
            staleAfter: staleAfter,
            hardwareIdentifier: address ?? serial,
            category: category
        )
    }

    /// 解析形如 `"90%"`、`90` 或 `0.9` 以外的百分比字段为 `0...1` 比例；非法或越界值返回 nil。
    nonisolated static func parseBatteryRatio(_ rawValue: Any?) -> Double? {
        if let text = rawValue as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let numericString = trimmed.hasSuffix("%")
                ? String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                : trimmed
            guard let percent = Double(numericString),
                  percent.isFinite,
                  (0...100).contains(percent) else {
                return nil
            }
            return percent / 100.0
        }
        if let number = rawValue as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            let value = number.doubleValue
            guard value.isFinite, (0...100).contains(value) else { return nil }
            return value / 100.0
        }
        return nil
    }

    /// 依据蓝牙 `device_minorType`、厂商/产品 ID、名称与分部特征推断设备形态分类。
    nonisolated private static func classifyCategory(
        displayName: String,
        properties: [String: Any],
        parts: [AccessoryBatteryPart]
    ) -> AccessoryDeviceCategory {
        let minorType = (properties["device_minorType"] as? String)?.lowercased() ?? ""
        let lowerName = displayName.lowercased()
        let hasEarbudParts = parts.contains { $0.kind == .left || $0.kind == .right }

        if hasEarbudParts || lowerName.contains("airpods") {
            return .airpods
        }
        if minorType.contains("headphone") || minorType.contains("headset")
            || minorType.contains("speaker") || minorType.contains("audio") {
            return .headphones
        }
        if minorType.contains("trackpad") || lowerName.contains("trackpad") || lowerName.contains("触控板") {
            return .trackpad
        }
        if minorType.contains("keyboard") || lowerName.contains("keyboard") || lowerName.contains("键盘") {
            return .keyboard
        }
        if minorType.contains("mouse") || lowerName.contains("mouse") || lowerName.contains("鼠标") {
            return .mouse
        }
        if minorType.contains("gamepad") || minorType.contains("joystick") {
            return .gameController
        }
        return .generic
    }
}
