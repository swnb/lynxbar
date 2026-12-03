import Combine
import Foundation

@MainActor
final class DiskViewModel: ObservableObject, DemandDrivenModule, ScheduledWakeRefreshable {
    static let allowedRanges: [HistoryRange] = [.hour, .day, .week]
    static let allowedActivityRanges: [HistoryRange] = [.minute, .hour, .fiveHours, .day]
    static let processAttributionRefreshInterval: TimeInterval = 2

    // MARK: - 磁盘容量状态（低频）

    @Published private(set) var snapshot = DiskSnapshot()
    @Published private(set) var selectedRange: HistoryRange = .day
    @Published private(set) var historyResult = MetricHistoryResult.empty(.day)
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastSampleFailed = false
    @Published private(set) var lastSuccessfulSampleAt: Date?

    // MARK: - 磁盘活动与进程归因状态（按需实时）

    @Published private(set) var activitySnapshot = DiskActivitySnapshot()
    @Published private(set) var selectedActivityRange: HistoryRange = .minute
    @Published private(set) var readHistoryResult = MetricHistoryResult.empty(.minute)
    @Published private(set) var writeHistoryResult = MetricHistoryResult.empty(.minute)
    @Published private(set) var selectedActivityTotals = DiskRangeTransferTotals.empty(.minute)
    @Published private(set) var processActivity: [DiskProcessProvider.Usage] = []
    @Published private(set) var processAttributionAvailability: DiskProcessAttributionAvailability = .collecting
    @Published private(set) var processSortMode: DiskProcessSortMode = .all
    @Published private(set) var processAttributionSessionStartedAt: Date?

    var history: [Double] { historyResult.points.map(\.value) }

    /// 计算选定时间窗内物理磁盘读/写速率的有效峰值（字节/秒）；无有效有限非负样本时对应方向返回 `nil`。
    nonisolated static func peakActivityRates(
        read: MetricHistoryResult,
        write: MetricHistoryResult
    ) -> (read: Double?, write: Double?) {
        let readPeak = read.points.lazy.map(\.value).filter { $0.isFinite && $0 >= 0 }.max()
        let writePeak = write.points.lazy.map(\.value).filter { $0.isFinite && $0 >= 0 }.max()
        return (readPeak, writePeak)
    }

    private let historyStore: MetricHistoryStore
    private let settings: Settings
    private let sampler: @Sendable () async -> DiskSnapshot
    private let activitySampler: @Sendable () async -> DiskActivityProvider.RawSnapshot
    private let processSampler: @Sendable () async -> DiskProcessProvider.Snapshot
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private let nameCache: ProcessDisplayNameCache

    // 容量采样状态
    private var task: Task<Void, Never>?
    private var cadenceCancellable: AnyCancellable?
    private var isRunning = false
    private var samplingGeneration: UInt64 = 0
    private var capacityRangeGeneration: UInt64 = 0
    private var capacityQuerySequence: UInt64 = 0
    private var lastCommittedCapacityQuerySequence: UInt64 = 0
    private var activeSampleCount = 0
    private var refreshRequestPending = false
    private var followUpVolumeRefreshPending = false

    // 实时活动与进程归因状态
    private var activityTask: Task<Void, Never>?
    private var isActivityRunning = false
    private var activityGeneration: UInt64 = 0
    private var activityRangeGeneration: UInt64 = 0
    private var activityQuerySequence: UInt64 = 0
    private var lastCommittedActivityQuerySequence: UInt64 = 0
    private var previousDiskCounters: [String: DiskActivityProvider.RawDiskCounter] = [:]
    private var previousDiskCounterAt: Date?
    private var processAttributionTracker = DiskProcessAttributionTracker()
    private var attributionDemanded = false

    /// 初始化磁盘视图模型，分别维护低频容量采样与按需实时读写活动采样两条独立管线。
    init(
        settings: Settings,
        historyStore: MetricHistoryStore = .shared,
        sampler: (@Sendable () async -> DiskSnapshot)? = nil,
        activitySampler: (@Sendable () async -> DiskActivityProvider.RawSnapshot)? = nil,
        processSampler: (@Sendable () async -> DiskProcessProvider.Snapshot)? = nil,
        sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        now: (@Sendable () -> Date)? = nil,
        nameCache: ProcessDisplayNameCache = .shared
    ) {
        self.settings = settings
        self.historyStore = historyStore
        self.nameCache = nameCache
        self.sampler = sampler ?? {
            await Task.detached { DiskProvider.sample() }.value
        }
        self.activitySampler = activitySampler ?? {
            await Task.detached { DiskActivityProvider.readCounters() }.value
        }
        self.processSampler = processSampler ?? {
            await Task.detached { DiskProcessProvider.sampleCounters() }.value
        }
        self.sleeper = sleeper ?? { interval in
            try await Task.sleep(for: .seconds(interval))
        }
        self.now = now ?? { Date() }
        self.cadenceCancellable = settings.$diskCapacityCadence
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.restartForCadenceChange()
                }
            }
    }

    // MARK: - 低频容量采样生命周期（`.disk` demand）

    /// 启动磁盘容量低频采样；遵循 `0 -> 1` 边沿立即采集一次样本。
    func startSampling() {
        guard !isRunning else { return }
        isRunning = true
        scheduleSampling()
    }

    private func scheduleSampling() {
        samplingGeneration &+= 1
        let generation = samplingGeneration
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.performSample(generation: generation)
                guard !Task.isCancelled,
                      generation == self.samplingGeneration else {
                    return
                }
                let interval = SamplingPolicy.diskCapacityInterval(
                    self.settings.diskCapacityCadence
                )
                do {
                    try await self.sleeper(interval)
                } catch {
                    return
                }
            }
        }
    }

    /// 低频容量采样的显式用户入口。取消当前等待并从本次完成时间重新计时，
    /// 因此不会在手动刷新后立刻叠加一次旧计划中的自动采样。
    func refreshNow() {
        guard isRunning, !isRefreshing else { return }
        refreshRequestPending = true
        updateRefreshingState()
        scheduleSampling()
    }

    /// 在外接卷弹出等挂载拓扑变更后请求刷新卷列表；若当前恰好处于刷新中，则登记一次紧随其后的补刷避免漏刷。
    func requestRefreshAfterVolumeChange() {
        guard isRunning else { return }
        if isRefreshing {
            followUpVolumeRefreshPending = true
            return
        }
        refreshNow()
    }

    private func performSample(generation: UInt64) async {
        activeSampleCount += 1
        refreshRequestPending = false
        updateRefreshingState()
        defer {
            activeSampleCount = max(0, activeSampleCount - 1)
            updateRefreshingState()
            if activeSampleCount == 0, followUpVolumeRefreshPending, isRunning {
                followUpVolumeRefreshPending = false
                refreshNow()
            }
        }

        let next = await sampler()
        guard !Task.isCancelled, generation == samplingGeneration else {
            return
        }

        // getmntinfo 失败时 Provider 返回空快照。它不是“0% 已用”，不能污染
        // 历史，也不能清掉最后一次成功的数据。
        guard next.primaryVolume != nil, next.totalCapacity > 0 else {
            lastSampleFailed = true
            return
        }

        let timestamp = now()
        await historyStore.record(
            .diskCapacityUsage,
            value: next.usage,
            at: timestamp
        )
        guard !Task.isCancelled, generation == samplingGeneration else {
            return
        }
        let range = selectedRange
        let rangeGen = capacityRangeGeneration
        capacityQuerySequence &+= 1
        let querySeq = capacityQuerySequence
        let history = await historyStore.query(
            .diskCapacityUsage,
            range: range,
            now: timestamp
        )
        guard !Task.isCancelled, generation == samplingGeneration else {
            return
        }

        snapshot = next
        if rangeGen == capacityRangeGeneration,
           selectedRange == range,
           querySeq >= lastCommittedCapacityQuerySequence {
            lastCommittedCapacityQuerySequence = querySeq
            historyResult = history
        }
        lastSuccessfulSampleAt = timestamp
        lastSampleFailed = false
    }

    private func updateRefreshingState() {
        isRefreshing = refreshRequestPending || activeSampleCount > 0
    }

    private func restartForCadenceChange() {
        guard isRunning else { return }
        scheduleSampling()
    }

    /// 切换磁盘容量趋势的时间窗口（`1h / 1d / 1w`），按选窗代次与单调查询序号防止采样与切窗乱序互踩。
    func selectRange(_ range: HistoryRange) {
        guard Self.allowedRanges.contains(range) else { return }
        selectedRange = range
        capacityRangeGeneration &+= 1
        capacityQuerySequence &+= 1
        let rangeGen = capacityRangeGeneration
        let querySeq = capacityQuerySequence
        lastCommittedCapacityQuerySequence = 0
        Task { [weak self] in
            guard let self else { return }
            let queried = await self.historyStore.query(
                .diskCapacityUsage,
                range: range,
                now: self.now()
            )
            guard self.capacityRangeGeneration == rangeGen,
                  self.selectedRange == range,
                  querySeq >= self.lastCommittedCapacityQuerySequence else {
                return
            }
            self.lastCommittedCapacityQuerySequence = querySeq
            self.historyResult = queried
        }
    }

    /// 系统唤醒后若距离上次成功磁盘容量采样已超过设定慢频率周期，则触发一次单飞补采并重新计时。
    func refreshAfterSystemWakeIfDue() {
        guard isRunning, !isRefreshing else { return }
        let cadence = SamplingPolicy.diskCapacityInterval(settings.diskCapacityCadence)
        if let lastSuccess = lastSuccessfulSampleAt {
            let elapsed = now().timeIntervalSince(lastSuccess)
            if elapsed >= 0, elapsed < cadence {
                return
            }
        }
        scheduleSampling()
    }

    /// 停止磁盘容量低频采样，保留已积累的有界历史。
    func stopSampling() {
        isRunning = false
        samplingGeneration &+= 1
        task?.cancel()
        task = nil
        refreshRequestPending = false
        followUpVolumeRefreshPending = false
        updateRefreshingState()
    }

    /// 响应 Settings 清空本地历史，立即重置磁盘容量、读写活动趋势与窗口累计读写汇总，并阻止清空前在途查询回写。
    func clearHistoryState() {
        capacityRangeGeneration &+= 1
        capacityQuerySequence &+= 1
        lastCommittedCapacityQuerySequence = capacityQuerySequence
        activityRangeGeneration &+= 1
        activityQuerySequence &+= 1
        lastCommittedActivityQuerySequence = activityQuerySequence
        historyResult = .empty(selectedRange)
        readHistoryResult = .empty(selectedActivityRange)
        writeHistoryResult = .empty(selectedActivityRange)
        selectedActivityTotals = presentableActivityTotals(.empty(selectedActivityRange))
    }

    // MARK: - 按需实时读写活动采样生命周期（`.diskActivity` / `.diskProcessAttribution`）

    /// 启动物理磁盘实时读写活动采样（仅在 `.diskActivity` demand 激活时运行）。
    ///
    /// 每次重新启动时重置原始计数器基线，防止面板长期关闭后重开把关闭期间的累计字节稀释进首个实时样本；
    /// 历史趋势与累计汇总桶不会被清空。
    func startActivitySampling() {
        guard !isActivityRunning else { return }
        isActivityRunning = true
        previousDiskCounters = [:]
        previousDiskCounterAt = nil
        activityGeneration &+= 1
        let generation = activityGeneration
        activityTask?.cancel()
        activityTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshActivityHistoryViews(at: self.now(), generation: generation)
            while !Task.isCancelled {
                guard generation == self.activityGeneration else { return }
                let interval = SamplingPolicy.liveInterval(self.settings.updateInterval)
                guard await self.performActivitySampleOnce(generation: generation) else {
                    return
                }
                guard !Task.isCancelled,
                      generation == self.activityGeneration else {
                    return
                }
                do {
                    try await self.sleeper(interval)
                } catch {
                    return
                }
            }
        }
    }

    /// 停止物理磁盘实时读写活动采样，不清空已积累的有界历史。
    func stopActivitySampling() {
        isActivityRunning = false
        activityGeneration &+= 1
        activityTask?.cancel()
        activityTask = nil
        processAttributionTracker.cancelAttempt()
    }

    /// 启动进程级磁盘读写归因（由 `.diskProcessAttribution` demand 独立控制）。
    ///
    /// 立即重置归因 tracker 基线并清空上一会话遗留排行，确保重开面板后首个样本诚实进入 `.collecting` 冷启动。
    func startProcessAttribution() {
        processAttributionTracker = DiskProcessAttributionTracker()
        processActivity = []
        processAttributionAvailability = .collecting
        processAttributionSessionStartedAt = nil
        attributionDemanded = true
    }

    /// 停止后续进程级磁盘读写采样，保留最后展示结果与历史不清空。
    func stopProcessAttribution() {
        attributionDemanded = false
        processAttributionTracker.cancelAttempt()
    }

    /// 切换磁盘进程榜单排序维度（`All / Read / Write`），并立即基于全量活跃列表重排后截取 Top-N。
    func selectProcessSortMode(_ mode: DiskProcessSortMode) {
        guard processSortMode != mode else { return }
        processSortMode = mode
        publishProcessAttribution()
    }

    /// 查询打开「写入目标」弹窗的指定进程在当前会话中的最新状态（实时速率与单调累计字节）；进程已退出返回 `nil`。
    func liveSessionUsage(
        for process: DiskProcessProvider.Usage
    ) -> DiskProcessProvider.Usage? {
        guard let usage = processAttributionTracker.sessionUsage(identity: process.identity) else {
            return nil
        }
        return usage.replacingName(
            with: nameCache.name(for: usage.identity, fallback: process.name)
        )
    }

    /// 切换磁盘读写活动趋势与累计读写汇总的时间窗口（`1m / 1h / 5h / 1d`），以选窗代次与单调查询序号防乱序覆盖。
    func selectActivityRange(_ range: HistoryRange) {
        guard Self.allowedActivityRanges.contains(range) else { return }
        selectedActivityRange = range
        activityRangeGeneration &+= 1
        activityQuerySequence &+= 1
        let rangeGen = activityRangeGeneration
        let querySeq = activityQuerySequence
        lastCommittedActivityQuerySequence = 0
        Task { [weak self] in
            guard let self else { return }
            let timestamp = self.now()
            async let read = self.historyStore.query(
                .diskRead,
                range: range,
                now: timestamp
            )
            async let write = self.historyStore.query(
                .diskWrite,
                range: range,
                now: timestamp
            )
            async let totals = self.historyStore.queryDiskTransfers(
                range: range,
                now: timestamp
            )
            let readResult = await read
            let writeResult = await write
            let totalsResult = await totals
            guard self.activityRangeGeneration == rangeGen,
                  self.selectedActivityRange == range,
                  querySeq >= self.lastCommittedActivityQuerySequence else {
                return
            }
            self.lastCommittedActivityQuerySequence = querySeq
            self.readHistoryResult = readResult
            self.writeHistoryResult = writeResult
            self.selectedActivityTotals = self.presentableActivityTotals(totalsResult)
        }
    }

    /// 执行单次磁盘实时活动与（若已请求）进程归因采样。
    private func performActivitySampleOnce(generation: UInt64) async -> Bool {
        let attributionTask = beginProcessAttributionIfNeeded()

        let raw = await activitySampler()
        let timestamp = now()
        guard !Task.isCancelled, generation == activityGeneration else {
            attributionTask?.cancel()
            processAttributionTracker.cancelAttempt()
            return false
        }

        switch raw {
        case let .success(counters):
            let evaluation = DiskActivityProvider.evaluate(
                current: counters,
                currentAt: timestamp,
                previous: previousDiskCounters,
                previousAt: previousDiskCounterAt
            )
            previousDiskCounters = Dictionary(
                uniqueKeysWithValues: counters.map { ($0.bsdName, $0) }
            )
            previousDiskCounterAt = timestamp
            activitySnapshot = evaluation.snapshot

            if evaluation.snapshot.availability == .ready {
                if let delta = evaluation.transferDelta {
                    await historyStore.recordDiskTransfer(delta)
                }
                await historyStore.record(
                    .diskRead,
                    value: evaluation.snapshot.readBytesPerSecond,
                    at: timestamp
                )
                await historyStore.record(
                    .diskWrite,
                    value: evaluation.snapshot.writeBytesPerSecond,
                    at: timestamp
                )
            }
        case .unavailable:
            previousDiskCounters = [:]
            previousDiskCounterAt = nil
            activitySnapshot = DiskActivitySnapshot(availability: .unavailable)
        }

        guard !Task.isCancelled, generation == activityGeneration else {
            attributionTask?.cancel()
            processAttributionTracker.cancelAttempt()
            return false
        }

        await refreshActivityHistoryViews(at: timestamp, generation: generation)
        guard !Task.isCancelled, generation == activityGeneration else {
            attributionTask?.cancel()
            processAttributionTracker.cancelAttempt()
            return false
        }

        return await finishProcessAttribution(attributionTask, generation: generation)
    }

    private func beginProcessAttributionIfNeeded() -> Task<
        (DiskProcessProvider.Snapshot, Date),
        Never
    >? {
        let attemptAt = now()
        let shouldSample = attributionDemanded
            && processAttributionTracker.beginAttempt(
                at: attemptAt,
                minimumInterval: Self.processAttributionRefreshInterval
            )
        guard shouldSample else { return nil }
        return Task {
            let processSnapshot = await self.processSampler()
            return (processSnapshot, self.now())
        }
    }

    private func finishProcessAttribution(
        _ attributionTask: Task<(DiskProcessProvider.Snapshot, Date), Never>?,
        generation: UInt64
    ) async -> Bool {
        guard let attributionTask else { return true }
        let (processSnapshot, sampledAt) = await attributionTask.value
        guard !Task.isCancelled, generation == activityGeneration else {
            processAttributionTracker.cancelAttempt()
            return false
        }
        processAttributionTracker.finish(processSnapshot, at: sampledAt)
        publishProcessAttribution()
        return true
    }

    /// 先对全量活跃进程按当前 `processSortMode` 排序，再截取 `processTopN` 并解析应用显示名，防止预截断排序遗漏单向读写大户。
    private func publishProcessAttribution() {
        processAttributionAvailability = processAttributionTracker.availability
        processAttributionSessionStartedAt = processAttributionTracker.sessionStartedAt
        let sorted = DiskProcessProvider.sorted(
            processAttributionTracker.usages,
            by: processSortMode
        )
        processActivity = sorted
            .prefix(settings.processTopN)
            .map { usage in
                usage.replacingName(
                    with: nameCache.name(for: usage.identity, fallback: usage.name)
                )
            }
    }

    /// 锁定单次 `selectedActivityRange`、选窗代次与单调查询序号串行查询读写历史与区间累计量，防止切窗与采样乱序覆盖。
    private func refreshActivityHistoryViews(at timestamp: Date, generation: UInt64) async {
        let range = selectedActivityRange
        let rangeGen = activityRangeGeneration
        activityQuerySequence &+= 1
        let querySeq = activityQuerySequence
        let read = await historyStore.query(
            .diskRead,
            range: range,
            now: timestamp
        )
        let write = await historyStore.query(
            .diskWrite,
            range: range,
            now: timestamp
        )
        let totals = await historyStore.queryDiskTransfers(
            range: range,
            now: timestamp
        )
        guard !Task.isCancelled,
              generation == activityGeneration,
              rangeGen == activityRangeGeneration,
              selectedActivityRange == range,
              querySeq >= lastCommittedActivityQuerySequence else {
            return
        }
        lastCommittedActivityQuerySequence = querySeq
        readHistoryResult = read
        writeHistoryResult = write
        selectedActivityTotals = presentableActivityTotals(totals)
    }

    private func presentableActivityTotals(
        _ totals: DiskRangeTransferTotals
    ) -> DiskRangeTransferTotals {
        activitySnapshot.availability == .unavailable
            ? totals.markingUnavailableWhenEmpty()
            : totals
    }
}
