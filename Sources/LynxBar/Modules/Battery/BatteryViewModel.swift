import Combine
import Foundation

@MainActor
final class BatteryViewModel: ObservableObject, DualRateDemandModule, ScheduledWakeRefreshable {
    @Published private(set) var snapshot = BatterySnapshot()
    /// 最近一次数值采样提交的来源时间（UTC Date）；nil 为尚未采样。
    /// 仅真实采样路径更新，未知快照也提交以隐藏旧值。历史、范围、压力或
    /// 展示元数据的发布不能延长 freshness；写入前必须先安装对应 snapshot。
    @Published private(set) var lastNumericSampleAt: Date?
    /// 指示内置电池采样循环当前是否活跃（实时档或后台定时档），供底部导航栏等辅助指示判断快照是否为实时观测。
    @Published private(set) var isSampling = false
    /// 指示至少已通过轮询或系统电源变更事件观测到一次真实电源状态（用于零轮询驱动底部导航充电闪电图标）。
    @Published private(set) var hasObservedPowerState = false
    /// 当前生效的采样档位（`.stopped` / `.scheduled` / `.live`）。
    private(set) var samplingMode: SamplingMode = .stopped

    private let settings: Settings
    private let sampler: @Sendable () async -> BatterySnapshot
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private var task: Task<Void, Never>?
    private var notificationRefreshTask: Task<Void, Never>?
    private var powerNotificationMonitor: PowerSourceNotificationMonitor?
    private var backgroundRefreshInterval: ScheduledRefreshInterval
    private var backgroundRefreshObservation: AnyCancellable?
    private var samplingGeneration: UInt64 = 0

    /// 初始化内置电池视图模型，支持前台实时采样与可选低频后台定时更新。
    init(
        settings: Settings,
        sampler: (@Sendable () async -> BatterySnapshot)? = nil,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.settings = settings
        self.sampler = sampler ?? {
            await Task.detached { BatteryProvider.sample() }.value
        }
        self.sleeper = sleeper
        self.now = now
        self.backgroundRefreshInterval = settings.batteryBackgroundRefreshInterval
        self.backgroundRefreshObservation = settings.$batteryBackgroundRefreshInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.handleBackgroundRefreshIntervalChange(interval)
            }
    }

    /// Starts the demand-driven battery sampling loop in live mode and marks battery telemetry as active.
    func startSampling() {
        setSamplingMode(.live)
    }

    /// Stops the battery sampling loop without clearing the retained snapshot and marks telemetry inactive.
    func stopSampling() {
        setSamplingMode(.stopped)
    }

    /// 切换电池采样档位：前台可见时跑 `liveInterval`，仅后台定时租约存活时降档至用户配置的分钟级周期。
    func setSamplingMode(_ mode: SamplingMode) {
        guard mode != samplingMode else { return }
        let previousMode = samplingMode
        samplingMode = mode
        isSampling = mode.isActive

        guard mode != .stopped else {
            samplingGeneration &+= 1
            task?.cancel()
            task = nil
            return
        }

        let initialWait: TimeInterval?
        if mode == .scheduled,
           previousMode == .live,
           let scheduledSeconds = backgroundRefreshInterval.seconds,
           let lastSample = lastNumericSampleAt {
            let elapsed = now().timeIntervalSince(lastSample)
            if elapsed >= 0, elapsed < scheduledSeconds {
                initialWait = max(1, scheduledSeconds - elapsed)
            } else {
                initialWait = nil
            }
        } else {
            initialWait = nil
        }

        scheduleLoop(initialWait: initialWait)
    }

    /// 系统唤醒后若处于后台定时档且距上次采样已超时，则立即补采一次并重新按周期等待。
    func refreshAfterSystemWakeIfDue() {
        guard samplingMode == .scheduled,
              let scheduledSeconds = backgroundRefreshInterval.seconds else {
            return
        }
        if let lastSample = lastNumericSampleAt {
            let elapsed = now().timeIntervalSince(lastSample)
            if elapsed >= 0, elapsed < scheduledSeconds {
                return
            }
        }
        scheduleLoop(initialWait: nil)
    }

    /// Installs a sampled `BatterySnapshot` and publishes its real observation timestamp.
    func apply(_ next: BatterySnapshot, at timestamp: Date) {
        snapshot = next
        lastNumericSampleAt = timestamp
        hasObservedPowerState = true
    }

    /// 注册零轮询 `IOPSNotificationCreateRunLoopSource` 系统电源变化监听，并读取一次初始电源态。
    func startPowerSourceNotifications() {
        guard powerNotificationMonitor == nil else { return }
        let monitor = PowerSourceNotificationMonitor()
        monitor.start { [weak self] in
            self?.refreshPowerStatusFromNotification()
        }
        powerNotificationMonitor = monitor
        refreshPowerStatusFromNotification()
    }

    /// 停止零轮询电源事件监听并取消在途的单次通知刷新任务。
    func stopPowerSourceNotifications() {
        powerNotificationMonitor?.stop()
        powerNotificationMonitor = nil
        notificationRefreshTask?.cancel()
        notificationRefreshTask = nil
    }

    /// 响应系统电源变更通知，触发单次异步快照读取以同步底部充电状态（不启动定时轮询，不改变 `samplingMode`）。
    func refreshPowerStatusFromNotification() {
        notificationRefreshTask?.cancel()
        notificationRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let sampled = await self.sampler()
            guard !Task.isCancelled else { return }
            self.apply(sampled, at: self.now())
        }
    }

    /// 当用户在设置中调整电池后台定时周期且当前正处于 `.scheduled` 档位时平滑重排等待。
    private func handleBackgroundRefreshIntervalChange(_ interval: ScheduledRefreshInterval) {
        backgroundRefreshInterval = interval
        guard samplingMode == .scheduled else { return }
        guard let scheduledSeconds = interval.seconds else {
            setSamplingMode(.stopped)
            return
        }
        if let lastSample = lastNumericSampleAt {
            let elapsed = now().timeIntervalSince(lastSample)
            if elapsed >= 0, elapsed < scheduledSeconds {
                scheduleLoop(initialWait: max(1, scheduledSeconds - elapsed))
                return
            }
        }
        scheduleLoop(initialWait: nil)
    }

    /// 按当前 `samplingMode` 启动单代次采样循环，并在每次迭代读取对应档位的等待间隔。
    private func scheduleLoop(initialWait: TimeInterval?) {
        samplingGeneration &+= 1
        let generation = samplingGeneration
        task?.cancel()
        task = Task { [weak self] in
            if let initialWait {
                do {
                    try await self?.sleeper(initialWait)
                } catch {
                    return
                }
            }
            while !Task.isCancelled {
                guard let self, self.samplingGeneration == generation else { return }
                let sampled = await self.sampler()
                guard !Task.isCancelled, self.samplingGeneration == generation else { return }
                self.apply(sampled, at: self.now())

                let delay = self.nextSleepInterval()
                do {
                    try await self.sleeper(delay)
                } catch {
                    return
                }
            }
        }
    }

    /// 根据当前采样档位计算下一轮休眠间隔：`.live` 用全局实时间隔，`.scheduled` 用后台定时周期。
    private func nextSleepInterval() -> TimeInterval {
        switch samplingMode {
        case .live:
            return SamplingPolicy.liveInterval(settings.updateInterval)
        case .scheduled:
            return backgroundRefreshInterval.seconds
                ?? SamplingPolicy.liveInterval(settings.updateInterval)
        case .stopped:
            return SamplingPolicy.liveInterval(settings.updateInterval)
        }
    }
}
