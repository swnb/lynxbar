import AppKit
import Combine
import Foundation

/// `@MainActor` property wrapper that normalizes values before emitting `ObservableObject.objectWillChange`
/// and the projected publisher, preventing re-entrant `didSet` double-emissions and duplicate writes.
@MainActor
@propertyWrapper
final class NormalizedPublished<Value: Equatable> {
    private var storage: Value
    private let normalize: (Value) -> Value
    private let subject: CurrentValueSubject<Value, Never>
    var onCommit: ((Value) -> Void)?

    /// Initializes the wrapper with a normalized starting value and normalization closure.
    init(wrappedValue: Value, normalize: @escaping (Value) -> Value) {
        let normalized = normalize(wrappedValue)
        self.storage = normalized
        self.normalize = normalize
        self.subject = CurrentValueSubject<Value, Never>(normalized)
    }

    /// Fallback access when not hosted in an `ObservableObject` enclosing instance.
    var wrappedValue: Value {
        get { storage }
        set {
            let normalized = normalize(newValue)
            subject.send(normalized)
            storage = normalized
            onCommit?(normalized)
        }
    }

    /// Combine publisher emitting the current normalized value and subsequent normalized updates.
    var projectedValue: AnyPublisher<Value, Never> {
        subject.eraseToAnyPublisher()
    }

    /// Normalizes incoming values before publishing `objectWillChange` or mutating backing storage.
    static subscript<EnclosingSelf: ObservableObject>(
        _enclosingInstance instance: EnclosingSelf,
        wrapped wrappedKeyPath: ReferenceWritableKeyPath<EnclosingSelf, Value>,
        storage storageKeyPath: ReferenceWritableKeyPath<EnclosingSelf, NormalizedPublished<Value>>
    ) -> Value where EnclosingSelf.ObjectWillChangePublisher == ObservableObjectPublisher {
        get {
            instance[keyPath: storageKeyPath].storage
        }
        set {
            let wrapper = instance[keyPath: storageKeyPath]
            let normalized = wrapper.normalize(newValue)
            instance.objectWillChange.send()
            wrapper.subject.send(normalized)
            wrapper.storage = normalized
            wrapper.onCommit?(normalized)
        }
    }
}

enum DiskCapacityCadence: TimeInterval, CaseIterable, Identifiable, Sendable {
    case tenMinutes = 600
    case oneHour = 3_600
    case oneDay = 86_400

    var id: TimeInterval { rawValue }

    var shortLabel: String {
        switch self {
        case .tenMinutes: return "10 min"
        case .oneHour: return "1 hour"
        case .oneDay: return "1 day"
        }
    }

    var scheduleLabel: String {
        switch self {
        case .tenMinutes: return "Every 10 minutes"
        case .oneHour: return "Every 1 hour"
        case .oneDay: return "Every 1 day"
        }
    }

    static func validated(_ rawValue: TimeInterval?) -> Self {
        guard let rawValue, let cadence = Self(rawValue: rawValue) else {
            return .tenMinutes
        }
        return cadence
    }
}

/// Application-wide appearance preference persisted in Settings.
enum AppAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case dark
    case light

    var id: Self { self }

    /// Decodes a persisted raw string, falling back to `.system` when missing or unknown.
    static func validated(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .system
    }

    /// Corresponding AppKit `NSAppearance.Name`, or `nil` when following macOS system appearance.
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: return nil
        case .dark: return .darkAqua
        case .light: return .aqua
        }
    }

    /// Concrete `NSAppearance` for `NSApp.appearance` (`nil` tracks system appearance dynamically).
    var nsAppearance: NSAppearance? {
        appearanceName.flatMap(NSAppearance.init(named:))
    }
}

/// 全局用户设置。线程模型：仅主线程读写（UI 绑定）。
@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()

    /// 可选的刷新间隔（秒）。
    static let intervals: [TimeInterval] = [1, 2, 5, 10]

    /// Valid bounds for `processTopN`, matching the `SettingsView` Stepper range.
    static let processTopNRange = 5...20

    /// Allowed background refresh intervals for AI subscription quota monitoring.
    static let aiUsageRefreshIntervals: [ScheduledRefreshInterval] = ScheduledRefreshModule.aiUsage.allowedIntervals

    /// Allowed refresh intervals for opt-in Public IP lookups.
    static let publicIPRefreshIntervals: [ScheduledRefreshInterval] = [
        .off,
        .tenMinutes,
        .thirtyMinutes,
        .oneHour,
        .sixHours,
    ]

    /// Allowed low-frequency background refresh intervals for Battery and GPU modules.
    static let hardwareBackgroundRefreshIntervals: [ScheduledRefreshInterval] = ScheduledRefreshModule.battery.allowedIntervals

    /// Allowed background attribution sampling intervals for recent top CPU apps history.
    static let cpuAttributionIntervals: [ScheduledRefreshInterval] = ScheduledRefreshModule.cpuAttribution.allowedIntervals

    /// Allowed lightweight background IOKit sampling intervals for physical disk activity history.
    static let diskActivityBackgroundIntervals: [ScheduledRefreshInterval] = ScheduledRefreshModule.diskActivity.allowedIntervals

    private static let xctestSuiteName = "com.swnb.LynxBar.xctest.\(ProcessInfo.processInfo.processIdentifier)"
    private static let xctestDefaultStore: UserDefaults = {
        let suite = UserDefaults(suiteName: xctestSuiteName) ?? UserDefaults()
        suite.removePersistentDomain(forName: xctestSuiteName)
        return suite
    }()

    /// Returns an isolated per-process `UserDefaults` suite when running under XCTest (cleared once
    /// on creation) and `.standard` in production so hosted tests never mutate live user preferences.
    static func makeDefaultStore() -> UserDefaults {
        AppDelegate.isRunningUnderXCTest ? xctestDefaultStore : .standard
    }

    /// Clamps a persisted or caller-supplied `processTopN` count into `5...20`.
    static func validatedProcessTopN(_ rawValue: Int) -> Int {
        min(processTopNRange.upperBound, max(processTopNRange.lowerBound, rawValue))
    }

    /// Normalizes persisted disk cleanup path lists (trims whitespace, expands `~`, standardizes, and deduplicates preserving order).
    static func normalizedCleanupPaths(
        _ rawPaths: [String]?,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        guard let rawPaths else { return [] }
        var seen = Set<String>()
        var normalized: [String] = []
        for raw in rawPaths {
            let canonical = ProtectedPathGuard.normalizedPath(raw, homeURL: homeURL)
            guard !canonical.isEmpty, seen.insert(canonical.lowercased()).inserted else {
                continue
            }
            normalized.append(canonical)
        }
        return normalized
    }

    private enum Key {
        static let updateInterval = "updateInterval"
        static let cpuEnabled = "module.cpu.enabled"
        static let memoryEnabled = "module.memory.enabled"
        static let diskEnabled = "module.disk.enabled"
        static let networkEnabled = "module.network.enabled"
        static let gpuEnabled = "module.gpu.enabled"
        static let batteryEnabled = "module.battery.enabled"
        static let showPublicIP = "network.showPublicIP"
        static let appearanceMode = "general.appearanceMode"
        static let launchAtLogin = "general.launchAtLogin"
        static let processTopN = "process.topN"
        static let diskCapacityCadence = "disk.capacity.cadence"
        static let menuBarDisplayMode = "menuBar.displayMode"
        static let menuBarSlots = "menuBar.slots"
        static let standardBLEBatteryEnabled = "accessory.standardBLE.enabled"
        static let pairedAppleDeviceBatteryEnabled = "accessory.pairedAppleDevice.enabled"
        static let aiUsageEnabled = "aiUsage.enabled"
        static let claudeUsageEnabled = "aiUsage.claude.enabled"
        static let codexUsageEnabled = "aiUsage.codex.enabled"
        static let antigravityUsageEnabled = "aiUsage.antigravity.enabled"
        static let aiQuotaDisplayStyle = "aiUsage.displayStyle"
        static let aiPinnedWindowIDs = "aiUsage.pinnedWindowIDs"
        static let aiUsageSectionVisible = "module.aiUsage.visible"
        static let aiUsageRefreshInterval = "aiUsage.refreshInterval"
        static let publicIPRefreshInterval = "network.publicIP.refreshInterval"
        static let batteryBackgroundRefreshInterval = "battery.backgroundRefreshInterval"
        static let gpuBackgroundRefreshInterval = "gpu.backgroundRefreshInterval"
        static let cpuAttributionInterval = "process.cpuAttribution.interval"
        static let diskActivityBackgroundInterval = "disk.activity.backgroundRefreshInterval"
        static let diskCleanupWhitelistPaths = "disk.cleanup.whitelistPaths"
        static let diskCleanupWorkspaceRoots = "disk.cleanup.workspaceRoots"
    }

    private enum AIUsageSyncTarget: Equatable {
        case claude
        case codex
        case antigravity
        case aggregate
    }

    private enum AIUsageSyncSource {
        case fromProviders
        case fromAggregate(Bool)
    }

    let defaults: UserDefaults
    private var applyingAIUsageSyncTarget: AIUsageSyncTarget?
    private var isFlushingAIUsageSync = false
    private var isAggregateSyncHalted = false
    private var pendingAIUsageSync: AIUsageSyncSource?

    /// Live sampling cadence in seconds, validated against `SamplingPolicy.liveInterval` on load and write.
    @NormalizedPublished var updateInterval: TimeInterval

    @Published var cpuEnabled: Bool {
        didSet { defaults.set(cpuEnabled, forKey: Key.cpuEnabled) }
    }

    @Published var memoryEnabled: Bool {
        didSet { defaults.set(memoryEnabled, forKey: Key.memoryEnabled) }
    }

    @Published var diskEnabled: Bool {
        didSet { defaults.set(diskEnabled, forKey: Key.diskEnabled) }
    }

    @Published var networkEnabled: Bool {
        didSet { defaults.set(networkEnabled, forKey: Key.networkEnabled) }
    }

    @Published var gpuEnabled: Bool {
        didSet { defaults.set(gpuEnabled, forKey: Key.gpuEnabled) }
    }

    @Published var batteryEnabled: Bool {
        didSet { defaults.set(batteryEnabled, forKey: Key.batteryEnabled) }
    }

    @Published var showPublicIP: Bool {
        didSet { defaults.set(showPublicIP, forKey: Key.showPublicIP) }
    }

    /// Application-wide appearance preference (`system` follows macOS dynamically).
    /// Consumers observing `$appearanceMode` must use the published value rather than re-reading this property during `willSet`.
    @Published var appearanceMode: AppAppearanceMode {
        didSet { defaults.set(appearanceMode.rawValue, forKey: Key.appearanceMode) }
    }

    @Published var launchAtLogin: Bool {
        didSet { defaults.set(launchAtLogin, forKey: Key.launchAtLogin) }
    }

    /// Number of process rows collected per ranking, clamped to `5...20` on load and write.
    @NormalizedPublished var processTopN: Int

    @Published var diskCapacityCadence: DiskCapacityCadence {
        didSet {
            defaults.set(
                diskCapacityCadence.rawValue,
                forKey: Key.diskCapacityCadence
            )
        }
    }

    /// 单一菜单项的显示模式。缺失/未知持久值回退 compact；模式仅改变菜单槽需求，
    /// 不改变面板导航或 Overview 的健康信号所有权。
    @Published var menuBarDisplayMode: MenuBarDisplayMode {
        didSet { defaults.set(menuBarDisplayMode.rawValue, forKey: Key.menuBarDisplayMode) }
    }

    /// 最多三个有序、不重复的指标槽；默认 CPU、Disk、Network。发布消费者必须
    /// 使用 publisher 提供的新值，不能在 willSet 期间重读该属性。
    @NormalizedPublished var menuBarSlots: [MenuBarStatusSlot]

    /// 标准 BLE 电量发现的用户 opt-in，默认 false。该值不是扫描许可：只有
    /// accessoryPower demand 存活时才允许创建 central，关闭后必须停止并断开。
    @Published var standardBLEBatteryEnabled: Bool {
        didSet { defaults.set(standardBLEBatteryEnabled, forKey: Key.standardBLEBatteryEnabled) }
    }

    /// 已信任 iPhone / iPad（USB 与 Finder 同 Wi-Fi）电量读取的用户 opt-in，默认 false。
    /// 仅在 accessoryPower demand 存活时软加载 MobileDevice.framework，关闭后立即停止监听。
    @Published var pairedAppleDeviceBatteryEnabled: Bool {
        didSet { defaults.set(pairedAppleDeviceBatteryEnabled, forKey: Key.pairedAppleDeviceBatteryEnabled) }
    }

    /// Explicit opt-in controlling read-only local Claude OAuth credential reads and Anthropic usage queries (defaults to `false`).
    /// Consumers observing `$claudeUsageEnabled` must consume the published value directly rather than re-reading this property during `willSet`.
    @Published var claudeUsageEnabled: Bool {
        didSet {
            defaults.set(claudeUsageEnabled, forKey: Key.claudeUsageEnabled)
            guard applyingAIUsageSyncTarget != .claude else { return }
            enqueueAIUsageSync(.fromProviders)
        }
    }

    /// Explicit opt-in controlling read-only local Codex CLI OAuth credential reads and ChatGPT usage queries (defaults to `false`).
    /// Consumers observing `$codexUsageEnabled` must consume the published value directly rather than re-reading this property during `willSet`.
    @Published var codexUsageEnabled: Bool {
        didSet {
            defaults.set(codexUsageEnabled, forKey: Key.codexUsageEnabled)
            persistMigratedClaudeFlagIfNeeded()
            guard applyingAIUsageSyncTarget != .codex else { return }
            enqueueAIUsageSync(.fromProviders)
        }
    }

    /// Explicit opt-in controlling Antigravity subscription quota queries via `CodexBarCore` (defaults to `false`).
    /// Consumers observing `$antigravityUsageEnabled` must consume the published value directly rather than re-reading this property during `willSet`.
    @Published var antigravityUsageEnabled: Bool {
        didSet {
            defaults.set(antigravityUsageEnabled, forKey: Key.antigravityUsageEnabled)
            persistMigratedClaudeFlagIfNeeded()
            guard applyingAIUsageSyncTarget != .antigravity else { return }
            enqueueAIUsageSync(.fromProviders)
        }
    }

    /// Aggregate opt-in indicating whether any AI subscription provider is enabled, kept synchronized with per-provider flags (defaults to `false`).
    /// Consumers observing `$aiUsageEnabled` must consume the published value directly rather than re-reading this property during `willSet`.
    @Published var aiUsageEnabled: Bool {
        didSet {
            defaults.set(aiUsageEnabled, forKey: Key.aiUsageEnabled)
            guard applyingAIUsageSyncTarget != .aggregate else { return }
            enqueueAIUsageSync(.fromAggregate(aiUsageEnabled))
        }
    }

    /// Percentage convention (`remaining` vs `used`) for AI quota bars, Overview row, and menu bar slot (defaults to `.remaining`).
    /// Consumers observing `$aiQuotaDisplayStyle` must consume the published value directly.
    @Published var aiQuotaDisplayStyle: AIQuotaDisplayStyle {
        didSet { defaults.set(aiQuotaDisplayStyle.rawValue, forKey: Key.aiQuotaDisplayStyle) }
    }

    /// 各 AI 服务商用户手动固定到 Overview 与菜单栏的配额窗口 ID 映射（空字典表示遵循各服务商默认主窗口）。
    /// Consumers observing `$aiPinnedWindowIDs` must consume the published value directly.
    @Published var aiPinnedWindowIDs: [AIUsageProviderID: String] {
        didSet {
            let encoded = Dictionary(
                uniqueKeysWithValues: aiPinnedWindowIDs.compactMap { key, value -> (String, String)? in
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    return (key.rawValue, trimmed)
                }
            )
            if encoded.isEmpty {
                defaults.removeObject(forKey: Key.aiPinnedWindowIDs)
            } else {
                defaults.set(encoded, forKey: Key.aiPinnedWindowIDs)
            }
        }
    }

    /// Controls visibility of the AI destination tab in `BottomNavigation` (defaults to `true`); does not enable network fetches on its own.
    @Published var aiUsageSectionVisible: Bool {
        didSet { defaults.set(aiUsageSectionVisible, forKey: Key.aiUsageSectionVisible) }
    }

    /// Background scheduled refresh cadence for enabled AI quota providers (`fiveMinutes` by default; `.off` refreshes once on panel open).
    @NormalizedPublished var aiUsageRefreshInterval: ScheduledRefreshInterval

    /// Scheduled refresh cadence for opt-in Public IP lookups (`tenMinutes` by default; `.off` refreshes once on Network panel open).
    @NormalizedPublished var publicIPRefreshInterval: ScheduledRefreshInterval

    /// Optional low-frequency background refresh cadence for internal battery telemetry (`.off` by default).
    @NormalizedPublished var batteryBackgroundRefreshInterval: ScheduledRefreshInterval

    /// Optional low-frequency background refresh cadence for GPU telemetry (`.off` by default).
    @NormalizedPublished var gpuBackgroundRefreshInterval: ScheduledRefreshInterval

    /// Lightweight background attribution cadence for recent CPU top apps (`.thirtySeconds` by default).
    @NormalizedPublished var cpuAttributionInterval: ScheduledRefreshInterval

    /// Lightweight background IOKit sampling cadence for physical disk activity history (`.oneMinute` by default; excludes process attribution).
    @NormalizedPublished var diskActivityBackgroundInterval: ScheduledRefreshInterval

    /// User-configured permanent whitelist paths skipped by Disk Cleanup scans (`Clean` and `Purge`).
    @NormalizedPublished var diskCleanupWhitelistPaths: [String]

    /// User-authorized developer workspace root folders scanned by Disk Cleanup `Purge` mode.
    @NormalizedPublished var diskCleanupWorkspaceRoots: [String]

    /// 允许测试使用隔离的 UserDefaults suite；XCTest 宿主默认隔离，生产单例使用 standard。
    init(defaults: UserDefaults = Settings.makeDefaultStore()) {
        self.defaults = defaults
        self.menuBarDisplayMode = .validated(defaults.string(forKey: Key.menuBarDisplayMode))
        let initialSlots = MenuBarStatusSlot.validated(defaults.stringArray(forKey: Key.menuBarSlots))
        self._menuBarSlots = NormalizedPublished(wrappedValue: initialSlots) {
            MenuBarStatusSlot.validated($0.map(\.rawValue))
        }
        self.standardBLEBatteryEnabled = defaults.bool(forKey: Key.standardBLEBatteryEnabled)
        self.pairedAppleDeviceBatteryEnabled = defaults.bool(forKey: Key.pairedAppleDeviceBatteryEnabled)
        let storedLegacyAIUsage = defaults.object(forKey: Key.aiUsageEnabled) as? Bool
        let storedClaude = defaults.object(forKey: Key.claudeUsageEnabled) as? Bool
        let storedCodex = defaults.object(forKey: Key.codexUsageEnabled) as? Bool
        let storedAntigravity = defaults.object(forKey: Key.antigravityUsageEnabled) as? Bool

        let hasAnyPerProviderKey = storedClaude != nil || storedCodex != nil || storedAntigravity != nil

        let resolvedClaude: Bool
        let resolvedCodex: Bool
        let resolvedAntigravity: Bool

        if hasAnyPerProviderKey {
            resolvedClaude = storedClaude ?? false
            resolvedCodex = storedCodex ?? false
            resolvedAntigravity = storedAntigravity ?? false
        } else if let storedLegacyAIUsage {
            // Migrate legacy single-provider `aiUsage.enabled` exclusively to Claude without
            // mutating `UserDefaults` during `init`; persisted once any provider toggle is modified.
            resolvedClaude = storedLegacyAIUsage
            resolvedCodex = false
            resolvedAntigravity = false
        } else {
            resolvedClaude = false
            resolvedCodex = false
            resolvedAntigravity = false
        }
        let resolvedAnyAIUsage = resolvedClaude || resolvedCodex || resolvedAntigravity

        self.claudeUsageEnabled = resolvedClaude
        self.codexUsageEnabled = resolvedCodex
        self.antigravityUsageEnabled = resolvedAntigravity
        self.aiUsageEnabled = resolvedAnyAIUsage
        self.aiQuotaDisplayStyle = .validated(defaults.string(forKey: Key.aiQuotaDisplayStyle))
        self.aiPinnedWindowIDs = Self.validatedPinnedAIWindowIDs(
            defaults.dictionary(forKey: Key.aiPinnedWindowIDs)
        )
        self.aiUsageSectionVisible = (defaults.object(forKey: Key.aiUsageSectionVisible) as? Bool) ?? true
        let initialInterval = SamplingPolicy.liveInterval(
            (defaults.object(forKey: Key.updateInterval) as? Double) ?? 2.0
        )
        self._updateInterval = NormalizedPublished(wrappedValue: initialInterval) {
            SamplingPolicy.liveInterval($0)
        }
        self.cpuEnabled = (defaults.object(forKey: Key.cpuEnabled) as? Bool) ?? true
        self.memoryEnabled = (defaults.object(forKey: Key.memoryEnabled) as? Bool) ?? true
        self.diskEnabled = (defaults.object(forKey: Key.diskEnabled) as? Bool) ?? true
        self.networkEnabled = (defaults.object(forKey: Key.networkEnabled) as? Bool) ?? true
        self.gpuEnabled = (defaults.object(forKey: Key.gpuEnabled) as? Bool) ?? true
        self.batteryEnabled = (defaults.object(forKey: Key.batteryEnabled) as? Bool) ?? true
        self.showPublicIP = (defaults.object(forKey: Key.showPublicIP) as? Bool) ?? false
        self.appearanceMode = .validated(defaults.string(forKey: Key.appearanceMode))
        self.launchAtLogin = (defaults.object(forKey: Key.launchAtLogin) as? Bool) ?? false
        let initialTopN = Self.validatedProcessTopN(
            (defaults.object(forKey: Key.processTopN) as? Int) ?? 10
        )
        self._processTopN = NormalizedPublished(wrappedValue: initialTopN) {
            Self.validatedProcessTopN($0)
        }
        self.diskCapacityCadence = .validated(
            (defaults.object(forKey: Key.diskCapacityCadence) as? NSNumber)?.doubleValue
        )
        let initialAIUsageRefresh = ScheduledRefreshInterval.validated(
            (defaults.object(forKey: Key.aiUsageRefreshInterval) as? NSNumber)?.doubleValue,
            allowed: Self.aiUsageRefreshIntervals,
            fallback: ScheduledRefreshModule.aiUsage.defaultInterval
        )
        self._aiUsageRefreshInterval = NormalizedPublished(wrappedValue: initialAIUsageRefresh) {
            ScheduledRefreshInterval.validated(
                $0.rawValue,
                allowed: Self.aiUsageRefreshIntervals,
                fallback: ScheduledRefreshModule.aiUsage.defaultInterval
            )
        }
        let initialPublicIPRefresh = ScheduledRefreshInterval.validated(
            (defaults.object(forKey: Key.publicIPRefreshInterval) as? NSNumber)?.doubleValue,
            allowed: Self.publicIPRefreshIntervals,
            fallback: .tenMinutes
        )
        self._publicIPRefreshInterval = NormalizedPublished(wrappedValue: initialPublicIPRefresh) {
            ScheduledRefreshInterval.validated(
                $0.rawValue,
                allowed: Self.publicIPRefreshIntervals,
                fallback: .tenMinutes
            )
        }
        let initialBatteryBackgroundRefresh = ScheduledRefreshInterval.validated(
            (defaults.object(forKey: Key.batteryBackgroundRefreshInterval) as? NSNumber)?.doubleValue,
            allowed: Self.hardwareBackgroundRefreshIntervals,
            fallback: ScheduledRefreshModule.battery.defaultInterval
        )
        self._batteryBackgroundRefreshInterval = NormalizedPublished(wrappedValue: initialBatteryBackgroundRefresh) {
            ScheduledRefreshInterval.validated(
                $0.rawValue,
                allowed: Self.hardwareBackgroundRefreshIntervals,
                fallback: ScheduledRefreshModule.battery.defaultInterval
            )
        }
        let initialGPUBackgroundRefresh = ScheduledRefreshInterval.validated(
            (defaults.object(forKey: Key.gpuBackgroundRefreshInterval) as? NSNumber)?.doubleValue,
            allowed: Self.hardwareBackgroundRefreshIntervals,
            fallback: ScheduledRefreshModule.gpu.defaultInterval
        )
        self._gpuBackgroundRefreshInterval = NormalizedPublished(wrappedValue: initialGPUBackgroundRefresh) {
            ScheduledRefreshInterval.validated(
                $0.rawValue,
                allowed: Self.hardwareBackgroundRefreshIntervals,
                fallback: ScheduledRefreshModule.gpu.defaultInterval
            )
        }
        let initialCPUAttributionInterval = ScheduledRefreshInterval.validated(
            (defaults.object(forKey: Key.cpuAttributionInterval) as? NSNumber)?.doubleValue,
            allowed: Self.cpuAttributionIntervals,
            fallback: ScheduledRefreshModule.cpuAttribution.defaultInterval
        )
        self._cpuAttributionInterval = NormalizedPublished(wrappedValue: initialCPUAttributionInterval) {
            ScheduledRefreshInterval.validated(
                $0.rawValue,
                allowed: Self.cpuAttributionIntervals,
                fallback: ScheduledRefreshModule.cpuAttribution.defaultInterval
            )
        }
        let initialDiskActivityBackgroundInterval = ScheduledRefreshInterval.validated(
            (defaults.object(forKey: Key.diskActivityBackgroundInterval) as? NSNumber)?.doubleValue,
            allowed: Self.diskActivityBackgroundIntervals,
            fallback: ScheduledRefreshModule.diskActivity.defaultInterval
        )
        self._diskActivityBackgroundInterval = NormalizedPublished(wrappedValue: initialDiskActivityBackgroundInterval) {
            ScheduledRefreshInterval.validated(
                $0.rawValue,
                allowed: Self.diskActivityBackgroundIntervals,
                fallback: ScheduledRefreshModule.diskActivity.defaultInterval
            )
        }
        let initialCleanupWhitelist = Self.normalizedCleanupPaths(
            defaults.stringArray(forKey: Key.diskCleanupWhitelistPaths)
        )
        self._diskCleanupWhitelistPaths = NormalizedPublished(wrappedValue: initialCleanupWhitelist) {
            Self.normalizedCleanupPaths($0)
        }
        let initialCleanupWorkspaces = Self.normalizedCleanupPaths(
            defaults.stringArray(forKey: Key.diskCleanupWorkspaceRoots)
        )
        self._diskCleanupWorkspaceRoots = NormalizedPublished(wrappedValue: initialCleanupWorkspaces) {
            Self.normalizedCleanupPaths($0)
        }

        self._updateInterval.onCommit = { defaults.set($0, forKey: Key.updateInterval) }
        self._processTopN.onCommit = { defaults.set($0, forKey: Key.processTopN) }
        self._menuBarSlots.onCommit = { defaults.set($0.map(\.rawValue), forKey: Key.menuBarSlots) }
        self._aiUsageRefreshInterval.onCommit = { defaults.set($0.rawValue, forKey: Key.aiUsageRefreshInterval) }
        self._publicIPRefreshInterval.onCommit = { defaults.set($0.rawValue, forKey: Key.publicIPRefreshInterval) }
        self._batteryBackgroundRefreshInterval.onCommit = { defaults.set($0.rawValue, forKey: Key.batteryBackgroundRefreshInterval) }
        self._gpuBackgroundRefreshInterval.onCommit = { defaults.set($0.rawValue, forKey: Key.gpuBackgroundRefreshInterval) }
        self._cpuAttributionInterval.onCommit = { defaults.set($0.rawValue, forKey: Key.cpuAttributionInterval) }
        self._diskActivityBackgroundInterval.onCommit = { defaults.set($0.rawValue, forKey: Key.diskActivityBackgroundInterval) }
        self._diskCleanupWhitelistPaths.onCommit = { values in
            if values.isEmpty {
                defaults.removeObject(forKey: Key.diskCleanupWhitelistPaths)
            } else {
                defaults.set(values, forKey: Key.diskCleanupWhitelistPaths)
            }
        }
        self._diskCleanupWorkspaceRoots.onCommit = { values in
            if values.isEmpty {
                defaults.removeObject(forKey: Key.diskCleanupWorkspaceRoots)
            } else {
                defaults.set(values, forKey: Key.diskCleanupWorkspaceRoots)
            }
        }
    }

    /// 修改一个槽时交换重复项，保持用户选择的有序三槽，而不是静默丢弃另一槽。
    func setMenuBarSlot(_ slot: MenuBarStatusSlot, at index: Int) {
        guard (0..<3).contains(index) else { return }
        var next = menuBarSlots
        while next.count <= index {
            guard let fallback = MenuBarStatusSlot.allCases.first(where: { !next.contains($0) }) else { break }
            next.append(fallback)
        }
        guard next.indices.contains(index) else { return }
        if let existing = next.firstIndex(of: slot), existing != index {
            next.swapAt(existing, index)
        } else {
            next[index] = slot
        }
        menuBarSlots = next
    }

    /// Returns `true` when any AI subscription quota provider is currently enabled.
    var anyAIUsageEnabled: Bool {
        claudeUsageEnabled || codexUsageEnabled || antigravityUsageEnabled
    }

    /// Returns enabled AI subscription quota provider identifiers in canonical `AIUsageProviderID.allCases` order.
    var enabledAIUsageProviders: [AIUsageProviderID] {
        AIUsageProviderID.allCases.filter { isAIProviderEnabled($0) }
    }

    /// Returns whether quota monitoring is currently enabled for `providerID`.
    func isAIProviderEnabled(_ providerID: AIUsageProviderID) -> Bool {
        switch providerID {
        case .claude:
            return claudeUsageEnabled
        case .codex:
            return codexUsageEnabled
        case .antigravity:
            return antigravityUsageEnabled
        }
    }

    /// Updates the opt-in preference for `providerID` and keeps `aiUsageEnabled` synchronized.
    func setAIProviderEnabled(_ enabled: Bool, for providerID: AIUsageProviderID) {
        switch providerID {
        case .claude:
            claudeUsageEnabled = enabled
        case .codex:
            codexUsageEnabled = enabled
        case .antigravity:
            antigravityUsageEnabled = enabled
        }
    }

    /// 返回用户为 `providerID` 固定到 Overview 与菜单栏的配额窗口 ID，未固定返回 `nil`。
    func pinnedAIWindowID(for providerID: AIUsageProviderID) -> String? {
        aiPinnedWindowIDs[providerID]
    }

    /// 设置或清除指定 AI 服务商在 Overview 与菜单栏中的固定展示窗口 ID。
    func setPinnedAIWindowID(_ windowID: String?, for providerID: AIUsageProviderID) {
        var next = aiPinnedWindowIDs
        let trimmed = windowID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            next[providerID] = trimmed
        } else {
            next.removeValue(forKey: providerID)
        }
        guard next != aiPinnedWindowIDs else { return }
        aiPinnedWindowIDs = next
    }

    /// 将全部偏好设置一键恢复为出厂默认值（不删除本地历史归档）；先关闭所有 opt-in 隐私开关并重置槽位再恢复显示模式，避免瞬态触发外设/AI 采样。
    func resetToDefaults(syncLaunchAtLogin: Bool = !AppDelegate.isRunningUnderXCTest) {
        // 1. 先关闭全部 opt-in 隐私与 AI 开关，防止后续恢复菜单栏槽位/模式期间瞬态拉起蓝牙、MobileDevice 或 AI 轮询。
        if standardBLEBatteryEnabled { standardBLEBatteryEnabled = false }
        if pairedAppleDeviceBatteryEnabled { pairedAppleDeviceBatteryEnabled = false }
        if showPublicIP { showPublicIP = false }
        if !aiPinnedWindowIDs.isEmpty { aiPinnedWindowIDs = [:] }
        if aiUsageEnabled || claudeUsageEnabled || codexUsageEnabled || antigravityUsageEnabled {
            aiUsageEnabled = false
        }
        if aiQuotaDisplayStyle != .remaining { aiQuotaDisplayStyle = .remaining }

        // 2. 先将 menuBarSlots 恢复为推荐三槽，再恢复 menuBarDisplayMode，避免 `.minimal -> .compact` 瞬间暴露旧的 `.accessoryBattery`/`.aiUsage` 槽位。
        if menuBarSlots != MenuBarStatusSlot.recommended {
            menuBarSlots = MenuBarStatusSlot.recommended
        }
        if menuBarDisplayMode != .compact {
            menuBarDisplayMode = .compact
        }

        // 3. 恢复采样周期、可见页签、进程上限、外观与开机自启（仅写入有差异的字段以避免无谓通知风暴）。
        if updateInterval != 2.0 { updateInterval = 2.0 }
        if !cpuEnabled { cpuEnabled = true }
        if !memoryEnabled { memoryEnabled = true }
        if !diskEnabled { diskEnabled = true }
        if !networkEnabled { networkEnabled = true }
        if !gpuEnabled { gpuEnabled = true }
        if !batteryEnabled { batteryEnabled = true }
        if !aiUsageSectionVisible { aiUsageSectionVisible = true }
        if diskCapacityCadence != .tenMinutes { diskCapacityCadence = .tenMinutes }
        if aiUsageRefreshInterval != ScheduledRefreshModule.aiUsage.defaultInterval {
            aiUsageRefreshInterval = ScheduledRefreshModule.aiUsage.defaultInterval
        }
        if publicIPRefreshInterval != .tenMinutes { publicIPRefreshInterval = .tenMinutes }
        if batteryBackgroundRefreshInterval != ScheduledRefreshModule.battery.defaultInterval {
            batteryBackgroundRefreshInterval = ScheduledRefreshModule.battery.defaultInterval
        }
        if gpuBackgroundRefreshInterval != ScheduledRefreshModule.gpu.defaultInterval {
            gpuBackgroundRefreshInterval = ScheduledRefreshModule.gpu.defaultInterval
        }
        if cpuAttributionInterval != ScheduledRefreshModule.cpuAttribution.defaultInterval {
            cpuAttributionInterval = ScheduledRefreshModule.cpuAttribution.defaultInterval
        }
        if diskActivityBackgroundInterval != ScheduledRefreshModule.diskActivity.defaultInterval {
            diskActivityBackgroundInterval = ScheduledRefreshModule.diskActivity.defaultInterval
        }
        if !diskCleanupWhitelistPaths.isEmpty { diskCleanupWhitelistPaths = [] }
        if !diskCleanupWorkspaceRoots.isEmpty { diskCleanupWorkspaceRoots = [] }
        if processTopN != 10 { processTopN = 10 }
        if appearanceMode != .system { appearanceMode = .system }
        if launchAtLogin { launchAtLogin = false }
        if syncLaunchAtLogin {
            LaunchAtLogin.set(false)
        }
    }

    /// 校验持久化字典中的固定窗口 ID 映射，过滤未知 provider key 与空白窗口 ID。
    private static func validatedPinnedAIWindowIDs(
        _ raw: [String: Any]?
    ) -> [AIUsageProviderID: String] {
        guard let raw else { return [:] }
        var result: [AIUsageProviderID: String] = [:]
        for (rawKey, rawValue) in raw {
            guard let providerID = AIUsageProviderID(rawValue: rawKey),
                  let windowID = rawValue as? String else {
                continue
            }
            let trimmed = windowID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            result[providerID] = trimmed
        }
        return result
    }

    /// Persists an in-memory legacy Claude migration before another provider key creates `hasAnyPerProviderKey` state.
    private func persistMigratedClaudeFlagIfNeeded() {
        if claudeUsageEnabled && defaults.object(forKey: Key.claudeUsageEnabled) == nil {
            defaults.set(true, forKey: Key.claudeUsageEnabled)
        }
    }

    /// Records the latest AI toggle write and reconciles `aiUsageEnabled` with per-provider flags until quiescent,
    /// ensuring re-entrant mutations inside `@Published` `willSet` sinks are never silently dropped.
    private func enqueueAIUsageSync(_ source: AIUsageSyncSource) {
        if isAggregateSyncHalted, case .fromAggregate = source {
            return
        }
        pendingAIUsageSync = source
        guard !isFlushingAIUsageSync else { return }
        isFlushingAIUsageSync = true
        defer {
            isAggregateSyncHalted = false
            applyingAIUsageSyncTarget = nil
            isFlushingAIUsageSync = false
        }

        var iterations = 0
        while let nextSource = pendingAIUsageSync {
            pendingAIUsageSync = nil
            iterations += 1
            if iterations > 16 {
                // Guard against oscillating re-entrant Combine observers: halt aggregate->provider
                // cascades and run up to 4 final reconciliation passes so late per-provider mutations
                // triggered during `$aiUsageEnabled` `willSet` converge with `anyAIUsageEnabled`.
                isAggregateSyncHalted = true
                for _ in 0..<4 {
                    pendingAIUsageSync = nil
                    let anyEnabled = anyAIUsageEnabled
                    if aiUsageEnabled != anyEnabled {
                        applyingAIUsageSyncTarget = .aggregate
                        aiUsageEnabled = anyEnabled
                        applyingAIUsageSyncTarget = nil
                    }
                    if pendingAIUsageSync == nil && aiUsageEnabled == anyAIUsageEnabled {
                        break
                    }
                }
                pendingAIUsageSync = nil
                break
            }

            switch nextSource {
            case .fromProviders:
                let anyEnabled = anyAIUsageEnabled
                if aiUsageEnabled != anyEnabled {
                    applyingAIUsageSyncTarget = .aggregate
                    aiUsageEnabled = anyEnabled
                    applyingAIUsageSyncTarget = nil
                }
            case .fromAggregate(let enabled):
                if enabled {
                    if !anyAIUsageEnabled {
                        applyingAIUsageSyncTarget = .claude
                        claudeUsageEnabled = true
                        applyingAIUsageSyncTarget = nil
                    }
                } else {
                    if claudeUsageEnabled {
                        applyingAIUsageSyncTarget = .claude
                        claudeUsageEnabled = false
                        applyingAIUsageSyncTarget = nil
                    }
                    if codexUsageEnabled {
                        applyingAIUsageSyncTarget = .codex
                        codexUsageEnabled = false
                        applyingAIUsageSyncTarget = nil
                    }
                    if antigravityUsageEnabled {
                        applyingAIUsageSyncTarget = .antigravity
                        antigravityUsageEnabled = false
                        applyingAIUsageSyncTarget = nil
                    }
                }
            }
        }

        // Ensure UserDefaults reflects final in-memory state after any re-entrant `willSet` mutations.
        defaults.set(claudeUsageEnabled, forKey: Key.claudeUsageEnabled)
        defaults.set(codexUsageEnabled, forKey: Key.codexUsageEnabled)
        defaults.set(antigravityUsageEnabled, forKey: Key.antigravityUsageEnabled)
        defaults.set(aiUsageEnabled, forKey: Key.aiUsageEnabled)
    }

}
