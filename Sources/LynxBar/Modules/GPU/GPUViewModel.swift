import Combine
import Foundation

@MainActor
final class GPUViewModel: ObservableObject, DualRateDemandModule, ScheduledWakeRefreshable {
    static let allowedRanges: [HistoryRange] = [.minute, .hour, .fiveHours, .day]

    @Published private(set) var snapshot = GPUSnapshot()
    /// 最近一次数值采样提交的来源时间（UTC Date）；nil 为尚未采样。
    /// 仅真实采样路径更新，未知快照也提交以隐藏旧值。历史、范围、压力或
    /// 展示元数据的发布不能延长 freshness；写入前必须先安装对应 snapshot。
    @Published private(set) var lastNumericSampleAt: Date?
    @Published private(set) var selectedRange: HistoryRange = .minute
    @Published private(set) var historyResult = MetricHistoryResult.empty(.minute)
    /// 当前生效的采样档位（`.stopped` / `.scheduled` / `.live`）。
    private(set) var samplingMode: SamplingMode = .stopped

    var history: [Double] { historyResult.points.map(\.value) }

    /// 计算选定时间窗内 GPU 利用率的有效峰值（`0...1`）；无有效有限非负样本时返回 `nil`。
    nonisolated static func peakUsage(in result: MetricHistoryResult) -> Double? {
        result.points.lazy.map(\.value).filter { $0.isFinite && $0 >= 0 }.max()
    }

    private let settings: Settings
    private let historyStore: MetricHistoryStore
    private let sampler: @Sendable () async -> GPUSnapshot
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private var recentSamples = RecentSampleWindow()
    private var task: Task<Void, Never>?
    private var backgroundRefreshInterval: ScheduledRefreshInterval
    private var backgroundRefreshObservation: AnyCancellable?
    private var samplingGeneration: UInt64 = 0
    /// 仅由 `selectRange(_:)` 递增的选窗代次，防止并发历史查询乱序回写覆盖用户最新选择。
    private var rangeSelectionGeneration: UInt64 = 0
    /// 单调递增查询序号（独立于系统墙钟，抵御 NTP 回拨与 `selectRange`/`apply` 乱序互踩）。
    private var latestQuerySequence: UInt64 = 0
    /// 当前窗口最近一次已提交的查询序号。
    private var lastCommittedQuerySequence: UInt64 = 0
    /// 串行链接异步历史写入/查询任务，保证持久化归档严格按采样提交顺序写入。
    private var pendingHistoryTask: Task<Void, Never>?

    /// 初始化 GPU 视图模型，支持前台实时采样、可选低频后台定时更新与多时间窗有界持久化历史。
    init(
        settings: Settings,
        historyStore: MetricHistoryStore = .shared,
        sampler: (@Sendable () async -> GPUSnapshot)? = nil,
        sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        now: (@Sendable () -> Date)? = nil
    ) {
        self.settings = settings
        self.historyStore = historyStore
        self.sampler = sampler ?? {
            await Task.detached { GPUProvider.sample() }.value
        }
        self.sleeper = sleeper ?? { interval in
            try await Task.sleep(for: .seconds(interval))
        }
        self.now = now ?? { Date() }
        self.backgroundRefreshInterval = settings.gpuBackgroundRefreshInterval
        self.backgroundRefreshObservation = settings.$gpuBackgroundRefreshInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.handleBackgroundRefreshIntervalChange(interval)
            }
    }

    /// Starts GPU sampling in live mode.
    func startSampling() {
        setSamplingMode(.live)
    }

    /// 停止 GPU 采样循环，保留已采集快照与历史样本。
    func stopSampling() {
        setSamplingMode(.stopped)
    }

    /// 响应用户在 Settings 中清空本地历史，取消未执行的排队写盘并立即重置 1m 内存滑窗与当前趋势展示状态。
    func clearHistoryState() {
        pendingHistoryTask?.cancel()
        pendingHistoryTask = nil
        recentSamples = RecentSampleWindow()
        rangeSelectionGeneration &+= 1
        latestQuerySequence &+= 1
        lastCommittedQuerySequence = latestQuerySequence
        historyResult = .empty(selectedRange)
    }

    /// 切换 GPU 采样档位：前台可见时跑 `liveInterval`，仅后台定时租约存活时降档至用户配置的分钟级周期。
    func setSamplingMode(_ mode: SamplingMode) {
        guard mode != samplingMode else { return }
        let previousMode = samplingMode
        samplingMode = mode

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

    /// 切换 GPU 趋势图时间窗口（`1m / 1h / 5h / 1d`）：`1m` 立即回显内存实时滑窗，长窗口按单调序号串行查询有界持久化历史。
    func selectRange(_ range: HistoryRange) {
        guard Self.allowedRanges.contains(range) else { return }
        selectedRange = range
        rangeSelectionGeneration &+= 1
        latestQuerySequence &+= 1
        let selectionGen = rangeSelectionGeneration
        let querySeq = latestQuerySequence
        lastCommittedQuerySequence = 0
        let queryNow = now()

        if range == .minute {
            let points = recentSamples.points(at: queryNow)
            historyResult = Self.makeMinuteHistoryResult(points: points, at: queryNow)
            lastCommittedQuerySequence = querySeq
            return
        }

        let previousTask = pendingHistoryTask
        pendingHistoryTask = Task { [weak self] in
            await previousTask?.value
            guard let self else { return }
            let queried = await self.historyStore.query(
                .gpuUsage,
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

    /// 安装最新 `GPUSnapshot` 并同步更新 1m 内存滑窗，同时串行异步将有效利用率写入有界持久化 `.gpuUsage` 历史。
    func apply(_ next: GPUSnapshot, at timestamp: Date) {
        snapshot = next
        lastNumericSampleAt = timestamp

        let validUsage: Double? = next.usage.flatMap { value in
            value.isFinite ? min(max(value, 0), 1) : nil
        }
        let recentPoints: [MetricPoint]
        if let validUsage {
            recentPoints = recentSamples.appendPoints(validUsage, at: timestamp)
        } else {
            recentPoints = recentSamples.points(at: timestamp)
        }

        let range = selectedRange
        if range == .minute {
            historyResult = Self.makeMinuteHistoryResult(points: recentPoints, at: timestamp)
        }

        let selectionGen = rangeSelectionGeneration
        guard validUsage != nil || range != .minute else { return }
        latestQuerySequence &+= 1
        let querySeq = latestQuerySequence
        let previousTask = pendingHistoryTask
        pendingHistoryTask = Task { [weak self] in
            await previousTask?.value
            guard !Task.isCancelled, let self else { return }
            if let validUsage {
                await self.historyStore.record(.gpuUsage, value: validUsage, at: timestamp)
            }
            guard !Task.isCancelled, range != .minute else { return }
            let queried = await self.historyStore.query(
                .gpuUsage,
                range: range,
                now: timestamp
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

    /// 按 60 秒滑窗点列构造标准 `MetricHistoryResult`，保留同步确定性行为。
    private static func makeMinuteHistoryResult(
        points: [MetricPoint],
        at timestamp: Date
    ) -> MetricHistoryResult {
        let availableDuration = min(
            HistoryRange.minute.duration,
            max(0, timestamp.timeIntervalSince(points.first?.timestamp ?? timestamp))
        )
        return MetricHistoryResult(
            range: .minute,
            points: points,
            availableDuration: availableDuration,
            isWarmingUp: availableDuration < HistoryRange.minute.duration * 0.9
        )
    }

    /// 当用户在设置中调整 GPU 后台定时周期且当前正处于 `.scheduled` 档位时平滑重排等待。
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
