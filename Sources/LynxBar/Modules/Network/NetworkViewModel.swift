import Combine
import Foundation

struct NetworkSnapshot: Sendable {
    var downloadBytesPerSecond: Double = 0
    var uploadBytesPerSecond: Double = 0
    /// nil 表示这一 tick 主接口不存在，或字节计数不可用；不得显示成 0。
    var totalDownloaded: UInt64?
    var totalUploaded: UInt64?
    var interfaces: [NetworkProvider.Interface] = []
    var primaryInterface: NetworkProvider.Interface?
    var publicIP: String?
    var publicIPIsCached = false

    /// 当前处于活跃状态且已分配可路由地址（排除 `fe80::/10` 链路本地 IPv6 与 `169.254.*` 自动链路地址）的 VPN 隧道接口列表。
    var activeVPNInterfaces: [NetworkProvider.Interface] {
        interfaces.filter { interface in
            interface.kind == .vpn
                && interface.isUp
                && interface.isRunning
                && (Self.isRoutableIPv4(interface.ipv4) || Self.isRoutableIPv6(interface.ipv6))
        }
    }

    /// 判断 IPv4 地址是否为可路由的非链路本地 / 非回环地址（用于排除未激活隧道的无效地址）。
    static func isRoutableIPv4(_ address: String?) -> Bool {
        guard let trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        return !trimmed.hasPrefix("169.254.")
            && !trimmed.hasPrefix("127.")
            && trimmed != "0.0.0.0"
    }

    /// 判断 IPv6 地址是否为可路由的非链路本地（`fe80::/10`）/ 非回环地址，防止 macOS 系统常驻 `utun0–3` 产生误报。
    static func isRoutableIPv6(_ address: String?) -> Bool {
        guard var trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return false
        }
        if let scopeIndex = trimmed.firstIndex(of: "%") {
            trimmed = String(trimmed[..<scopeIndex])
        }
        guard !trimmed.isEmpty, trimmed != "::", trimmed != "::1" else { return false }
        // RFC 4291 链路本地地址前缀为 fe80::/10（首段 16 进制落在 fe80...febf）。
        if trimmed.hasPrefix("fe8")
            || trimmed.hasPrefix("fe9")
            || trimmed.hasPrefix("fea")
            || trimmed.hasPrefix("feb") {
            return false
        }
        return true
    }
}

@MainActor
final class NetworkViewModel: ObservableObject, DemandDrivenModule, ScheduledWakeRefreshable {
    static let allowedRanges: [HistoryRange] = [.minute, .hour, .fiveHours, .day]

    @Published private(set) var snapshot = NetworkSnapshot()
    /// 最近一次数值采样提交的来源时间（UTC Date）；nil 为尚未采样。
    /// 仅真实采样路径更新，未知快照也提交以隐藏旧值。历史、范围、压力或
    /// 展示元数据的发布不能延长 freshness；写入前必须先安装对应 snapshot。
    @Published private(set) var lastNumericSampleAt: Date?
    @Published private(set) var selectedRange: HistoryRange = .minute
    @Published private(set) var downHistoryResult = MetricHistoryResult.empty(.minute)
    @Published private(set) var upHistoryResult = MetricHistoryResult.empty(.minute)
    @Published private(set) var downRecentHistory = MetricHistoryResult.empty(.minute)
    @Published private(set) var upRecentHistory = MetricHistoryResult.empty(.minute)
    @Published private(set) var selectedTransferTotals =
        NetworkRangeTransferTotals.empty(.minute)
    @Published private(set) var processTraffic: [NetworkProcessProvider.Usage] = []
    @Published private(set) var processAttributionAvailability:
        NetworkProcessAttributionAvailability = .collecting
    /// 当前网络进程榜单的排序维度（在全量活跃进程上先排序再截断 Top N，避免高上传进程被总速率截断遗漏）。
    @Published private(set) var processSortMode: NetworkProcessSortMode = .all
    /// 当前网络进程归因会话建立首个基线的起始时刻；重置归因时同步清空。
    @Published private(set) var processAttributionSessionStartedAt: Date?
    /// 指示当前是否有公网 IP 查询在途，供网络详情页手动刷新按钮呈现状态。
    @Published private(set) var isRefreshingPublicIP = false

    var downHistory: [Double] { downHistoryResult.points.map(\.value) }
    var upHistory: [Double] { upHistoryResult.points.map(\.value) }

    /// 计算选定时间窗内下载与上传历史曲线的有效峰值速率（字节/秒）；无有效有限样本时对应方向返回 `nil`。
    static func peakRates(
        down: MetricHistoryResult,
        up: MetricHistoryResult
    ) -> (download: Double?, upload: Double?) {
        let peakDown = down.points.lazy.map(\.value).filter { $0.isFinite && $0 >= 0 }.max()
        let peakUp = up.points.lazy.map(\.value).filter { $0.isFinite && $0 >= 0 }.max()
        return (peakDown, peakUp)
    }

    private let settings: Settings
    private let defaults: UserDefaults
    private let historyStore: MetricHistoryStore
    private let networkSampler: @Sendable () async -> NetworkProvider.RawCounters
    private let processSampler: @Sendable () async -> NetworkProcessProvider.Snapshot
    private let publicIPFetcher: @Sendable () async -> String?
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private let nameCache: ProcessDisplayNameCache
    private var previousIn: UInt64 = 0
    private var previousOut: UInt64 = 0
    private var previousInterfaceName: String?
    private var previousCounterAt: Date?
    private var lastPublicIPFetch = Date.distantPast
    private var lastManualPublicIPRefreshAt: Date?
    private var publicIPFetchGeneration: UInt64 = 0
    private var publicIPRefreshInterval: ScheduledRefreshInterval
    private var processAttributionTracker = NetworkProcessAttributionTracker()
    private var task: Task<Void, Never>?
    private var processAttributionTask: Task<(NetworkProcessProvider.Snapshot, Date), Never>?
    private var showPublicIPObservation: AnyCancellable?
    /// 仅由 `clearHistoryState()` 递增的清空代次，阻止清空前在途采样或选窗查询覆写已清空的曲线。
    private var historyClearGeneration: UInt64 = 0
    /// 仅由 `selectRange(_:)` / `clearHistoryState()` 递增的选窗代次，防止并发 `selectRange` 乱序回写。
    private var rangeSelectionGeneration: UInt64 = 0
    private var publicIPRefreshObservation: AnyCancellable?
    /// networkProcessAttribution 是独立于 network 本身的 demand（只有 Network
    /// 面板打开才 acquire）；network 常驻于 overviewHealth，因此 nettop 归因
    /// 不能只靠 `startSampling()`/`stopSampling()` 控制，否则面板关闭后
    /// nettop 仍会随基础网络采样每 3 秒 fork 一次。
    private var attributionDemanded = false
    #if DEBUG
    /// 仅供测试注入（Task D.4 撕裂读回归测试）：非 nil 时，`refreshHistoryViews`
    /// 会在下行历史查询完成、发起上行历史查询之前，把这个值直接写入
    /// `selectedRange`（绕开 `selectRange(_:)` 的异步重查询逻辑，避免引入
    /// 与本次验证无关的竞态），随后立即清空，保证每轮采样最多生效一次。
    ///
    /// 用于确定性地重现"历史查询期间 `selectedRange` 被重入改写"这个前提
    /// 条件——`MetricHistoryStore` 两次 actor 调用之间的挂起窗口极窄，真实
    /// 调度竞争去命中这个窗口不可靠（flaky），因此用这个显式注入点代替。
    /// 生产路径永远不设置它。见 `NetworkViewModelTests.swift`。
    var downloadQueryInterleavedRangeForTesting: HistoryRange?
    #endif

    static let publicIPOnOpenCooldown: TimeInterval = 60
    static let publicIPManualThrottle: TimeInterval = 5
    private static let publicIPCacheKey = "network.publicIP.cache"
    static let processAttributionRefreshInterval: TimeInterval = 3

    /// Initializes the network view model, binding public IP caching to `defaults ?? settings.defaults`
    /// and clearing cached IP data whenever `settings.showPublicIP` is disabled.
    init(
        settings: Settings,
        defaults: UserDefaults? = nil,
        historyStore: MetricHistoryStore = .shared,
        networkSampler: (@Sendable () async -> NetworkProvider.RawCounters)? = nil,
        processSampler: (@Sendable () async -> NetworkProcessProvider.Snapshot)? = nil,
        sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        now: (@Sendable () -> Date)? = nil,
        nameCache: ProcessDisplayNameCache = .shared,
        publicIPFetcher: (@Sendable () async -> String?)? = nil
    ) {
        self.settings = settings
        let resolvedDefaults = defaults ?? settings.defaults
        self.defaults = resolvedDefaults
        self.historyStore = historyStore
        self.nameCache = nameCache
        self.networkSampler = networkSampler ?? {
            await Task.detached { NetworkProvider.readCounters() }.value
        }
        self.processSampler = processSampler ?? {
            await Task.detached { NetworkProcessProvider.sample() }.value
        }
        self.publicIPFetcher = publicIPFetcher ?? {
            await NetworkProvider.fetchPublicIP()
        }
        self.sleeper = sleeper ?? { interval in
            try await Task.sleep(for: .seconds(interval))
        }
        self.now = now ?? { Date() }
        self.publicIPRefreshInterval = settings.publicIPRefreshInterval
        if settings.showPublicIP {
            snapshot.publicIP = resolvedDefaults.string(forKey: Self.publicIPCacheKey)
            snapshot.publicIPIsCached = snapshot.publicIP != nil
        } else {
            resolvedDefaults.removeObject(forKey: Self.publicIPCacheKey)
            snapshot.publicIP = nil
            snapshot.publicIPIsCached = false
        }
        self.showPublicIPObservation = settings.$showPublicIP
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] enabled in
                guard let self, !enabled else { return }
                self.clearPublicIPCache()
            }
        self.publicIPRefreshObservation = settings.$publicIPRefreshInterval
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                self?.publicIPRefreshInterval = interval
                self?.refreshPublicIPIfDue()
            }
    }

    func startSampling() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = SamplingPolicy.liveInterval(self.settings.updateInterval)
                guard await self.sampleOnce() else { return }
                do {
                    try await self.sleeper(interval)
                } catch {
                    return
                }
            }
        }
    }

    /// 单次采样的编排入口。返回 `false` 表示归因等待期间外层任务已被取消，
    /// 调用方须立即终止整个采样循环（不再刷新公网 IP、不再进入下一轮
    /// sleep）——与原先内联在 `while` 循环里的 `return` 语义一致。
    private func sampleOnce() async -> Bool {
        let attribution = beginProcessAttributionIfNeeded()
        let (snapshot, transfer, timestamp) = await sampleInterfaceCounters()
        await recordHistory(snapshot: snapshot, transfer: transfer, at: timestamp)
        await refreshHistoryViews(at: timestamp)
        guard await finishProcessAttribution(attribution) else { return false }
        refreshPublicIPIfDue()
        return true
    }

    private func beginProcessAttributionIfNeeded() -> Task<
        (NetworkProcessProvider.Snapshot, Date),
        Never
    >? {
        let attemptTimestamp = now()
        let shouldSampleProcesses = attributionDemanded
            && processAttributionTracker.beginAttempt(
                at: attemptTimestamp,
                minimumInterval: Self.processAttributionRefreshInterval
            )
        guard shouldSampleProcesses else { return nil }
        let attributionTask = Task {
            let processSnapshot = await self.processSampler()
            // 速率分母必须截止到 nettop 快照真正完成的时刻，不能包含后续
            // 历史查询与磁盘 actor 等待，否则系统繁忙时会低估进程流量。
            return (processSnapshot, self.now())
        }
        processAttributionTask = attributionTask
        return attributionTask
    }

    private func sampleInterfaceCounters() async -> (
        snapshot: NetworkSnapshot,
        transfer: NetworkTransferDelta?,
        timestamp: Date
    ) {
        let prevIn = self.previousIn
        let prevOut = self.previousOut
        let previousName = self.previousInterfaceName
        let previousCounterAt = self.previousCounterAt

        let raw = await networkSampler()
        let timestamp = now()

        var next = NetworkSnapshot()
        next.totalDownloaded = raw.totalIn
        next.totalUploaded = raw.totalOut
        next.interfaces = raw.interfaces
        next.primaryInterface = raw.primaryInterface
        next.publicIP = snapshot.publicIP
        next.publicIPIsCached = snapshot.publicIPIsCached

        let interfaceName = raw.primaryInterface?.name
        // 计数不可用（sysctl 整体失败，或这一 tick 恰好没读到主接口）时
        // raw.totalIn/totalOut 是 nil，拿不到真实的 currentIn/currentOut，
        // 绝不能拿 0 顶替去调用 between()——那会把「不知道」误算成
        // 「掉到了 0」，下一 tick 再算出虚假的巨量 delta。
        var transfer: NetworkTransferDelta?
        if let currentIn = raw.totalIn, let currentOut = raw.totalOut {
            transfer = NetworkTransferDelta.between(
                currentInterfaceName: interfaceName,
                currentIn: currentIn,
                currentOut: currentOut,
                currentAt: timestamp,
                previousInterfaceName: previousName,
                previousIn: prevIn,
                previousOut: prevOut,
                previousAt: previousCounterAt
            )
        }
        if let transfer {
            if let downloadBytes = transfer.downloadBytes {
                next.downloadBytesPerSecond = Double(downloadBytes) / transfer.duration
            }
            if let uploadBytes = transfer.uploadBytes {
                next.uploadBytesPerSecond = Double(uploadBytes) / transfer.duration
            }
        }
        // 同样的原因：这一 tick 计数不可用时不能把它悄悄存成基线，否则
        // 下一 tick 恢复正常读数后会拿这个假基线算出虚假尖峰。让基线
        // 整体作废（previousInterfaceName/previousCounterAt 一起置
        // nil），与「主接口不存在」复用同一条降级路径。
        if let currentIn = raw.totalIn, let currentOut = raw.totalOut, let interfaceName {
            self.previousIn = currentIn
            self.previousOut = currentOut
            self.previousInterfaceName = interfaceName
            self.previousCounterAt = timestamp
        } else {
            self.previousInterfaceName = nil
            self.previousCounterAt = nil
        }
        snapshot = next
        lastNumericSampleAt = timestamp

        return (next, transfer, timestamp)
    }

    private func recordHistory(
        snapshot: NetworkSnapshot,
        transfer: NetworkTransferDelta?,
        at timestamp: Date
    ) async {
        if let transfer {
            await historyStore.recordNetworkTransfer(transfer)
        }
        await historyStore.record(
            .networkDownload,
            value: snapshot.downloadBytesPerSecond,
            at: timestamp
        )
        await historyStore.record(
            .networkUpload,
            value: snapshot.uploadBytesPerSecond,
            at: timestamp
        )
    }

    /// 三次查询（down/up/totals）保持串行 await，不改成 `async let` 并发——
    /// D.3 判断过这个改动会顺带消除下面这个撕裂读，属于行为变化而非纯
    /// 重构，因此没有夹带（详见 Task D.3 报告）。
    ///
    /// 撕裂读修复（Task D.4）：`selectedRange` 在这里只读一次并锁进局部
    /// 变量 `range`，后续所有查询与 `.minute` 判断都用这个局部值，不再
    /// 逐次重读 `selectedRange`。原因：`selectRange(_:)` 会在 MainActor 的
    /// 挂起点之间改写 `selectedRange`；如果这里跨多个 await 点反复读取，
    /// 用户在这几次查询之间切换时间范围，会让 down/up/totals 拿到不同的
    /// range，导致上下行图表的时间轴不一致。回归测试见
    /// `NetworkViewModelTests.testRefreshHistoryViewsLocksRangeAgainstMidFlightSelectRange`。
    private func refreshHistoryViews(at timestamp: Date) async {
        let range = selectedRange
        let clearGen = historyClearGeneration
        let down = await historyStore.query(
            .networkDownload,
            range: range,
            now: timestamp
        )
        #if DEBUG
        if let interleavedRange = downloadQueryInterleavedRangeForTesting {
            downloadQueryInterleavedRangeForTesting = nil
            selectedRange = interleavedRange
        }
        #endif
        let up = await historyStore.query(
            .networkUpload,
            range: range,
            now: timestamp
        )
        let transferTotals = await historyStore.queryNetworkTransfers(
            range: range,
            now: timestamp
        )
        guard historyClearGeneration == clearGen else { return }
        downHistoryResult = down
        upHistoryResult = up
        selectedTransferTotals = presentableTransferTotals(transferTotals)
        if range == .minute {
            downRecentHistory = down
            upRecentHistory = up
        } else {
            let downRecent = await historyStore.query(
                .networkDownload,
                range: .minute,
                now: timestamp
            )
            let upRecent = await historyStore.query(
                .networkUpload,
                range: .minute,
                now: timestamp
            )
            guard historyClearGeneration == clearGen else { return }
            downRecentHistory = downRecent
            upRecentHistory = upRecent
        }
    }

    /// 返回 `false` 表示归因等待期间外层采样任务已被取消。
    private func finishProcessAttribution(
        _ attributionTask: Task<(NetworkProcessProvider.Snapshot, Date), Never>?
    ) async -> Bool {
        guard let attributionTask else { return true }
        let (processSnapshot, sampledAt) = await attributionTask.value
        processAttributionTask = nil
        guard !Task.isCancelled else {
            processAttributionTracker.cancelAttempt()
            return false
        }
        processAttributionTracker.finish(processSnapshot, at: sampledAt)
        publishProcessAttribution()
        return true
    }

    /// Schedules a public IP lookup when `settings.showPublicIP` is enabled and the configured
    /// scheduled refresh interval has elapsed, guarding completion with both the opt-in flag
    /// and a monotonic generation token so stale pre-opt-out responses cannot commit after rapid re-enabling.
    private func refreshPublicIPIfDue() {
        guard settings.showPublicIP,
              let intervalSeconds = publicIPRefreshInterval.seconds else {
            return
        }
        if now().timeIntervalSince(lastPublicIPFetch) > intervalSeconds {
            triggerPublicIPFetch()
        }
    }

    /// Triggers an explicit user-initiated public IP lookup with 5-second anti-spam throttling and single-flight deduplication.
    func refreshPublicIPNow() {
        guard settings.showPublicIP, !isRefreshingPublicIP else { return }
        let currentTime = now()
        if let lastManual = lastManualPublicIPRefreshAt {
            let elapsed = currentTime.timeIntervalSince(lastManual)
            if elapsed >= 0, elapsed < Self.publicIPManualThrottle {
                return
            }
        }
        lastManualPublicIPRefreshAt = currentTime
        triggerPublicIPFetch()
    }

    /// Refreshes the public IP after macOS wakes from sleep when opt-in and the configured scheduled interval has elapsed.
    func refreshAfterSystemWakeIfDue() {
        guard settings.showPublicIP,
              let intervalSeconds = publicIPRefreshInterval.seconds else {
            return
        }
        if now().timeIntervalSince(lastPublicIPFetch) >= intervalSeconds {
            triggerPublicIPFetch()
        }
    }

    /// Starts a single-flight public IP lookup bound to the current `publicIPFetchGeneration`.
    private func triggerPublicIPFetch() {
        guard settings.showPublicIP, !isRefreshingPublicIP else { return }
        lastPublicIPFetch = now()
        isRefreshingPublicIP = true
        let generation = publicIPFetchGeneration
        let fetcher = publicIPFetcher
        Task { @MainActor [weak self] in
            let ip = await fetcher()
            guard let self,
                  self.publicIPFetchGeneration == generation else {
                return
            }
            self.isRefreshingPublicIP = false
            guard self.settings.showPublicIP, let ip else {
                return
            }
            self.applyPublicIP(ip)
        }
    }

    /// Clears persisted and in-memory public IP cache upon user opt-out, resets the fetch
    /// cooldown (`lastPublicIPFetch = .distantPast`) for immediate re-fetch upon re-enabling,
    /// and increments `publicIPFetchGeneration` to invalidate any in-flight pre-opt-out lookup.
    private func clearPublicIPCache() {
        publicIPFetchGeneration &+= 1
        lastPublicIPFetch = .distantPast
        lastManualPublicIPRefreshAt = nil
        isRefreshingPublicIP = false
        defaults.removeObject(forKey: Self.publicIPCacheKey)
        snapshot.publicIP = nil
        snapshot.publicIPIsCached = false
    }

    /// HTTPS 完成后的展示/缓存提交。公网 IP 不属于网卡数值采样，即使
    /// 同一个值重复发布，也不得更新 lastNumericSampleAt。
    func applyPublicIP(_ ip: String) {
        snapshot.publicIP = ip
        snapshot.publicIPIsCached = false
        defaults.set(ip, forKey: Self.publicIPCacheKey)
    }

    func selectRange(_ range: HistoryRange) {
        guard Self.allowedRanges.contains(range) else { return }
        selectedRange = range
        rangeSelectionGeneration &+= 1
        let selectionGen = rangeSelectionGeneration
        let clearGen = historyClearGeneration
        Task { [weak self] in
            guard let self else { return }
            let timestamp = self.now()
            async let down = self.historyStore.query(
                .networkDownload,
                range: range,
                now: timestamp
            )
            async let up = self.historyStore.query(
                .networkUpload,
                range: range,
                now: timestamp
            )
            async let totals = self.historyStore.queryNetworkTransfers(
                range: range,
                now: timestamp
            )
            let resolvedDown = await down
            let resolvedUp = await up
            let resolvedTotals = await totals
            guard self.historyClearGeneration == clearGen,
                  self.rangeSelectionGeneration == selectionGen,
                  self.selectedRange == range else {
                return
            }
            self.downHistoryResult = resolvedDown
            self.upHistoryResult = resolvedUp
            self.selectedTransferTotals = self.presentableTransferTotals(resolvedTotals)
        }
    }

    /// 响应 Settings 清空本地历史，立即重置上下行趋势、Overview 60 秒网络曲线与窗口累计流量，并使在途旧查询失效。
    func clearHistoryState() {
        historyClearGeneration &+= 1
        rangeSelectionGeneration &+= 1
        downHistoryResult = .empty(selectedRange)
        upHistoryResult = .empty(selectedRange)
        downRecentHistory = .empty(.minute)
        upRecentHistory = .empty(.minute)
        selectedTransferTotals = presentableTransferTotals(.empty(selectedRange))
    }

    func stopSampling() {
        task?.cancel()
        task = nil
        processAttributionTask?.cancel()
        processAttributionTask = nil
        processAttributionTracker.cancelAttempt()
    }

    /// 由 `.networkProcessAttribution` demand 驱动，与 `startSampling()`/
    /// `stopSampling()` 相互独立：network 常驻时也可能没有归因 demand。
    ///
    /// 必须重置 tracker：`finish()` 算速率用 `bytesDelta / (now -
    /// lastSuccessAt)`，分母没有上限。面板关闭期间 network 因 overviewHealth
    /// 继续跑，但归因不跑，`lastSuccessAt` 会停留在关闭前最后一次成功采样的
    /// 时间戳；重开面板后如果不重置，第一次成功采样会用「关闭时长」做分母，
    /// 把这段时间累积的字节数稀释成一个错误的速率值显示出来。重置后
    /// `lastSuccessAt` 为 nil，第一次成功采样走 `.collecting` 分支（不产出
    /// 具体数值），第二次才产出真实速率——这是 tracker 本来就有的冷启动
    /// 语义，与 App 首次启动时一致。
    func startAttribution() {
        processAttributionTracker = NetworkProcessAttributionTracker()
        processAttributionSessionStartedAt = nil
        processTraffic = []
        processAttributionAvailability = .collecting
        attributionDemanded = true
        // 当公网 IP 定时更新设为 `.off`（仅打开时刷新）且用户开启了公网 IP 时，
        // 每次打开网络页面按 60 秒冷却触发一次最新公网 IP 查询。
        if settings.showPublicIP,
           !publicIPRefreshInterval.isEnabled,
           now().timeIntervalSince(lastPublicIPFetch) >= Self.publicIPOnOpenCooldown {
            triggerPublicIPFetch()
        }
    }

    /// 切换网络进程榜单的排序维度，立即基于全量活跃进程重新排序并仅对最终 Top N 解析展示名。
    func selectProcessSortMode(_ mode: NetworkProcessSortMode) {
        guard processSortMode != mode else { return }
        processSortMode = mode
        if processAttributionTracker.availability == .ready {
            publishProcessAttribution()
        }
    }

    /// 查询详情弹窗正在查看的进程在本会话内的最新读数（活跃时带实时速率，空闲存活时回落 `0 B/s` 并保留累计总量，已退出返回 `nil`）。
    func liveSessionUsage(
        for usage: NetworkProcessProvider.Usage
    ) -> NetworkProcessProvider.Usage? {
        guard let latest = processAttributionTracker.sessionUsage(
            pid: usage.pid,
            rawProcessName: usage.rawProcessName
        ) else {
            return nil
        }
        return latest.replacingName(
            with: nameCache.name(forPID: latest.pid, fallback: usage.name)
        )
    }

    /// 只停止后续新的 nettop 尝试；已积累的 `processTraffic`/
    /// `processAttributionAvailability` 不清空（与 `stopSampling()` 的
    /// “不清空历史”原则一致）。
    func stopAttribution() {
        attributionDemanded = false
    }

    /// 先按 `processSortMode` 对全量活跃进程排序并 `prefix(topN)`，再解析最终 Top N 的展示名，
    /// 既避免只对预截断切片排序导致高上传/高下载进程被埋没，也把 `NSRunningApplication` 查表成本严格控制在 Top N 内。
    private func publishProcessAttribution() {
        processAttributionAvailability = processAttributionTracker.availability
        processAttributionSessionStartedAt = processAttributionTracker.sessionStartedAt
        let ranked = NetworkProcessProvider.sorted(
            processAttributionTracker.usages,
            by: processSortMode
        )
        processTraffic = ranked.prefix(settings.processTopN).map { usage in
            usage.replacingName(with: nameCache.name(forPID: usage.pid, fallback: usage.name))
        }
    }

    private func presentableTransferTotals(
        _ totals: NetworkRangeTransferTotals
    ) -> NetworkRangeTransferTotals {
        snapshot.primaryInterface == nil
            ? totals.markingUnavailableWhenEmpty()
            : totals
    }
}
