import Dispatch
import Foundation

@MainActor
final class MemoryViewModel: ObservableObject, DemandDrivenModule {
    static let allowedRanges: [HistoryRange] = [.minute, .hour, .fiveHours, .day]

    @Published private(set) var snapshot = MemorySnapshot()
    /// 最近一次数值采样提交的来源时间（UTC Date）；nil 为尚未采样。
    /// 仅真实采样路径更新，未知快照也提交以隐藏旧值。历史、范围、压力或
    /// 展示元数据的发布不能延长 freshness；写入前必须先安装对应 snapshot。
    @Published private(set) var lastNumericSampleAt: Date?
    @Published private(set) var pressure: MemoryPressureLevel = .unknown
    /// 内存详情页默认展示 `1h` 窗口，与 CPU 页对齐，直接呈现近期内存占用与 Swap 变化趋势。
    @Published private(set) var selectedRange: HistoryRange = .hour
    @Published private(set) var historyResult = MetricHistoryResult.empty(.hour)
    /// 与 `selectedRange` 联动的 Swap 已用空间历史曲线（单位：字节）。
    @Published private(set) var swapHistoryResult = MetricHistoryResult.empty(.hour)
    /// 固定 1 分钟实时窗口，供 Overview 60 秒脉搏趋势使用。
    @Published private(set) var recentHistory = MetricHistoryResult.empty(.minute)

    var history: [Double] { historyResult.points.map(\.value) }

    private let settings: Settings
    private let historyStore: MetricHistoryStore
    private let sampler: @Sendable () async -> MemorySnapshot
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private var task: Task<Void, Never>?
    private var pressureSource: DispatchSourceMemoryPressure?
    /// 仅由 `selectRange(_:)` 或 `clearHistoryState()` 递增的选窗代次：避免旧窗口查询回写覆盖最新选择。
    private var rangeSelectionGeneration: UInt64 = 0
    /// 仅由 `clearHistoryState()` 递增的清空代次，阻止清空前在途采样覆写 `recentHistory`。
    private var historyClearGeneration: UInt64 = 0

    /// 初始化内存视图模型，支持依赖注入采样器、时钟与休眠函数以实现确定性离线单测。
    init(
        settings: Settings,
        historyStore: MetricHistoryStore = .shared,
        sampler: (@Sendable () async -> MemorySnapshot)? = nil,
        sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        now: (@Sendable () -> Date)? = nil
    ) {
        self.settings = settings
        self.historyStore = historyStore
        self.sampler = sampler ?? {
            await Task.detached { MemoryProvider.sample() }.value
        }
        self.sleeper = sleeper ?? { interval in
            try await Task.sleep(for: .seconds(interval))
        }
        self.now = now ?? { Date() }
        startPressureMonitor()
    }

    deinit {
        pressureSource?.cancel()
    }

    /// 启动按需内存实时采样循环，每帧同步记录容量占用率与 Swap 字节数历史，并锁定单次查询窗口防止撕裂读。
    func startSampling() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let next = await self.sampler()
                guard !Task.isCancelled else { return }
                let timestamp = self.now()
                await self.historyStore.record(.memoryUsage, value: next.usage, at: timestamp)
                await self.historyStore.record(
                    .memorySwapUsed,
                    value: Double(next.swapUsed),
                    at: timestamp
                )
                guard !Task.isCancelled else { return }

                let range = self.selectedRange
                let selectionGen = self.rangeSelectionGeneration
                let clearGen = self.historyClearGeneration
                let history = await self.historyStore.query(
                    .memoryUsage,
                    range: range,
                    now: timestamp
                )
                let swapHistory = await self.historyStore.query(
                    .memorySwapUsed,
                    range: range,
                    now: timestamp
                )
                let recent = range == .minute
                    ? history
                    : await self.historyStore.query(.memoryUsage, range: .minute, now: timestamp)
                guard !Task.isCancelled else { return }

                self.snapshot = next
                self.lastNumericSampleAt = timestamp
                if self.historyClearGeneration == clearGen {
                    self.recentHistory = recent
                    if self.rangeSelectionGeneration == selectionGen, self.selectedRange == range {
                        self.historyResult = history
                        self.swapHistoryResult = swapHistory
                    }
                }
                do {
                    try await self.sleeper(SamplingPolicy.liveInterval(self.settings.updateInterval))
                } catch {
                    return
                }
            }
        }
    }

    /// 切换内存详情页时间窗口并同步刷新内存占用率与 Swap 历史，按选窗代次门控防旧查询回写。
    func selectRange(_ range: HistoryRange) {
        guard Self.allowedRanges.contains(range) else { return }
        selectedRange = range
        rangeSelectionGeneration &+= 1
        let selectionGen = rangeSelectionGeneration
        let queryNow = now()
        Task { [weak self] in
            guard let self else { return }
            let usageHistory = await self.historyStore.query(
                .memoryUsage,
                range: range,
                now: queryNow
            )
            let swapHistory = await self.historyStore.query(
                .memorySwapUsed,
                range: range,
                now: queryNow
            )
            guard self.rangeSelectionGeneration == selectionGen, self.selectedRange == range else {
                return
            }
            self.historyResult = usageHistory
            self.swapHistoryResult = swapHistory
        }
    }

    /// 停止内存采样循环，保留既有快照与历史曲线。
    func stopSampling() {
        task?.cancel()
        task = nil
    }

    /// 响应 Settings 清空本地历史，立即重置内存占比、Swap 与 Overview 60 秒曲线并使清空前的在途查询失效。
    func clearHistoryState() {
        historyClearGeneration &+= 1
        rangeSelectionGeneration &+= 1
        historyResult = .empty(selectedRange)
        swapHistoryResult = .empty(selectedRange)
        recentHistory = .empty(.minute)
    }

    private func startPressureMonitor() {
        pressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            guard let source else { return }
            let event = source.data
            let level: MemoryPressureLevel
            if event.contains(.critical) {
                level = .critical
            } else if event.contains(.warning) {
                level = .warning
            } else if event.contains(.normal) {
                level = .normal
            } else {
                level = .unknown
            }
            Task { @MainActor [weak self] in
                self?.pressure = level
            }
        }
        source.resume()
        pressureSource = source
    }
}
