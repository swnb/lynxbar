import Combine
import Foundation

/// 面板展示用的进程（已计算使用率/内存）。
struct DisplayProcess: Sendable, Identifiable {
    let pid: Int32
    let name: String
    let cpuUsage: Double?
    let memoryBytes: UInt64
    /// 采样时刻的完整身份（pid + start time）。`ProcessIconCache` 按身份缓存
    /// 图标，避免 pid 复用把旧进程的图标沿用给新进程。Network 面板的进程流量
    /// 数据来自 nettop，没有 start time，构造不出 identity，这里允许为
    /// nil——图标视图会退化到按裸 pid 每次重新解析身份的入口
    /// （`ProcessIconCache.icon(forPID:)`）。
    let identity: ProcessProvider.ProcessIdentity?
    /// nil 表示没有精确动作身份/GUI 映射，仅能检查。
    let actionTarget: ProcessActionTarget?
    /// 仅代表两个 Top N 榜单观察集的聚合与连续性，不能当作全应用总量。
    let contribution: ApplicationContribution?
    var id: Int32 { pid }

    // `identity` 是 `let` 且需要可省略的默认值——存量属性上直接写
    // `= nil` 只对 `var` 才会保留在编译器合成的 memberwise init 里，
    // 对 `let` 反而会把它整个从 init 参数列表里剔除（该属性从此永远是
    // nil，无法在构造时覆盖）。所以这里手写 init。
    init(
        pid: Int32,
        name: String,
        cpuUsage: Double?,
        memoryBytes: UInt64,
        identity: ProcessProvider.ProcessIdentity? = nil,
        actionTarget: ProcessActionTarget? = nil,
        contribution: ApplicationContribution? = nil
    ) {
        self.pid = pid
        self.name = name
        self.cpuUsage = cpuUsage
        self.memoryBytes = memoryBytes
        self.identity = identity
        self.actionTarget = actionTarget
        self.contribution = contribution
    }

    func replacingName(with displayName: String) -> Self {
        Self(pid: pid, name: displayName, cpuUsage: cpuUsage, memoryBytes: memoryBytes, identity: identity, actionTarget: actionTarget, contribution: contribution)
    }
}

/// 共享的进程监控视图模型，CPU、Memory 与 Overview 共用同一份采样，支持前台实时与后台轻量归因双速运行。
@MainActor
final class ProcessViewModel: ObservableObject, DualRateDemandModule, ScheduledWakeRefreshable {
    @Published private(set) var byCpu: [DisplayProcess] = []
    @Published private(set) var byMemory: [DisplayProcess] = []
    /// 此刻瞬时分布下的应用级聚合排行（按应用实时 CPU 总占比降序）。
    @Published private(set) var liveAppsByCpu: [LiveAppCPUEntry] = []
    /// 内存页按应用聚合的实时占用排行（合并多进程 Helper，按应用总常驻内存降序）。
    @Published private(set) var liveAppsByMemory: [LiveAppMemoryEntry] = []
    /// 近期大头应用 CPU 消耗排行，随选定时间窗口与持久化归因桶动态更新。
    @Published private(set) var recentAppsRanking: RecentAppCPURanking = .empty(.hour)
    /// 当前近期大头应用视图所绑定的时间窗口。
    @Published private(set) var recentAttributionRange: HistoryRange = .hour
    /// 当前生效的采样档位（`.stopped` / `.scheduled` / `.live`）。
    private(set) var samplingMode: SamplingMode = .stopped

    private let settings: Settings
    private let historyStore: MetricHistoryStore
    private let sampler: @Sendable (
        [ProcessProvider.ProcessIdentity: UInt64]
    ) async -> (raw: [ProcessProvider.RawProcess], cpuTimes: [ProcessProvider.ProcessIdentity: UInt64])
    private let backgroundSampler: @Sendable (
        [ProcessProvider.ProcessIdentity: UInt64],
        Bool
    ) async -> (raw: [ProcessProvider.RawProcess], cpuTimes: [ProcessProvider.ProcessIdentity: UInt64])
    private let isSystemCPUElevated: @MainActor () -> Bool
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private let nameCache: ProcessDisplayNameCache
    private let iconCache: ProcessIconCache
    private var cpuTimes: [ProcessProvider.ProcessIdentity: UInt64] = [:]
    /// 仅用于瞬时 `libproc` 降级速率的时间锚点，跨停机间隔即清零以防稀释首帧读数。
    private var lastSampledAt: Date?
    /// 仅用于近期大头累计 CPU 时间积分的时间锚点，与瞬时锚点解耦并在超长休眠间隙后重建基线。
    private var lastAttributionSampledAt: Date?
    /// 上一次归因锚点所属档位的采样周期，用于在 `.scheduled -> .live` 切档时保留合法长周期增量。
    private var lastAttributionStepInterval: TimeInterval?
    private var contributionTracker = ProcessContributionTracker()
    private let applicationResolver: @MainActor (Int32) -> RunningApplicationSnapshot?
    private let workingDirectoryResolver: @Sendable (ProcessProvider.ProcessIdentity) -> String?
    private var commandLineDirectoryLedger = CommandLineDirectoryLedger()
    private var latestLiveProcessesByAppKey: [AppAttributionKey: [DisplayProcess]] = [:]
    private var latestActionIdentitiesByPID: [Int32: ProcessKernelIdentity] = [:]
    private var backgroundAttributionInterval: ScheduledRefreshInterval
    private var attributionIntervalObservation: AnyCancellable?
    private var samplingGeneration: UInt64 = 0
    private var recentQueryGeneration: UInt64 = 0
    /// 仅由 `clearHistoryState()` 递增的清空代次，阻止清空前已启动的后台/前台采样把旧周期 CPU 归因写回清空后的归档。
    private var attributionClearGeneration: UInt64 = 0
    private var task: Task<Void, Never>?

    init(
        settings: Settings,
        sampler: (@Sendable (
            [ProcessProvider.ProcessIdentity: UInt64]
        ) async -> (raw: [ProcessProvider.RawProcess], cpuTimes: [ProcessProvider.ProcessIdentity: UInt64]))? = nil,
        sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        now: (@Sendable () -> Date)? = nil,
        nameCache: ProcessDisplayNameCache = .shared,
        iconCache: ProcessIconCache = .shared,
        applicationResolver: (@MainActor (Int32) -> RunningApplicationSnapshot?)? = nil,
        historyStore: MetricHistoryStore = .shared,
        backgroundSampler: (@Sendable (
            [ProcessProvider.ProcessIdentity: UInt64],
            Bool
        ) async -> (raw: [ProcessProvider.RawProcess], cpuTimes: [ProcessProvider.ProcessIdentity: UInt64]))? = nil,
        isSystemCPUElevated: (@MainActor () -> Bool)? = nil,
        workingDirectoryResolver: (@Sendable (ProcessProvider.ProcessIdentity) -> String?)? = nil
    ) {
        self.settings = settings
        self.historyStore = historyStore
        self.sampler = sampler ?? { previous in
            await Task.detached { ProcessProvider.sample(previous: previous) }.value
        }
        self.backgroundSampler = backgroundSampler ?? { previous, elevated in
            await Task.detached {
                ProcessProvider.sampleBackground(
                    previous: previous,
                    includeCrossUserPS: elevated
                )
            }.value
        }
        self.isSystemCPUElevated = isSystemCPUElevated ?? { false }
        self.sleeper = sleeper ?? { interval in
            try await Task.sleep(for: .seconds(interval))
        }
        self.now = now ?? { Date() }
        self.nameCache = nameCache
        self.iconCache = iconCache
        self.applicationResolver = applicationResolver ?? { SystemRunningApplicationController().snapshot(for: $0) }
        self.workingDirectoryResolver = workingDirectoryResolver ?? {
            ProcessExecutionContextInspector.cachedWorkingDirectory(for: $0)
        }
        self.backgroundAttributionInterval = settings.cpuAttributionInterval
        self.attributionIntervalObservation = settings.$cpuAttributionInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.handleBackgroundAttributionIntervalChange(interval)
            }
    }

    /// 以前台实时档位启动进程采样（兼容 `DemandDrivenModule` 调用方与既有测试）。
    func startSampling() {
        setSamplingMode(.live)
    }

    /// 停止所有进程采样循环，保留既有基线与历史归档。
    func stopSampling() {
        setSamplingMode(.stopped)
    }

    /// 切换进程采样档位：前台可见时跑实时混合采样（`.live`），仅后台归因租约存活时降档至轻量 `libproc` 增量采样（`.scheduled`）。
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

        if mode == .live {
            // 只丢弃明显跨越停机或低频后台间隔的瞬时锚点与陈旧在线进程索引，避免切 section 毫秒级停启导致闪烁，
            // 同时确保长时间关窗或从后台切回前台时不会用陈旧 PID 冒充当前活跃进程。
            let staleThreshold = SamplingPolicy.liveInterval(settings.updateInterval) * 3
            if let anchor = lastSampledAt, now().timeIntervalSince(anchor) > staleThreshold {
                lastSampledAt = nil
                contributionTracker = ProcessContributionTracker()
                latestLiveProcessesByAppKey = [:]
                latestActionIdentitiesByPID = [:]
            }
            // 当后台归因关闭（previousMode == .stopped）且关窗已超实时阈值时，清空旧归因锚点，
            // 防止重新开窗时把关窗期间的空白时段误算入归因增量。
            if previousMode == .stopped,
               let lastAttr = lastAttributionSampledAt,
               now().timeIntervalSince(lastAttr) > staleThreshold {
                lastAttributionSampledAt = nil
                lastAttributionStepInterval = nil
            }
            scheduleLoop(mode: .live, initialWait: nil)
            return
        }

        // `.scheduled` 模式：若刚从 `.live` 降档且距上次归因采样未满周期，则等待剩余时间再采，避免关窗立刻重复采样。
        let initialWait: TimeInterval?
        if previousMode == .live,
           let scheduledSeconds = backgroundAttributionInterval.seconds,
           let lastAttribution = lastAttributionSampledAt {
            let elapsed = now().timeIntervalSince(lastAttribution)
            if elapsed >= 0, elapsed < scheduledSeconds {
                initialWait = max(1, scheduledSeconds - elapsed)
            } else {
                initialWait = nil
            }
        } else {
            initialWait = nil
        }
        scheduleLoop(mode: .scheduled, initialWait: initialWait)
    }

    /// 系统唤醒后若处于后台归因模式且距上次采样已超时，立即补采一次以重建基线（休眠跨度不计入虚假观测）。
    func refreshAfterSystemWakeIfDue() {
        guard samplingMode == .scheduled,
              let scheduledSeconds = backgroundAttributionInterval.seconds else {
            return
        }
        if let lastAttribution = lastAttributionSampledAt {
            let elapsed = now().timeIntervalSince(lastAttribution)
            if elapsed >= 0, elapsed < scheduledSeconds {
                return
            }
        }
        scheduleLoop(mode: .scheduled, initialWait: nil)
    }

    /// 切换近期大头应用排行榜的时间窗口并立即从 `MetricHistoryStore` 刷新聚合结果。
    func selectRecentAttributionRange(_ range: HistoryRange) {
        recentAttributionRange = range
        refreshRecentAttribution(for: range)
    }

    /// 使用当前存活进程状态丰富指定时间窗口的近期大头应用排行并发布。
    func refreshRecentAttribution(for range: HistoryRange) {
        recentQueryGeneration &+= 1
        let queryGen = recentQueryGeneration
        let queryNow = now()
        let limit = settings.processTopN
        let historyStore = self.historyStore
        Task { @MainActor [weak self] in
            let ranking = await historyStore.queryCPUAttribution(
                range: range,
                now: queryNow,
                limit: limit
            )
            guard let self, self.recentQueryGeneration == queryGen else { return }
            self.recentAppsRanking = self.enrichRecentRanking(ranking)
        }
    }

    /// 响应 Settings 清空本地历史，立即清空近期大头排行、内存工作目录台账并重置归因时间锚点，防止清空前累计的 CPU 增量在下一帧被写回。
    func clearHistoryState() {
        attributionClearGeneration &+= 1
        recentQueryGeneration &+= 1
        lastAttributionSampledAt = nil
        lastAttributionStepInterval = nil
        commandLineDirectoryLedger.removeAll()
        recentAppsRanking = .empty(recentAttributionRange)
    }

    /// 计算给定档位下允许计入历史归因的单步最大有效时间跨度，超限视为休眠或中断空白期。
    static func maxValidAttributionStep(for interval: TimeInterval) -> TimeInterval {
        max(interval * 2.5, 90.0)
    }

    /// 响应用户在 Settings 中调整后台 CPU 归因频率。
    private func handleBackgroundAttributionIntervalChange(_ interval: ScheduledRefreshInterval) {
        backgroundAttributionInterval = interval
        guard samplingMode == .scheduled else { return }
        guard let scheduledSeconds = interval.seconds else {
            setSamplingMode(.stopped)
            return
        }
        if let lastAttribution = lastAttributionSampledAt {
            let elapsed = now().timeIntervalSince(lastAttribution)
            if elapsed >= 0, elapsed < scheduledSeconds {
                scheduleLoop(mode: .scheduled, initialWait: max(1, scheduledSeconds - elapsed))
                return
            }
        }
        scheduleLoop(mode: .scheduled, initialWait: nil)
    }

    /// 启动单代次采样循环，按 `mode` 区分前台完整视图更新与后台轻量增量归因。
    private func scheduleLoop(mode: SamplingMode, initialWait: TimeInterval?) {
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
                let previous = self.cpuTimes
                let cores = ProcessProvider.logicalCores
                let activeInterval = self.sleepInterval(for: mode)
                let clearGenBeforeSample = self.attributionClearGeneration

                let result: (raw: [ProcessProvider.RawProcess], cpuTimes: [ProcessProvider.ProcessIdentity: UInt64])
                if mode == .live {
                    result = await self.sampler(previous)
                } else {
                    let elevated = self.isSystemCPUElevated()
                    result = await self.backgroundSampler(previous, elevated)
                }

                guard !Task.isCancelled, self.samplingGeneration == generation else { return }
                self.cpuTimes = result.cpuTimes
                let sampledAt = self.now()

                // 1. 记录近期大头应用历史增量与命令行工具工作目录线索：若采样期间用户刚清空历史，则跳过本轮旧增量写入，仅重建最新锚点。
                if self.attributionClearGeneration == clearGenBeforeSample,
                   let prevAttrAt = self.lastAttributionSampledAt {
                    let attrElapsed = sampledAt.timeIntervalSince(prevAttrAt)
                    let referenceInterval = max(activeInterval, self.lastAttributionStepInterval ?? activeInterval)
                    let maxValidStep = Self.maxValidAttributionStep(for: referenceInterval)
                    if attrElapsed > 0, attrElapsed <= maxValidStep {
                        let rawProcesses = result.raw
                        let cwdResolver = self.workingDirectoryResolver
                        let (delta, cliObservations) = await Task.detached {
                            let builtDelta = ProcessProvider.buildAttributionDelta(
                                from: rawProcesses,
                                start: prevAttrAt,
                                end: sampledAt,
                                cores: cores
                            )
                            let observations = ProcessProvider.buildCommandLineDirectoryObservations(
                                from: rawProcesses,
                                start: prevAttrAt,
                                end: sampledAt,
                                cores: cores,
                                workingDirectoryResolver: cwdResolver
                            )
                            return (builtDelta, observations)
                        }.value

                        guard !Task.isCancelled, self.samplingGeneration == generation else { return }
                        if self.attributionClearGeneration == clearGenBeforeSample {
                            if !cliObservations.isEmpty {
                                self.commandLineDirectoryLedger.recordSample(
                                    cliObservations,
                                    observedAt: sampledAt
                                )
                            }
                            if let delta {
                                await self.historyStore.recordCPUAttribution(delta)
                            }
                        }
                    }
                }
                self.lastAttributionSampledAt = sampledAt
                self.lastAttributionStepInterval = activeInterval

                guard !Task.isCancelled, self.samplingGeneration == generation else { return }

                // 2. 仅前台 `.live` 档位更新瞬时排行 UI、LaunchServices 显示名与图标驱逐。
                if mode == .live {
                    await self.publishLiveSample(
                        result: result,
                        sampledAt: sampledAt,
                        cores: cores,
                        generation: generation
                    )
                }

                do {
                    try await self.sleeper(self.sleepInterval(for: mode))
                } catch {
                    return
                }
            }
        }
    }

    /// 返回当前档位对应的休眠等待周期。
    private func sleepInterval(for mode: SamplingMode) -> TimeInterval {
        switch mode {
        case .live:
            return SamplingPolicy.liveInterval(settings.updateInterval)
        case .scheduled:
            return backgroundAttributionInterval.seconds
                ?? ScheduledRefreshModule.cpuAttribution.defaultInterval.rawValue
        case .stopped:
            return SamplingPolicy.liveInterval(settings.updateInterval)
        }
    }

    /// 处理一帧前台 `.live` 采样：发布 `byCpu`、`byMemory`、`liveAppsByCpu` 并带代次门控刷新近期大头榜。
    private func publishLiveSample(
        result: (raw: [ProcessProvider.RawProcess], cpuTimes: [ProcessProvider.ProcessIdentity: UInt64]),
        sampledAt: Date,
        cores: Int,
        generation: UInt64
    ) async {
        let topN = settings.processTopN
        // 用实测经过时间而非设定间隔做分母：采样本身要枚举全部进程，真实耗时可能大于设定间隔。
        let elapsed = lastSampledAt.map { sampledAt.timeIntervalSince($0) } ?? 0
        lastSampledAt = sampledAt

        // 只对最终进入 Top N 的进程通过 nameCache 解析显示名，避免为跌出榜单的进程付出 LaunchServices 成本。
        let displays = result.raw.map { raw -> DisplayProcess in
            let usage = ProcessProvider.resolvedCPUUsage(
                for: raw,
                elapsed: elapsed,
                cores: cores
            )
            return DisplayProcess(
                pid: raw.pid,
                name: raw.name,
                cpuUsage: usage,
                memoryBytes: raw.memoryBytes,
                identity: raw.identity
            )
        }
        let liveIdentities = Set(result.raw.compactMap(\.identity))
        nameCache.retain(identities: liveIdentities)
        iconCache.retain(identities: liveIdentities)

        let cpuRanking = Array(ProcessRowFormatter.sortedByCPU(displays).prefix(topN))
        let memoryRanking = Array(displays.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(topN))
        let observedPIDs = Set((cpuRanking + memoryRanking).map(\.pid))
        let actionIdentities = Dictionary(
            result.raw.compactMap { raw in
                raw.actionIdentity.map { (raw.pid, $0) }
            },
            uniquingKeysWith: { _, latest in latest }
        )
        latestActionIdentitiesByPID = actionIdentities

        var targets: [Int32: ProcessActionTarget] = [:]
        for pid in observedPIDs where pid > 0 {
            if let identity = actionIdentities[pid], let app = applicationResolver(pid) {
                targets[pid] = ProcessActionTarget(process: identity, application: app)
            }
        }
        let observations = displays.filter { observedPIDs.contains($0.pid) }.compactMap { process -> ProcessContributionObservation? in
            guard let identity = actionIdentities[process.pid] else { return nil }
            return ProcessContributionObservation(
                target: targets[process.pid],
                fallbackIdentity: identity,
                cpuUsage: process.cpuUsage,
                memoryBytes: process.memoryBytes
            )
        }
        let contributions = contributionTracker.update(observations: observations, observedAt: sampledAt)
        var contributionsByPID: [Int32: ApplicationContribution] = [:]
        for observation in observations {
            let contribution = contributions.first { contribution in
                if let stableID = observation.target?.application.stableIdentifier {
                    return contribution.id == stableID
                }
                return contribution.actionTarget?.process.sampleKey == observation.fallbackIdentity.sampleKey
            }
            contributionsByPID[observation.fallbackIdentity.pid] = contribution
        }

        var resolvedByPID: [Int32: DisplayProcess] = [:]
        let resolveTopN: ([DisplayProcess]) -> [DisplayProcess] = { ranked in
            ranked.map { process in
                if let cached = resolvedByPID[process.pid] {
                    return cached
                }
                let name = process.identity.map { self.nameCache.name(for: $0, fallback: process.name) } ?? process.name
                let resolved = DisplayProcess(
                    pid: process.pid,
                    name: name,
                    cpuUsage: process.cpuUsage,
                    memoryBytes: process.memoryBytes,
                    identity: process.identity,
                    actionTarget: targets[process.pid],
                    contribution: contributionsByPID[process.pid]
                )
                resolvedByPID[process.pid] = resolved
                return resolved
            }
        }

        let resolvedCPU = resolveTopN(cpuRanking)
        let resolvedMemory = resolveTopN(memoryRanking)
        byCpu = resolvedCPU
        byMemory = resolvedMemory

        let (liveAppsCPU, liveAppsMemory) = buildLiveAppEntries(
            rawProcesses: result.raw,
            displays: displays,
            resolvedByPID: resolvedByPID,
            limit: topN
        )
        liveAppsByCpu = liveAppsCPU
        liveAppsByMemory = liveAppsMemory

        let targetRange = recentAttributionRange
        recentQueryGeneration &+= 1
        let queryGen = recentQueryGeneration
        let ranking = await historyStore.queryCPUAttribution(
            range: targetRange,
            now: sampledAt,
            limit: topN
        )
        guard !Task.isCancelled,
              samplingGeneration == generation,
              recentQueryGeneration == queryGen,
              recentAttributionRange == targetRange else {
            return
        }
        recentAppsRanking = enrichRecentRanking(ranking)
    }

    /// 单次遍历将当前帧全部存活进程按应用归因主键聚合为 CPU 瞬时应用榜与内存占用应用榜，并刷新存活进程索引。
    private func buildLiveAppEntries(
        rawProcesses: [ProcessProvider.RawProcess],
        displays: [DisplayProcess],
        resolvedByPID: [Int32: DisplayProcess],
        limit: Int
    ) -> (byCPU: [LiveAppCPUEntry], byMemory: [LiveAppMemoryEntry]) {
        struct LiveAppBucket {
            let key: AppAttributionKey
            var displayName: String
            var bundlePath: String?
            var cpuSum: Double
            var hasKnownCPU: Bool
            var memorySum: UInt64
            var processes: [DisplayProcess]
        }

        var buckets: [AppAttributionKey: LiveAppBucket] = [:]
        var liveIndex: [AppAttributionKey: [DisplayProcess]] = [:]

        for (raw, baseDisplay) in zip(rawProcesses, displays) {
            let process = resolvedByPID[raw.pid] ?? baseDisplay
            let identity = AppAttributionResolver.resolve(
                executablePath: raw.executablePath,
                processName: raw.name,
                ownerUID: raw.actionIdentity?.ownerUID
            )
            liveIndex[identity.key, default: []].append(process)

            if var bucket = buckets[identity.key] {
                if let cpu = process.cpuUsage, cpu.isFinite {
                    bucket.cpuSum = min(1.0, bucket.cpuSum + max(0, cpu))
                    bucket.hasKnownCPU = true
                }
                let (memSum, overflow) = bucket.memorySum.addingReportingOverflow(process.memoryBytes)
                bucket.memorySum = overflow ? .max : memSum
                bucket.processes.append(process)
                if bucket.bundlePath == nil, let path = identity.bundlePath {
                    bucket.bundlePath = path
                }
                buckets[identity.key] = bucket
            } else {
                let known = process.cpuUsage?.isFinite == true
                buckets[identity.key] = LiveAppBucket(
                    key: identity.key,
                    displayName: identity.displayName,
                    bundlePath: identity.bundlePath,
                    cpuSum: known ? min(1.0, max(0, process.cpuUsage ?? 0)) : 0,
                    hasKnownCPU: known,
                    memorySum: process.memoryBytes,
                    processes: [process]
                )
            }
        }

        latestLiveProcessesByAppKey = liveIndex.mapValues { ProcessRowFormatter.sortedByCPU($0) }
        let clampedLimit = max(1, limit)

        let byCPU: [LiveAppCPUEntry] = buckets.values
            .map { bucket in
                let sortedProcesses = ProcessRowFormatter.sortedByCPU(bucket.processes)
                return LiveAppCPUEntry(
                    key: bucket.key,
                    displayName: bucket.displayName,
                    bundlePath: bucket.bundlePath,
                    cpuUsage: bucket.hasKnownCPU ? bucket.cpuSum : nil,
                    memoryBytes: bucket.memorySum,
                    processCount: sortedProcesses.count,
                    processes: sortedProcesses,
                    primaryActionProcess: preferredActionProcess(in: sortedProcesses)
                )
            }
            .sorted { lhs, rhs in
                let lhsCPU = lhs.cpuUsage ?? -1
                let rhsCPU = rhs.cpuUsage ?? -1
                if lhsCPU != rhsCPU { return lhsCPU > rhsCPU }
                if lhs.memoryBytes != rhs.memoryBytes { return lhs.memoryBytes > rhs.memoryBytes }
                return lhs.displayName < rhs.displayName
            }
            .prefix(clampedLimit)
            .map { $0 }

        let byMemory: [LiveAppMemoryEntry] = buckets.values
            .map { bucket in
                let sortedByMem = bucket.processes.sorted { lhs, rhs in
                    if lhs.memoryBytes != rhs.memoryBytes { return lhs.memoryBytes > rhs.memoryBytes }
                    let lhsCPU = lhs.cpuUsage ?? -1
                    let rhsCPU = rhs.cpuUsage ?? -1
                    if lhsCPU != rhsCPU { return lhsCPU > rhsCPU }
                    return lhs.pid < rhs.pid
                }
                return LiveAppMemoryEntry(
                    key: bucket.key,
                    displayName: bucket.displayName,
                    bundlePath: bucket.bundlePath,
                    memoryBytes: bucket.memorySum,
                    cpuUsage: bucket.hasKnownCPU ? bucket.cpuSum : nil,
                    processCount: sortedByMem.count,
                    processes: sortedByMem,
                    primaryActionProcess: preferredActionProcess(in: sortedByMem)
                )
            }
            .sorted { lhs, rhs in
                if lhs.memoryBytes != rhs.memoryBytes { return lhs.memoryBytes > rhs.memoryBytes }
                let lhsCPU = lhs.cpuUsage ?? -1
                let rhsCPU = rhs.cpuUsage ?? -1
                if lhsCPU != rhsCPU { return lhsCPU > rhsCPU }
                return lhs.displayName < rhs.displayName
            }
            .prefix(clampedLimit)
            .map { $0 }

        return (byCPU: byCPU, byMemory: byMemory)
    }

    /// 用当前存活进程快照与内存命令行工作目录台账交叉丰富历史归因结果，标注应用在线状态并关联可处置主实例。
    private func enrichRecentRanking(_ ranking: RecentAppCPURanking) -> RecentAppCPURanking {
        let enrichedEntries = ranking.entries.map { entry -> RecentAppCPUEntry in
            let liveList = latestLiveProcessesByAppKey[entry.key] ?? []
            return entry.enriching(
                isRunningNow: !liveList.isEmpty,
                activeProcesses: liveList,
                primaryActionProcess: preferredActionProcess(in: liveList),
                recentWorkingDirectories: commandLineDirectoryLedger.activities(for: entry.key)
            )
        }
        return RecentAppCPURanking(
            range: ranking.range,
            entries: enrichedEntries,
            observedDuration: ranking.observedDuration,
            otherCPUSeconds: ranking.otherCPUSeconds,
            status: ranking.status
        )
    }

    /// 按需为指定应用的活跃进程列表解析完整 `ProcessActionTarget`，优先选中 `.regular` GUI 主进程。
    ///
    /// 仅在用户点击应用行或「检查与管理…」时执行，避免每帧对非 Top-N 进程产生额外 AppKit 查询开销。
    func resolvedActionProcess(for processes: [DisplayProcess]) -> DisplayProcess? {
        guard !processes.isEmpty else { return nil }
        if let alreadyRegular = processes.first(where: {
            $0.actionTarget?.application.activationPolicy == .regular
        }) {
            return alreadyRegular
        }
        var firstWithTarget = processes.first(where: { $0.actionTarget != nil })
        for process in processes where process.pid > 0 && process.actionTarget == nil {
            guard let identity = latestActionIdentitiesByPID[process.pid],
                  let app = applicationResolver(process.pid) else {
                continue
            }
            let resolved = DisplayProcess(
                pid: process.pid,
                name: process.name,
                cpuUsage: process.cpuUsage,
                memoryBytes: process.memoryBytes,
                identity: process.identity,
                actionTarget: ProcessActionTarget(process: identity, application: app),
                contribution: process.contribution
            )
            if app.activationPolicy == .regular {
                return resolved
            }
            if firstWithTarget == nil {
                firstWithTarget = resolved
            }
        }
        return firstWithTarget ?? processes.first
    }

    /// 从应用名下的存活进程中挑选最适合进入 `ProcessRemediationSheet` 的主实例（优先 GUI `.regular` 应用）。
    private func preferredActionProcess(in processes: [DisplayProcess]) -> DisplayProcess? {
        if let regularGUI = processes.first(where: { $0.actionTarget?.application.activationPolicy == .regular }) {
            return regularGUI
        }
        if let withTarget = processes.first(where: { $0.actionTarget != nil }) {
            return withTarget
        }
        return processes.first
    }
}

#if DEBUG
/// 原生 420×600 QA 宿主的确定性状态。只在显式 `--visual-qa-fixture`
/// 参数下替换展示数据，Release 与普通 Debug 运行仍使用真实 Provider。
enum NetworkInsightsVisualQAFixture {
    static var name: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--visual-qa-fixture") else {
            return nil
        }
        let valueIndex = arguments.index(after: index)
        guard valueIndex < arguments.endIndex else { return "overflow" }
        return arguments[valueIndex].lowercased()
    }

    static var processRows: [DisplayProcess]? {
        guard let name else { return nil }
        switch name {
        case "idle", "unavailable":
            return []
        default:
            var rows: [DisplayProcess] = []
            for index in 0..<10 {
                let rank = index + 1
                let weight = 10 - index
                rows.append(DisplayProcess(
                    pid: Int32(70_000 + index),
                    name: "QA Process \(rank)",
                    cpuUsage: Double(weight) / 100,
                    memoryBytes: UInt64(weight) * 64 * 1_024 * 1_024
                ))
            }
            return rows
        }
    }

    static var networkUsages: [NetworkProcessProvider.Usage]? {
        guard let processRows else { return nil }
        var usages: [NetworkProcessProvider.Usage] = []
        for (index, process) in processRows.enumerated() {
            usages.append(NetworkProcessProvider.Usage(
                pid: process.pid,
                name: process.name,
                downloadBytesPerSecond: Double(80_000 - index * 4_000),
                uploadBytesPerSecond: Double(18_000 - index * 750)
            ))
        }
        return usages
    }

    static var attributionAvailability: NetworkProcessAttributionAvailability? {
        switch name {
        case "unavailable":
            return .unavailable
        case "idle":
            return .ready
        case .some:
            return .ready
        case nil:
            return nil
        }
    }

    static var transferTotals: NetworkRangeTransferTotals? {
        switch name {
        case "unavailable":
            return .empty(.minute, status: .unavailable)
        case "idle":
            return NetworkRangeTransferTotals(
                range: .minute,
                downloadBytes: 0,
                uploadBytes: 0,
                downloadCoveredDuration: 60,
                uploadCoveredDuration: 60,
                status: .complete
            )
        case .some:
            return NetworkRangeTransferTotals(
                range: .minute,
                downloadBytes: 8_720_384,
                uploadBytes: 1_658_880,
                downloadCoveredDuration: 42,
                uploadCoveredDuration: 38,
                status: .partial
            )
        case nil:
            return nil
        }
    }
}
#endif
