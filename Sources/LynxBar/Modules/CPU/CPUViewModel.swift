import Foundation

@MainActor
final class CPUViewModel: ObservableObject, DemandDrivenModule {
    static let allowedRanges: [HistoryRange] = [.minute, .hour, .fiveHours, .day]

    @Published private(set) var snapshot = CPUSnapshot()
    /// 最近一次数值采样提交的来源时间（UTC Date）；nil 为尚未采样。
    /// 仅真实采样路径更新，未知快照也提交以隐藏旧值。历史、范围、压力或
    /// 展示元数据的发布不能延长 freshness；写入前必须先安装对应 snapshot。
    @Published private(set) var lastNumericSampleAt: Date?
    @Published private(set) var selectedRange: HistoryRange = .hour
    @Published private(set) var historyResult = MetricHistoryResult.empty(.hour)
    @Published private(set) var recentHistory = MetricHistoryResult.empty(.minute)

    var history: [Double] { historyResult.points.map(\.value) }
    var historyPoints: [MetricPoint] { historyResult.points }

    private let settings: Settings
    private let historyStore: MetricHistoryStore
    private var task: Task<Void, Never>?
    /// 历史清空/切窗代次，防止在途历史查询把清空前或旧窗口的曲线回写到界面。
    private var historyGeneration: UInt64 = 0
    /// 仅由 `clearHistoryState()` 递增的清空代次，用于保护 `recentHistory` 不被清空前的在途采样覆写。
    private var historyClearGeneration: UInt64 = 0

    init(
        settings: Settings,
        historyStore: MetricHistoryStore = .shared
    ) {
        self.settings = settings
        self.historyStore = historyStore
    }

    func startSampling() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let previous = self.snapshot.previous
                let next = await Task.detached {
                    CPUProvider.sample(previous: previous)
                }.value
                guard !Task.isCancelled else { return }
                let timestamp = Date()
                let range = self.selectedRange
                let historyGen = self.historyGeneration
                let clearGen = self.historyClearGeneration
                await self.historyStore.record(.cpuUsage, value: next.usage, at: timestamp)
                let history = await self.historyStore.query(
                    .cpuUsage,
                    range: range,
                    now: timestamp
                )
                let recent = range == .minute
                    ? history
                    : await self.historyStore.query(.cpuUsage, range: .minute, now: timestamp)
                guard !Task.isCancelled else { return }
                self.snapshot = next
                self.lastNumericSampleAt = timestamp
                if self.historyClearGeneration == clearGen {
                    self.recentHistory = recent
                    if self.historyGeneration == historyGen, self.selectedRange == range {
                        self.historyResult = history
                    }
                }
                try? await Task.sleep(
                    for: .seconds(SamplingPolicy.liveInterval(self.settings.updateInterval))
                )
            }
        }
    }

    func selectRange(_ range: HistoryRange) {
        guard Self.allowedRanges.contains(range) else { return }
        selectedRange = range
        historyGeneration &+= 1
        let historyGen = historyGeneration
        let clearGen = historyClearGeneration
        Task { [weak self] in
            guard let self else { return }
            let queried = await self.historyStore.query(.cpuUsage, range: range)
            guard self.historyClearGeneration == clearGen,
                  self.historyGeneration == historyGen,
                  self.selectedRange == range else {
                return
            }
            self.historyResult = queried
        }
    }

    /// 响应 Settings 清空本地历史，立即重置 CPU 详情曲线与 Overview 60 秒趋势并使在途旧查询失效。
    func clearHistoryState() {
        historyClearGeneration &+= 1
        historyGeneration &+= 1
        historyResult = .empty(selectedRange)
        recentHistory = .empty(.minute)
    }

    func stopSampling() {
        task?.cancel()
        task = nil
    }
}
