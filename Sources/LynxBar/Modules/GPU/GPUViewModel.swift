import Combine
import Foundation

@MainActor
final class GPUViewModel: ObservableObject, DualRateDemandModule, ScheduledWakeRefreshable {
    @Published private(set) var snapshot = GPUSnapshot()
    /// 最近一次数值采样提交的来源时间（UTC Date）；nil 为尚未采样。
    /// 仅真实采样路径更新，未知快照也提交以隐藏旧值。历史、范围、压力或
    /// 展示元数据的发布不能延长 freshness；写入前必须先安装对应 snapshot。
    @Published private(set) var lastNumericSampleAt: Date?
    @Published private(set) var historyResult = MetricHistoryResult.empty(.minute)
    /// 当前生效的采样档位（`.stopped` / `.scheduled` / `.live`）。
    private(set) var samplingMode: SamplingMode = .stopped

    var history: [Double] { historyResult.points.map(\.value) }

    private let settings: Settings
    private let sampler: @Sendable () async -> GPUSnapshot
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private var recentSamples = RecentSampleWindow()
    private var task: Task<Void, Never>?
    private var backgroundRefreshInterval: ScheduledRefreshInterval
    private var backgroundRefreshObservation: AnyCancellable?
    private var samplingGeneration: UInt64 = 0

    /// 初始化 GPU 视图模型，支持前台实时采样与可选低频后台定时更新。
    init(
        settings: Settings,
        sampler: (@Sendable () async -> GPUSnapshot)? = nil,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.settings = settings
        self.sampler = sampler ?? {
            await Task.detached { GPUProvider.sample() }.value
        }
        self.sleeper = sleeper
        self.now = now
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

    /// Stops GPU sampling without clearing retained snapshot or history samples.
    func stopSampling() {
        setSamplingMode(.stopped)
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

    /// Installs a sampled `GPUSnapshot`, updates its observation timestamp, and refreshes the recent 1m history window.
    func apply(_ next: GPUSnapshot, at timestamp: Date) {
        snapshot = next
        lastNumericSampleAt = timestamp
        let points: [MetricPoint]
        if let usage = next.usage {
            points = recentSamples.appendPoints(usage, at: timestamp)
        } else {
            points = recentSamples.points(at: timestamp)
        }
        let availableDuration = min(
            HistoryRange.minute.duration,
            max(0, timestamp.timeIntervalSince(points.first?.timestamp ?? timestamp))
        )
        historyResult = MetricHistoryResult(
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
