import AppKit
import Combine
import Foundation

/// 统一的分钟/小时级定时更新间隔枚举，用于 AI 额度、公网 IP 及可选硬件模块的后台低频刷新。
enum ScheduledRefreshInterval: TimeInterval, CaseIterable, Identifiable, Sendable {
    case off = 0
    case thirtySeconds = 30
    case oneMinute = 60
    case fiveMinutes = 300
    case tenMinutes = 600
    case fifteenMinutes = 900
    case thirtyMinutes = 1_800
    case oneHour = 3_600
    case sixHours = 21_600

    /// 稳定的 `Identifiable` 标识，对应持久化秒数。
    var id: TimeInterval { rawValue }

    /// 指示是否开启了后台周期性定时更新（`.off` 为仅打开时刷新或关闭后台定时）。
    var isEnabled: Bool { self != .off }

    /// 开启定时更新时返回周期秒数，`.off` 返回 `nil`。
    var seconds: TimeInterval? { isEnabled ? rawValue : nil }

    /// 紧凑的选项文案本地化键（`.off` 映射为 `"Off"`，适用于硬件可选后台更新）。
    var shortLabelKey: String {
        switch self {
        case .off: return "Off"
        case .thirtySeconds: return "30 sec"
        case .oneMinute: return "1 min"
        case .fiveMinutes: return "5 min"
        case .tenMinutes: return "10 min"
        case .fifteenMinutes: return "15 min"
        case .thirtyMinutes: return "30 min"
        case .oneHour: return "1 hour"
        case .sixHours: return "6 hours"
        }
    }

    /// 面向「关闭后台定时但打开页面时刷新一次」语义的紧凑本地化键（如 AI 额度与公网 IP）。
    var onOpenShortLabelKey: String {
        self == .off ? "On open" : shortLabelKey
    }

    /// 完整调度周期描述的本地化键，用于 Tooltip 与辅助功能语义。
    var scheduleLabelKey: String {
        switch self {
        case .off: return "Refresh on open"
        case .thirtySeconds: return "Every 30 seconds"
        case .oneMinute: return "Every 1 minute"
        case .fiveMinutes: return "Every 5 minutes"
        case .tenMinutes: return "Every 10 minutes"
        case .fifteenMinutes: return "Every 15 minutes"
        case .thirtyMinutes: return "Every 30 minutes"
        case .oneHour: return "Every 1 hour"
        case .sixHours: return "Every 6 hours"
        }
    }

    /// 校验持久化或调用方传入的间隔值；若不在 `allowed` 范围内则安全回落至 `fallback`。
    static func validated(
        _ rawValue: TimeInterval?,
        allowed: [Self],
        fallback: Self
    ) -> Self {
        guard let rawValue,
              let resolved = Self(rawValue: rawValue),
              allowed.contains(resolved) else {
            return fallback
        }
        return resolved
    }
}

/// 支持由 `ScheduledRefreshCoordinator` 统一持有后台 `.scheduledRefresh` 租约的模块注册表。
///
/// 新增支持后台定时更新的独立模块时，在此声明对应 `MonitoringModule`、允许的周期档位与默认值。
enum ScheduledRefreshModule: String, CaseIterable, Identifiable, Sendable {
    case aiUsage
    case battery
    case gpu
    /// 面板关闭后的轻量级后台进程 CPU 归因采样，用于支撑 CPU 近期大头应用分布。
    case cpuAttribution
    /// 面板关闭后的轻量级物理磁盘 IOKit 读写统计采样（不含进程归因），用于支撑读写活动 1h / 5h / 1d 区间统计。
    case diskActivity

    /// 稳定的 `Identifiable` 标识。
    var id: Self { self }

    /// 映射到 `MonitoringDemandCoordinator` 的底层采样模块。
    var monitoringModule: MonitoringModule {
        switch self {
        case .aiUsage: return .aiUsage
        case .battery: return .battery
        case .gpu: return .gpu
        case .cpuAttribution: return .process
        case .diskActivity: return .diskActivity
        }
    }

    /// 该模块允许用户选择的后台定时更新档位。
    var allowedIntervals: [ScheduledRefreshInterval] {
        switch self {
        case .aiUsage:
            return [.off, .oneMinute, .fiveMinutes, .fifteenMinutes, .thirtyMinutes, .oneHour]
        case .battery, .gpu:
            return [.off, .oneMinute, .fiveMinutes, .fifteenMinutes, .thirtyMinutes]
        case .cpuAttribution, .diskActivity:
            return [.off, .thirtySeconds, .oneMinute, .fiveMinutes]
        }
    }

    /// 该模块的默认后台定时更新档位。
    var defaultInterval: ScheduledRefreshInterval {
        switch self {
        case .aiUsage: return .fiveMinutes
        case .battery, .gpu: return .off
        case .cpuAttribution: return .thirtySeconds
        case .diskActivity: return .oneMinute
        }
    }
}

/// 定时更新模块在系统休眠唤醒后的补采协议。
@MainActor
protocol ScheduledWakeRefreshable: AnyObject {
    /// 当模块已开启定时更新且距上次成功更新已超过设定周期时，触发一次单飞补采。
    func refreshAfterSystemWakeIfDue()
}

/// 统一后台定时更新协调器。
///
/// 作为长生命周期的 `MonitoringDemandOwner`，监听 `Settings` 中各模块的定时周期与隐私开关，
/// 在应用运行期间为已开启后台定时更新的模块持有 `.scheduledRefresh` demand token，
/// 确保隐藏面板或切换 Tab 时不中断在途请求与周期轮询；并在 macOS 唤醒后触发带缓冲的到期补采。
@MainActor
final class ScheduledRefreshCoordinator: MonitoringDemandOwner {
    /// 系统唤醒后默认等待网络/驱动恢复的缓冲时长。
    static let defaultWakeSettleDelay: TimeInterval = 4

    /// 同步镜像来自 Combine 的最新设置值，避免在 `@Published` `willSet` 回调内读到旧属性。
    private struct SettingsMirror {
        var claudeEnabled: Bool
        var codexEnabled: Bool
        var antigravityEnabled: Bool
        var aiUsageInterval: ScheduledRefreshInterval
        var batteryInterval: ScheduledRefreshInterval
        var gpuInterval: ScheduledRefreshInterval
        var cpuAttributionInterval: ScheduledRefreshInterval
        var diskActivityInterval: ScheduledRefreshInterval

        var anyAIUsageEnabled: Bool {
            claudeEnabled || codexEnabled || antigravityEnabled
        }
    }

    /// 弱引用包装，防止协调器反向强持有各个 ViewModel。
    private struct WeakWakeRefreshable {
        weak var value: (any ScheduledWakeRefreshable)?
    }

    private let demandCoordinator: MonitoringDemandCoordinator
    private let settings: Settings
    private let wakeNotificationCenter: NotificationCenter
    private let wakeSettleDelay: TimeInterval
    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    private var mirror: SettingsMirror
    private var tokens: [ScheduledRefreshModule: DemandToken] = [:]
    private var wakeRefreshables: [WeakWakeRefreshable] = []
    private var wakeCancellable: AnyCancellable?
    private var wakeTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var isStarted = false
    private var isInvalidated = false

    /// 创建后台定时更新协调器，订阅设置变更并在 `start()` 后签发 `.scheduledRefresh` 租约。
    init(
        settings: Settings,
        demandCoordinator: MonitoringDemandCoordinator,
        wakeRefreshables: [any ScheduledWakeRefreshable] = [],
        wakeNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        wakeSettleDelay: TimeInterval = ScheduledRefreshCoordinator.defaultWakeSettleDelay,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        }
    ) {
        self.settings = settings
        self.demandCoordinator = demandCoordinator
        self.wakeRefreshables = wakeRefreshables.map(WeakWakeRefreshable.init)
        self.wakeNotificationCenter = wakeNotificationCenter
        self.wakeSettleDelay = max(0, wakeSettleDelay)
        self.sleeper = sleeper
        self.mirror = SettingsMirror(
            claudeEnabled: settings.claudeUsageEnabled,
            codexEnabled: settings.codexUsageEnabled,
            antigravityEnabled: settings.antigravityUsageEnabled,
            aiUsageInterval: settings.aiUsageRefreshInterval,
            batteryInterval: settings.batteryBackgroundRefreshInterval,
            gpuInterval: settings.gpuBackgroundRefreshInterval,
            cpuAttributionInterval: settings.cpuAttributionInterval,
            diskActivityInterval: settings.diskActivityBackgroundInterval
        )
        subscribeToSettings()
    }

    /// 析构时取消挂起中的唤醒补采任务（Combine 订阅会随属性释放自动注销监听）。
    deinit {
        wakeTask?.cancel()
    }

    /// 启动后台定时租约管理与系统唤醒监听（幂等；须在历史归档加载完成后由宿主调用）。
    func start() {
        guard !isInvalidated, !isStarted else { return }
        isStarted = true
        installWakeObserver()
        reconcileLeases()
    }

    /// 停止并释放所有后台定时租约、唤醒观察者与 Combine 订阅。
    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        isStarted = false
        wakeTask?.cancel()
        wakeTask = nil
        wakeCancellable = nil
        tokens.values.forEach { $0.cancel() }
        tokens.removeAll()
        cancellables.removeAll()
    }

    /// 返回指定模块当前是否正持有后台 `.scheduledRefresh` 租约（供测试与诊断使用）。
    func isLeaseActive(for module: ScheduledRefreshModule) -> Bool {
        tokens[module] != nil
    }

    /// 响应系统唤醒事件：取消旧的唤醒补采任务，等待短暂网络恢复缓冲后通知各模块按需补采。
    func handleSystemWake() {
        guard isStarted, !isInvalidated else { return }
        wakeTask?.cancel()
        let delay = wakeSettleDelay
        let sleeper = self.sleeper
        wakeTask = Task { @MainActor [weak self] in
            if delay > 0 {
                do {
                    try await sleeper(delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self, self.isStarted, !self.isInvalidated else {
                return
            }
            self.wakeRefreshables.removeAll { $0.value == nil }
            for entry in self.wakeRefreshables {
                entry.value?.refreshAfterSystemWakeIfDue()
            }
        }
    }

    /// 注册 `NSWorkspace.didWakeNotification` 监听以在休眠唤醒后平滑触发补采。
    private func installWakeObserver() {
        guard wakeCancellable == nil else { return }
        wakeCancellable = wakeNotificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemWake()
                }
            }
    }

    /// 订阅所有与后台定时更新相关的开关与周期设置，并同步维护本地镜像。
    private func subscribeToSettings() {
        settings.$claudeUsageEnabled
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] enabled in
                self?.mirror.claudeEnabled = enabled
                self?.reconcileLeases()
            }
            .store(in: &cancellables)

        settings.$codexUsageEnabled
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] enabled in
                self?.mirror.codexEnabled = enabled
                self?.reconcileLeases()
            }
            .store(in: &cancellables)

        settings.$antigravityUsageEnabled
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] enabled in
                self?.mirror.antigravityEnabled = enabled
                self?.reconcileLeases()
            }
            .store(in: &cancellables)

        settings.$aiUsageRefreshInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.mirror.aiUsageInterval = interval
                self?.reconcileLeases()
            }
            .store(in: &cancellables)

        settings.$batteryBackgroundRefreshInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.mirror.batteryInterval = interval
                self?.reconcileLeases()
            }
            .store(in: &cancellables)

        settings.$gpuBackgroundRefreshInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.mirror.gpuInterval = interval
                self?.reconcileLeases()
            }
            .store(in: &cancellables)

        settings.$cpuAttributionInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.mirror.cpuAttributionInterval = interval
                self?.reconcileLeases()
            }
            .store(in: &cancellables)

        settings.$diskActivityBackgroundInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.mirror.diskActivityInterval = interval
                self?.reconcileLeases()
            }
            .store(in: &cancellables)
    }

    /// 根据当前设置镜像对所有注册模块逐一对齐 `.scheduledRefresh` 租约（只增删变更项，不抖动既有租约）。
    private func reconcileLeases() {
        guard isStarted, !isInvalidated else { return }
        for module in ScheduledRefreshModule.allCases {
            let shouldHold = shouldHoldBackgroundLease(for: module)
            if shouldHold, tokens[module] == nil {
                tokens[module] = demandCoordinator.acquire(
                    module: module.monitoringModule,
                    reason: .scheduledRefresh,
                    owner: self
                )
            } else if !shouldHold, let existing = tokens.removeValue(forKey: module) {
                existing.cancel()
            }
        }
    }

    /// 判断 `module` 在当前隐私开关与周期配置下是否应持有后台定时更新租约。
    private func shouldHoldBackgroundLease(for module: ScheduledRefreshModule) -> Bool {
        switch module {
        case .aiUsage:
            return mirror.anyAIUsageEnabled && mirror.aiUsageInterval.isEnabled
        case .battery:
            return mirror.batteryInterval.isEnabled
        case .gpu:
            return mirror.gpuInterval.isEnabled
        case .cpuAttribution:
            return mirror.cpuAttributionInterval.isEnabled
        case .diskActivity:
            return mirror.diskActivityInterval.isEnabled
        }
    }
}
