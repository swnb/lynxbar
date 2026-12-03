import Combine
import Foundation

@MainActor
final class BatteryViewModel: ObservableObject, DualRateDemandModule, ScheduledWakeRefreshable {
    static let allowedRanges: [HistoryRange] = [.hour, .fiveHours, .day]

    @Published private(set) var snapshot = BatterySnapshot()
    /// 最近一次数值采样提交的来源时间（UTC Date）；nil 为尚未采样。
    /// 仅真实采样路径更新，未知快照也提交以隐藏旧值。历史、范围、压力或
    /// 展示元数据的发布不能延长 freshness；写入前必须先安装对应 snapshot。
    @Published private(set) var lastNumericSampleAt: Date?
    /// 指示内置电池采样循环当前是否活跃（实时档或后台定时档），供底部导航栏等辅助指示判断快照是否为实时观测。
    @Published private(set) var isSampling = false
    /// 指示至少已通过轮询或系统电源变更事件观测到一次真实电源状态（用于零轮询驱动底部导航充电闪电图标）。
    @Published private(set) var hasObservedPowerState = false
    @Published private(set) var selectedRange: HistoryRange = .fiveHours
    @Published private(set) var historyResult = MetricHistoryResult.empty(.fiveHours)
    /// 当前生效的采样档位（`.stopped` / `.scheduled` / `.live`）。
    private(set) var samplingMode: SamplingMode = .stopped

    /// 计算窗口内首尾有效电量点的净变化（如 `-0.14` 表示掉电 14%）；样本不足 2 点或跨度小于 60 秒时返回 `nil`。
    nonisolated static func chargeDelta(in result: MetricHistoryResult) -> Double? {
        let validPoints = result.points.filter {
            $0.value.isFinite && (0...1).contains($0.value)
        }
        guard let first = validPoints.first,
              let last = validPoints.last,
              validPoints.count >= 2,
              last.timestamp.timeIntervalSince(first.timestamp) >= 60 else {
            return nil
        }
        return last.value - first.value
    }

    private let settings: Settings
    private let historyStore: MetricHistoryStore
    private let sampler: @Sendable () async -> BatterySnapshot
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private var task: Task<Void, Never>?
    private var notificationRefreshTask: Task<Void, Never>?
    private var powerNotificationMonitor: PowerSourceNotificationMonitor?
    private var backgroundRefreshInterval: ScheduledRefreshInterval
    private var backgroundRefreshObservation: AnyCancellable?
    private var samplingGeneration: UInt64 = 0
    /// 仅由选窗切换或状态清空递增的代次，防止并发历史查询乱序回写覆盖最新状态。
    private var rangeSelectionGeneration: UInt64 = 0
    /// 单调递增查询序号（独立于系统墙钟，抵御 NTP 回拨与 `selectRange`/`apply` 乱序互踩）。
    private var latestQuerySequence: UInt64 = 0
    /// 当前窗口最近一次已提交的查询序号。
    private var lastCommittedQuerySequence: UInt64 = 0
    /// 串行链接异步历史写入/查询任务，保证持久化归档严格按采样提交顺序写入。
    private var pendingHistoryTask: Task<Void, Never>?

    /// 初始化内置电池视图模型，支持前台实时采样、可选低频后台定时更新与零额外轮询的 `.batteryLevel` 持久化历史。
    init(
        settings: Settings,
        historyStore: MetricHistoryStore = .shared,
        sampler: (@Sendable () async -> BatterySnapshot)? = nil,
        sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        now: (@Sendable () -> Date)? = nil
    ) {
        self.settings = settings
        self.historyStore = historyStore
        self.sampler = sampler ?? {
            await Task.detached { BatteryProvider.sample() }.value
        }
        self.sleeper = sleeper ?? { interval in
            try await Task.sleep(for: .seconds(interval))
        }
        self.now = now ?? { Date() }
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

    /// 响应用户在 Settings 中清空本地历史，取消未落盘的排队写入并立即重置当前电量趋势曲线。
    func clearHistoryState() {
        pendingHistoryTask?.cancel()
        pendingHistoryTask = nil
        rangeSelectionGeneration &+= 1
        latestQuerySequence &+= 1
        lastCommittedQuerySequence = latestQuerySequence
        historyResult = .empty(selectedRange)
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

    /// 系统唤醒后若处于后台定时档且距上次采样已超时，则立即补采一次并重新按周期等待；若仅启用了零轮询电源通知监听，也补读一次即时电源状态以防休眠期间遗漏低电事件。
    func refreshAfterSystemWakeIfDue() {
        if samplingMode == .stopped, powerNotificationMonitor != nil {
            refreshPowerStatusFromNotification()
            return
        }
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

    /// 切换内置电池电量趋势时间窗口（`1h / 5h / 1d`），按单调查询序号与选窗代次防止乱序回写。
    func selectRange(_ range: HistoryRange) {
        guard Self.allowedRanges.contains(range) else { return }
        selectedRange = range
        rangeSelectionGeneration &+= 1
        latestQuerySequence &+= 1
        let selectionGen = rangeSelectionGeneration
        let querySeq = latestQuerySequence
        lastCommittedQuerySequence = 0
        let queryNow = now()

        let previousTask = pendingHistoryTask
        pendingHistoryTask = Task { [weak self] in
            await previousTask?.value
            guard let self else { return }
            let queried = await self.historyStore.query(
                .batteryLevel,
                range: range,
                now: queryNow
            )
            guard self.rangeSelectionGeneration == selectionGen,
                  self.selectedRange == range,
                  querySeq >= self.lastCommittedQuerySequence else {
                return
            }
            self.lastCommittedQuerySequence = querySeq
            self.historyResult = queried
        }
    }

    /// 安装最新 `BatterySnapshot` 并提交观测时间戳；若存在有效内置电池电量则串行异步写入 `.batteryLevel` 持久化历史并刷新趋势窗口。
    func apply(_ next: BatterySnapshot, at timestamp: Date) {
        snapshot = next
        lastNumericSampleAt = timestamp
        hasObservedPowerState = true

        guard next.availability == .available else {
            rangeSelectionGeneration &+= 1
            lastCommittedQuerySequence = 0
            historyResult = .empty(selectedRange)
            return
        }

        let validLevel: Double? = next.level.flatMap { value in
            value.isFinite ? min(max(value, 0), 1) : nil
        }
        let range = selectedRange
        let selectionGen = rangeSelectionGeneration
        latestQuerySequence &+= 1
        let querySeq = latestQuerySequence

        let previousTask = pendingHistoryTask
        pendingHistoryTask = Task { [weak self] in
            await previousTask?.value
            guard !Task.isCancelled, let self else { return }
            if let validLevel {
                await self.historyStore.record(.batteryLevel, value: validLevel, at: timestamp)
            }
            guard !Task.isCancelled else { return }
            let queried = await self.historyStore.query(
                .batteryLevel,
                range: range,
                now: timestamp
            )
            guard self.snapshot.availability == .available,
                  self.rangeSelectionGeneration == selectionGen,
                  self.selectedRange == range,
                  querySeq >= self.lastCommittedQuerySequence else {
                return
            }
            self.lastCommittedQuerySequence = querySeq
            self.historyResult = queried
        }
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
