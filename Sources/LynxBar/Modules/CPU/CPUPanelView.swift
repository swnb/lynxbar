import SwiftUI

/// CPU 下半区双分布视角切换：近期一段时间大头应用分布 vs 此刻瞬时分布。
enum CPUDistributionMode: String, CaseIterable, Hashable {
    case recent = "Recent"
    case live = "Live"
}

/// 此刻瞬时视图下的粒度切换：按应用聚合 vs 按单 PID。
enum CPULiveGrouping: String, CaseIterable, Hashable {
    case apps = "Apps"
    case pids = "PIDs"
}

struct CPUPanelView: View {
    @ObservedObject var viewModel: CPUViewModel
    @ObservedObject var processViewModel: ProcessViewModel
    @ObservedObject private var settings = Settings.shared
    var remediationContextProvider: @MainActor () -> ProcessRemediationContext
    var thermalSnapshot: ThermalSnapshot?
    var onOpenSettings: (() -> Void)?

    @StateObject private var sessionState: DashboardSessionState
    @State private var selectedRecentApp: RecentAppCPUEntry?
    @State private var selectedLiveProcess: DisplayProcess?

    /// 创建 CPU 详情页，支持注入长生命周期 `DashboardSessionState` 以跨关窗与切页保留「近期/实时」及「应用/PID」视角。
    init(
        viewModel: CPUViewModel,
        processViewModel: ProcessViewModel,
        remediationContextProvider: @escaping @MainActor () -> ProcessRemediationContext = { .inspectionOnly },
        thermalSnapshot: ThermalSnapshot? = nil,
        onOpenSettings: (() -> Void)? = nil,
        sessionState: DashboardSessionState? = nil
    ) {
        self.viewModel = viewModel
        self.processViewModel = processViewModel
        self.remediationContextProvider = remediationContextProvider
        self.thermalSnapshot = thermalSnapshot
        self.onOpenSettings = onOpenSettings
        _sessionState = StateObject(wrappedValue: sessionState ?? DashboardSessionState())
    }

    private var distributionMode: CPUDistributionMode {
        sessionState.cpuDistributionMode
    }

    private var liveGrouping: CPULiveGrouping {
        sessionState.cpuLiveGrouping
    }

    /// 此刻瞬时按 PID 排序的实时进程列表（兼容 DEBUG QA fixture）。
    private var liveProcesses: [DisplayProcess] {
#if DEBUG
        if let rows = NetworkInsightsVisualQAFixture.processRows {
            return rows
        }
#endif
        return processViewModel.byCpu
    }

    /// 此刻瞬时按应用聚合的实时列表。
    private var liveApps: [LiveAppCPUEntry] {
        processViewModel.liveAppsByCpu
    }

    /// 与顶部时间窗口联动的近期大头应用归因结果。
    private var recentRanking: RecentAppCPURanking {
        processViewModel.recentAppsRanking
    }

    private var coreUsages: [Double] {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--visual-qa-core-gauges") {
            return CoreGaugeVisualQAFixture.usages
        }
#endif
        return viewModel.snapshot.perCoreUsage
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                headerRow
                heroCard
                trendCard
                dualDistributionCard
                coresCard
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .onAppear {
            processViewModel.selectRecentAttributionRange(viewModel.selectedRange)
        }
        .sheet(item: $selectedRecentApp) { entry in
            CPUAppAttributionSheet(
                entry: entry,
                range: recentRanking.range,
                observedDuration: recentRanking.observedDuration,
                remediationContextProvider: remediationContextProvider,
                resolveActionProcess: { processViewModel.resolvedActionProcess(for: $0) }
            )
        }
        .sheet(item: $selectedLiveProcess) { process in
            ProcessRemediationSheet(
                process: process,
                contextProvider: remediationContextProvider
            )
        }
    }

    /// 顶部标题与联动的时间窗口选择器：同时驱动趋势图与近期大头应用排行。
    private var headerRow: some View {
        HStack {
            Label("CPU", systemImage: "cpu")
                .font(Theme.Font.title2.weight(.bold))
                .foregroundStyle(Theme.cpu)
            Spacer()
            RangePicker(
                ranges: CPUViewModel.allowedRanges,
                selection: viewModel.selectedRange,
                select: { range in
                    viewModel.selectRange(range)
                    processViewModel.selectRecentAttributionRange(range)
                }
            )
        }
        .frame(height: 28)
    }

    /// 系统瞬时总 CPU 摘要、热节流显性徽标与核心拓扑/Load/Uptime 上下文。
    private var heroCard: some View {
        V2Card(accentTint: heroAccentTint) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(Formatters.percent(viewModel.snapshot.usage))
                            .font(Theme.Font.metricValue.weight(.bold))
                            .foregroundStyle(Theme.cpu)
                            .monospacedDigit()
                            .lynxNumericTransition()
                        Text(cpuState)
                            .font(Theme.Font.callout.weight(.semibold))
                            .foregroundStyle(cpuStateColor)
                    }
                    if let thermalBadge = elevatedThermalBadge {
                        HStack(spacing: 4) {
                            HStack(spacing: 4) {
                                Image(systemName: "flame.fill")
                                    .font(Theme.Font.micro.weight(.semibold))
                                    .accessibilityHidden(true)
                                Text(thermalBadge.text)
                                    .font(Theme.Font.micro.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(thermalBadge.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(thermalBadge.color.opacity(0.14))
                            .clipShape(Capsule(style: .continuous))
                            .help(NSLocalizedString("macOS may reduce performance to manage heat.", comment: ""))

                            MetricHelpBadge(topic: .thermalState, tint: thermalBadge.color)
                        }
                    }
                }

                Spacer(minLength: 6)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(coreSummaryText)
                        .font(Theme.Font.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .monospacedDigit()
                    HStack(spacing: 3) {
                        Text(
                            String(
                                format: NSLocalizedString("Load %.2f · Up %@", comment: ""),
                                viewModel.snapshot.loadAverage.one,
                                Formatters.duration(viewModel.snapshot.uptime)
                            )
                        )
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                        .monospacedDigit()
                        .lineLimit(1)
                        MetricHelpBadge(topic: .cpuLoadAverage, tint: Theme.cpu)
                    }
                }
                .help(systemContextTooltip)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: 54)
        }
    }

    /// 选定时间窗口的系统整体 CPU 历史趋势卡。
    private var trendCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: V2LayoutPolicy.chartHeaderToPlot) {
                IconSectionHeader(
                    systemName: "chart.xyaxis.line",
                    title: "Usage trend",
                    tint: Theme.cpu,
                    accessibilityLabel: "Total CPU usage"
                ) {
                    if let status = visibleHistoryStatus(viewModel.historyResult) {
                        Text(status)
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.mutedInk)
                    }
                }
                PercentHistoryChart(
                    result: viewModel.historyResult,
                    color: Theme.cpu
                )
            }
            .padding(8)
            .frame(height: 128)
        }
    }

    /// 下半区双分布归因卡：在「近期大头应用（联动 RangePicker）」与「此刻瞬时（按应用/PID）」之间清晰切换。
    private var dualDistributionCard: some View {
        V2Card {
            VStack(spacing: 0) {
                IconSectionHeader(
                    systemName: distributionMode == .recent ? "clock.arrow.circlepath" : "bolt.fill",
                    title: distributionMode == .recent ? "Recent top apps" : "Live processes",
                    tint: Theme.cpu,
                    accessibilityLabel: distributionMode == .recent
                        ? "Recent top CPU apps"
                        : "Live CPU processes"
                ) {
                    LynxSegmentedPill(
                        options: CPUDistributionMode.allCases,
                        selection: distributionMode,
                        title: { $0.rawValue },
                        minItemWidth: 46,
                        itemHeight: 20,
                        onSelect: { sessionState.cpuDistributionMode = $0 }
                    )
                }
                .padding(.horizontal, 10)
                .frame(height: 30)

                Divider().overlay(Theme.divider)

                if distributionMode == .recent {
                    recentTopAppsContent
                } else {
                    liveDistributionContent
                }
            }
        }
    }

    /// 分布 B：最近一段时间大头应用分布（含诚实观测覆盖度提示、累计 CPU 时间与窗口均值）。
    private var recentTopAppsContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(recentCoverageSubtitle)
                    .font(Theme.Font.micro.weight(.medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                Spacer(minLength: 4)
                RankingOverflowHint(
                    rowCount: recentRanking.entries.count,
                    visibleRowCount: 4
                )
            }
            .padding(.horizontal, 10)
            .frame(height: 22)

            Divider().overlay(Theme.divider)

            if recentRanking.entries.isEmpty {
                VStack(spacing: 8) {
                    Text(LocalizedStringKey(recentEmptyMessageKey))
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.mutedInk)
                        .multilineTextAlignment(.center)
                    if !settings.cpuAttributionInterval.isEnabled,
                       recentRanking.range != .minute,
                       let onOpenSettings {
                        LynxActionPillButton(
                            title: "Open Settings",
                            tint: Theme.selection,
                            action: onOpenSettings
                        )
                    }
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, minHeight: 112)
            } else {
                ScrollableProcessRanking(
                    rowCount: recentRanking.entries.count,
                    visibleRowCount: 4,
                    rowHeight: 34
                ) {
                    ForEach(recentRanking.entries) { entry in
                        RecentAppCPURow(entry: entry) {
                            selectedRecentApp = entry
                        }
                        Divider().overlay(Theme.divider)
                    }
                }
            }
        }
    }

    /// 分布 A：此刻瞬时活跃排行（支持按应用聚合或按 PID 精确查杀，明确标注 Live now 避免与历史窗口混淆）。
    private var liveDistributionContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Live now")
                    .font(Theme.Font.micro.weight(.medium))
                    .foregroundStyle(Theme.secondaryInk)
                Spacer(minLength: 4)
                RankingOverflowHint(
                    rowCount: liveGrouping == .apps ? liveApps.count : liveProcesses.count,
                    visibleRowCount: 4
                )
                HStack(spacing: 4) {
                    LynxSegmentedPill(
                        options: CPULiveGrouping.allCases,
                        selection: liveGrouping,
                        title: { $0.rawValue },
                        minItemWidth: 38,
                        itemHeight: 18,
                        onSelect: { sessionState.cpuLiveGrouping = $0 }
                    )
                    MetricHelpBadge(topic: .processPIDs, tint: Theme.cpu)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 24)

            Divider().overlay(Theme.divider)

            if liveGrouping == .apps {
                if liveApps.isEmpty {
                    Text("Collecting process samples…")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.mutedInk)
                        .frame(maxWidth: .infinity, minHeight: 112)
                } else {
                    ScrollableProcessRanking(
                        rowCount: liveApps.count,
                        visibleRowCount: 4,
                        rowHeight: 28
                    ) {
                        ForEach(liveApps) { app in
                            LiveAppCPURow(entry: app) {
                                if let target = processViewModel.resolvedActionProcess(for: app.processes)
                                    ?? app.primaryActionProcess
                                    ?? app.processes.first {
                                    selectedLiveProcess = target
                                }
                            }
                            Divider().overlay(Theme.divider)
                        }
                    }
                }
            } else {
                DualMetricProcessTable(
                    processes: liveProcesses,
                    visibleRowCount: 4,
                    headerHeight: 16,
                    rowHeight: 24,
                    remediationContextProvider: remediationContextProvider
                )
            }
        }
    }

    /// 瞬时核心分布卡：当 `IODeviceTree` 与 `sysctl` 交叉验证通过时按 P-Core / E-Core 分组展示，否则降级为统一核心网格。
    private var coresCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 5) {
                IconSectionHeader(
                    systemName: "square.grid.3x3.fill",
                    title: "Cores",
                    tint: Theme.cpu,
                    accessibilityLabel: "Logical cores"
                ) {
                    Text("Live now")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                }

                if canShowClusteredCores {
                    ClusteredCoreDistribution(
                        usages: coreUsages,
                        coreKinds: viewModel.snapshot.topology.coreKindsByIndex
                    )
                } else {
                    CoreDistribution(usages: coreUsages)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    /// 校验核心数量与已验证的 P/E 拓扑数组长度一致，防止在 DEBUG QA fixture 等场景越界。
    private var canShowClusteredCores: Bool {
        let topology = viewModel.snapshot.topology
        return topology.hasPerCoreClusterMapping
            && coreUsages.count == topology.coreKindsByIndex.count
    }

    /// 核心拓扑摘要文案（异构芯片且核心数与观测一致时显示 `12 cores · 6P + 6E`，其余显示 `N cores`）。
    private var coreSummaryText: String {
        let topology = viewModel.snapshot.topology
        let coreCount = max(coreUsages.count, topology.totalLogicalCores)
        if topology.hasHeterogeneousSummary, coreCount == topology.totalLogicalCores {
            return String(
                format: NSLocalizedString("%lld cores · %lldP + %lldE", comment: ""),
                Int64(coreCount),
                Int64(topology.performanceCoreCount),
                Int64(topology.efficiencyCoreCount)
            )
        }
        return String(
            format: NSLocalizedString("%lld cores", comment: ""),
            Int64(coreCount)
        )
    }

    /// 完整 Load Average（1/5/15m）与系统热状态悬停提示。
    private var systemContextTooltip: String {
        let load = String(
            format: NSLocalizedString("Load 1m %.2f · 5m %.2f · 15m %.2f", comment: ""),
            viewModel.snapshot.loadAverage.one,
            viewModel.snapshot.loadAverage.five,
            viewModel.snapshot.loadAverage.fifteen
        )
        if let thermalSnapshot {
            return "\(load) · \(thermalSnapshot.publicState.localizedLabel)"
        }
        return load
    }

    /// 近期大头应用副标题：诚实展示当前窗口与真实有效采样覆盖时长。
    private var recentCoverageSubtitle: String {
        switch recentRanking.status {
        case .collecting:
            return String(
                format: NSLocalizedString("%@ window · collecting…", comment: ""),
                recentRanking.range.rawValue
            )
        case .partial:
            return String(
                format: NSLocalizedString("%@ window · %@ tracked", comment: ""),
                recentRanking.range.rawValue,
                Formatters.compactDuration(recentRanking.observedDuration)
            )
        case .complete:
            return String(
                format: NSLocalizedString("%@ window · complete", comment: ""),
                recentRanking.range.rawValue
            )
        }
    }

    /// 无近期大头数据时的诚实空态文案键（区分后台关闭与刚开始累积）。
    private var recentEmptyMessageKey: String {
        if !settings.cpuAttributionInterval.isEnabled && recentRanking.range != .minute {
            return "Background CPU attribution is off in Settings. Enable it to track top apps while the panel is closed."
        }
        return "Collecting app CPU consumption for this window…"
    }

    /// 非 `.nominal` 热状态时返回醒目警告徽标数据。
    private var elevatedThermalBadge: (text: String, color: Color)? {
        guard let state = thermalSnapshot?.publicState else { return nil }
        switch state {
        case .fair, .serious:
            return (state.localizedLabel, Theme.warning)
        case .critical:
            return (state.localizedLabel, Theme.critical)
        case .nominal, .unknown:
            return nil
        }
    }

    private var cpuState: String {
        if viewModel.snapshot.usage >= 0.95 { return NSLocalizedString("Critical", comment: "") }
        if viewModel.snapshot.usage >= 0.85 { return NSLocalizedString("Attention", comment: "") }
        return NSLocalizedString("Normal", comment: "")
    }

    private var cpuStateColor: Color {
        if viewModel.snapshot.usage >= 0.95 { return Theme.critical }
        if viewModel.snapshot.usage >= 0.85 { return Theme.warning }
        return Theme.health
    }

    private var heroAccentTint: Color? {
        if viewModel.snapshot.usage >= 0.95 || thermalSnapshot?.publicState == .critical {
            return Theme.critical
        }
        if viewModel.snapshot.usage >= 0.85
            || thermalSnapshot?.publicState == .fair
            || thermalSnapshot?.publicState == .serious {
            return Theme.warning
        }
        return nil
    }
}

/// 近期大头应用列表单行：展示应用图标、名称、进程数/已退出标签、窗口均值、累计 CPU 时间及总消耗占比细条。
private struct RecentAppCPURow: View {
    let entry: RecentAppCPUEntry
    let action: () -> Void

    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                HStack(spacing: 7) {
                    AppAttributionIconView(
                        kind: entry.key.kind,
                        bundlePath: entry.bundlePath,
                        sampleProcess: entry.primaryActionProcess ?? entry.activeProcesses.first,
                        size: 18
                    )
                    Text(entry.displayName)
                        .font(Theme.Font.subheadline.weight(.medium))
                        .foregroundStyle(entry.isRunningNow ? Theme.ink : Theme.secondaryInk)
                        .lineLimit(1)

                    if !entry.isRunningNow {
                        Text("Exited")
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.mutedInk)
                            .padding(.horizontal, 4)
                            .background(Theme.raisedStrong)
                            .clipShape(Capsule(style: .continuous))
                    } else if entry.maxProcessCount > 1 {
                        Text("×\(entry.maxProcessCount)")
                            .font(Theme.Font.microMono)
                            .foregroundStyle(Theme.mutedInk)
                    }

                    Spacer(minLength: 4)

                    Text(Formatters.percent(entry.windowAverageRatio))
                        .font(Theme.Font.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .monospacedDigit()
                        .frame(width: 46, alignment: .trailing)

                    Text(Formatters.cpuTime(entry.cpuSeconds))
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.secondaryInk)
                        .monospacedDigit()
                        .frame(width: 54, alignment: .trailing)
                }

                LynxProgressBar(
                    value: entry.shareOfTotalCPU,
                    tint: entry.isRunningNow ? Theme.cpu : Theme.secondaryInk,
                    height: 3
                )
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .v2InteractiveSurface()
            .background(isHovered ? Theme.hoverFill : Color.clear)
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Theme.selection, lineWidth: 2)
                        .padding(.horizontal, 2)
                }
            }
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .accessibilityLabel(
            String(
                format: NSLocalizedString("%@, average %@, CPU time %@", comment: ""),
                entry.displayName,
                Formatters.percent(entry.windowAverageRatio),
                Formatters.cpuTime(entry.cpuSeconds)
            )
        )
        .accessibilityHint(NSLocalizedString("Opens application CPU consumption details", comment: ""))
    }
}

/// 此刻瞬时视图下的按应用聚合单行。
private struct LiveAppCPURow: View {
    let entry: LiveAppCPUEntry
    let action: () -> Void

    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                AppAttributionIconView(
                    kind: entry.key.kind,
                    bundlePath: entry.bundlePath,
                    sampleProcess: entry.primaryActionProcess ?? entry.processes.first,
                    size: 18
                )
                Text(entry.displayName)
                    .font(Theme.Font.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                if entry.processCount > 1 {
                    Text("×\(entry.processCount)")
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                }
                Spacer(minLength: 4)
                Text(entry.cpuUsage.map { Formatters.percent($0) } ?? NSLocalizedString("—", comment: ""))
                    .font(Theme.Font.caption.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
                Text(Formatters.bytes(entry.memoryBytes))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.secondaryInk)
                    .monospacedDigit()
                    .frame(width: 64, alignment: .trailing)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .v2InteractiveSurface()
            .background(isHovered ? Theme.hoverFill : Color.clear)
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Theme.selection, lineWidth: 2)
                        .padding(.horizontal, 2)
                }
            }
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .accessibilityHint(NSLocalizedString("Opens application details", comment: ""))
    }
}

/// Apple Silicon P-Core / E-Core 分组瞬时核心分布视图。
/// 12 核及以下且双集群头宽安全时采用单行并排（Plan A）消除右侧留白并压缩高度，其余场景自动切为多行折行网格。
private struct ClusteredCoreDistribution: View {
    let usages: [Double]
    let coreKinds: [CPUCoreKind]

    private var performanceCores: [(index: Int, usage: Double)] {
        zip(usages.indices, usages).compactMap { index, usage in
            coreKinds.indices.contains(index) && coreKinds[index] == .performance
                ? (index, usage)
                : nil
        }
    }

    private var efficiencyCores: [(index: Int, usage: Double)] {
        zip(usages.indices, usages).compactMap { index, usage in
            coreKinds.indices.contains(index) && coreKinds[index] == .efficiency
                ? (index, usage)
                : nil
        }
    }

    var body: some View {
        let pCores = performanceCores
        let eCores = efficiencyCores
        let layout = ClusteredCoreLayout.resolve(
            performanceCount: pCores.count,
            efficiencyCount: eCores.count
        )

        Group {
            switch layout.arrangement {
            case let .sideBySide(itemSpacing, dividerSlotWidth):
                HStack(alignment: .top, spacing: 0) {
                    sideBySideCluster(
                        titleKey: "P-Cores",
                        helpTopic: .cpuPerformanceCores,
                        prefix: "P",
                        cores: pCores,
                        itemSpacing: itemSpacing
                    )
                    Rectangle()
                        .fill(Theme.divider)
                        .frame(width: 0.5)
                        .padding(.vertical, 2)
                        .frame(width: dividerSlotWidth)
                        .accessibilityHidden(true)
                    sideBySideCluster(
                        titleKey: "E-Cores",
                        helpTopic: .cpuEfficiencyCores,
                        prefix: "E",
                        cores: eCores,
                        itemSpacing: itemSpacing
                    )
                    Spacer(minLength: 0)
                }
                .fixedSize(horizontal: false, vertical: true)
            case let .stackedGrid(_, itemSpacing):
                VStack(alignment: .leading, spacing: 6) {
                    if !pCores.isEmpty {
                        stackedCluster(
                            titleKey: "P-Cores",
                            helpTopic: .cpuPerformanceCores,
                            prefix: "P",
                            cores: pCores,
                            columns: layout.performanceColumns,
                            itemSpacing: itemSpacing
                        )
                    }
                    if !eCores.isEmpty {
                        stackedCluster(
                            titleKey: "E-Cores",
                            helpTopic: .cpuEfficiencyCores,
                            prefix: "E",
                            cores: eCores,
                            columns: layout.efficiencyColumns,
                            itemSpacing: itemSpacing
                        )
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Logical cores")
    }

    /// 渲染并排模式下的单个集群（标题、`?` 解释与集群均值 + 单行 28pt 核心圆环）。
    private func sideBySideCluster(
        titleKey: String,
        helpTopic: MetricHelpTopic,
        prefix: String,
        cores: [(index: Int, usage: Double)],
        itemSpacing: CGFloat
    ) -> some View {
        let clusterSpan = max(
            CoreGaugeLayout.rowWidth(itemCount: cores.count, spacing: itemSpacing),
            CoreGaugeLayout.minimumClusterHeaderWidth
        )
        return VStack(alignment: .leading, spacing: 3) {
            clusterHeader(titleKey: titleKey, helpTopic: helpTopic, cores: cores)
            HStack(alignment: .bottom, spacing: itemSpacing) {
                ForEach(Array(cores.enumerated()), id: \.element.index) { offset, item in
                    CoreUtilizationGauge(
                        coreIndex: item.index,
                        usage: item.usage,
                        displayLabel: "\(prefix)\(offset + 1)"
                    )
                }
            }
        }
        .frame(minWidth: clusterSpan, alignment: .leading)
    }

    /// 渲染多行折行网格模式下的单个集群（每行最多 12 核，避免隐藏横向滚动裁切）。
    private func stackedCluster(
        titleKey: String,
        helpTopic: MetricHelpTopic,
        prefix: String,
        cores: [(index: Int, usage: Double)],
        columns: Int,
        itemSpacing: CGFloat
    ) -> some View {
        let gridColumns = Array(
            repeating: GridItem(
                .fixed(CoreGaugeLayout.itemWidth),
                spacing: itemSpacing,
                alignment: .bottom
            ),
            count: max(1, columns)
        )
        return VStack(alignment: .leading, spacing: 3) {
            clusterHeader(titleKey: titleKey, helpTopic: helpTopic, cores: cores)
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 5) {
                ForEach(Array(cores.enumerated()), id: \.element.index) { offset, item in
                    CoreUtilizationGauge(
                        coreIndex: item.index,
                        usage: item.usage,
                        displayLabel: "\(prefix)\(offset + 1)"
                    )
                }
            }
        }
    }

    /// 渲染核心集群标题行（集群名 + `?` 解释徽标 + 集群平均负载 %）。
    private func clusterHeader(
        titleKey: String,
        helpTopic: MetricHelpTopic,
        cores: [(index: Int, usage: Double)]
    ) -> some View {
        let average = cores.isEmpty
            ? 0
            : cores.reduce(0) { $0 + CoreUtilizationBand.normalized($1.usage) } / Double(cores.count)
        return HStack(spacing: 4) {
            HStack(spacing: 3) {
                Text(LocalizedStringKey(titleKey))
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                MetricHelpBadge(topic: helpTopic, tint: Theme.cpu)
            }
            Text(Formatters.percent(average))
                .font(Theme.Font.microMono)
                .foregroundStyle(Theme.mutedInk)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// Shared compact metric summary column with icon, label, optional `?` help badge, primary value, and secondary detail line.
struct ContextColumn: View {
    let systemName: String
    let label: String
    let value: String
    let detail: String?
    var color: Color = Theme.secondaryInk
    var helpTopic: MetricHelpTopic? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: systemName)
                .font(Theme.Font.callout.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 14)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Text(LocalizedStringKey(label))
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                    if let helpTopic {
                        MetricHelpBadge(topic: helpTopic, tint: color)
                    }
                }
                Text(value)
                    .font(Theme.Font.bodyRounded.weight(.semibold))
                    .monospacedDigit()
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: helpTopic == nil ? .combine : .contain)
    }
}

enum CoreUtilizationBand: Equatable {
    case low
    case moderate
    case active
    case elevated
    case saturated

    static func normalized(_ usage: Double) -> Double {
        guard usage.isFinite else { return 0 }
        return min(max(usage, 0), 1)
    }

    static func resolve(_ usage: Double) -> Self {
        switch normalized(usage) {
        case ..<0.35:
            return .low
        case ..<0.45:
            return .moderate
        case ..<0.60:
            return .active
        case ..<0.85:
            return .elevated
        default:
            return .saturated
        }
    }

    /// 这些颜色只表示单核占用强度，不复用或替代 System Health 的告警结论。
    ///
    /// moderate/active/elevated/saturated 四档改用 Theme 里的双外观语义 token
    /// （见 Theme.swift「CPU 逐核占用强度色阶」一节）——原先是不带外观判断的
    /// `Color(red:green:blue:)` 字面量，在浅色模式下对比度不足且告警强度与
    /// 对比度顺序颠倒，问题记录见 task-E.2-report.md。
    var tint: Color {
        switch self {
        case .low:
            return Theme.cpu
        case .moderate:
            return Theme.coreModerate
        case .active:
            return Theme.coreActive
        case .elevated:
            return Theme.coreElevated
        case .saturated:
            return Theme.coreSaturated
        }
    }
}

enum CoreGaugeLayout {
    static let itemWidth: CGFloat = 28
    static let itemSpacing: CGFloat = 4
    static let compactSideBySideSpacing: CGFloat = 3
    static let minimumDividerSlotWidth: CGFloat = 12
    static let maximumDividerSlotWidth: CGFloat = 24
    static let minimumClusterHeaderWidth: CGFloat = 108
    static let maxGridColumns = 12
    static let gaugeDiameter: CGFloat = 28
    static let ringLineWidth: CGFloat = 3
    static let baselineContentWidth: CGFloat = 384

    /// 描边走 `strokeBorder` 收在形状内侧，所以环内可用直径要减掉两侧各一个线宽——
    /// 任何画进环里的东西都不能宽过它。逐核读数正是越过这条线才压到相邻仪表上的，
    /// 见 `CPUCoreGaugeTests` 里的宽度实测。
    static var ringInnerDiameter: CGFloat { gaugeDiameter - 2 * ringLineWidth }

    /// 计算单行 `itemCount` 个核心圆环在给定间距下的总宽度（单位 pt）。
    static func rowWidth(itemCount: Int, spacing: CGFloat = itemSpacing) -> CGFloat {
        guard itemCount > 0 else { return 0 }
        return CGFloat(itemCount) * itemWidth
            + CGFloat(itemCount - 1) * spacing
    }
}

/// 异构 P-Core / E-Core 集群的布局模式：单行并排（12 核及以下且安全容纳头宽）或纵向堆叠多行网格。
enum CoreClusterArrangement: Equatable, Sendable {
    case sideBySide(itemSpacing: CGFloat, dividerSlotWidth: CGFloat)
    case stackedGrid(columns: Int, itemSpacing: CGFloat)
}

/// 根据 P/E 核数量与卡片可用宽度计算确定的 Plan A 布局决策（纯值类型，便于离线单元测试）。
struct ClusteredCoreLayout: Equatable, Sendable {
    let arrangement: CoreClusterArrangement
    let performanceColumns: Int
    let efficiencyColumns: Int

    /// 解析 P/E 核集群的最优布局：双非空且总核数 `<= 12` 时依次尝试 `4pt` / `3pt` 间距并排，否则降级为每行最多 12 列的堆叠网格。
    static func resolve(
        performanceCount: Int,
        efficiencyCount: Int,
        availableWidth: CGFloat = CoreGaugeLayout.baselineContentWidth
    ) -> ClusteredCoreLayout {
        let pCount = max(0, performanceCount)
        let eCount = max(0, efficiencyCount)
        let performanceColumns = min(max(pCount, 1), CoreGaugeLayout.maxGridColumns)
        let efficiencyColumns = min(max(eCount, 1), CoreGaugeLayout.maxGridColumns)

        if pCount > 0, eCount > 0, pCount + eCount <= CoreGaugeLayout.maxGridColumns {
            for spacing in [CoreGaugeLayout.itemSpacing, CoreGaugeLayout.compactSideBySideSpacing] {
                let pSpan = max(
                    CoreGaugeLayout.rowWidth(itemCount: pCount, spacing: spacing),
                    CoreGaugeLayout.minimumClusterHeaderWidth
                )
                let eSpan = max(
                    CoreGaugeLayout.rowWidth(itemCount: eCount, spacing: spacing),
                    CoreGaugeLayout.minimumClusterHeaderWidth
                )
                if pSpan + CoreGaugeLayout.minimumDividerSlotWidth + eSpan <= availableWidth {
                    let dividerSlotWidth = min(
                        CoreGaugeLayout.maximumDividerSlotWidth,
                        availableWidth - pSpan - eSpan
                    )
                    return ClusteredCoreLayout(
                        arrangement: .sideBySide(
                            itemSpacing: spacing,
                            dividerSlotWidth: dividerSlotWidth
                        ),
                        performanceColumns: pCount,
                        efficiencyColumns: eCount
                    )
                }
            }

            return ClusteredCoreLayout(
                arrangement: .stackedGrid(
                    columns: CoreGaugeLayout.maxGridColumns,
                    itemSpacing: CoreGaugeLayout.itemSpacing
                ),
                performanceColumns: performanceColumns,
                efficiencyColumns: efficiencyColumns
            )
        }

        return ClusteredCoreLayout(
            arrangement: .stackedGrid(
                columns: min(max(pCount, eCount, 1), CoreGaugeLayout.maxGridColumns),
                itemSpacing: CoreGaugeLayout.itemSpacing
            ),
            performanceColumns: performanceColumns,
            efficiencyColumns: efficiencyColumns
        )
    }

    /// 返回当前布局实际占用的最大行宽，用于单测锁住 420pt 面板基线内永不溢出。
    func totalWidth(performanceCount: Int, efficiencyCount: Int) -> CGFloat {
        let pCount = max(0, performanceCount)
        let eCount = max(0, efficiencyCount)
        switch arrangement {
        case let .sideBySide(itemSpacing, dividerSlotWidth):
            let pSpan = max(
                CoreGaugeLayout.rowWidth(itemCount: pCount, spacing: itemSpacing),
                CoreGaugeLayout.minimumClusterHeaderWidth
            )
            let eSpan = max(
                CoreGaugeLayout.rowWidth(itemCount: eCount, spacing: itemSpacing),
                CoreGaugeLayout.minimumClusterHeaderWidth
            )
            return pSpan + dividerSlotWidth + eSpan
        case let .stackedGrid(_, itemSpacing):
            let pWidth = pCount > 0
                ? CoreGaugeLayout.rowWidth(itemCount: performanceColumns, spacing: itemSpacing)
                : 0
            let eWidth = eCount > 0
                ? CoreGaugeLayout.rowWidth(itemCount: efficiencyColumns, spacing: itemSpacing)
                : 0
            return max(pWidth, eWidth)
        }
    }
}

/// 环内不画任何文本：28pt 圆环减去两侧描边只剩 22pt 可用直径，而随 Dynamic Type
/// 缩放的百分比读数最宽要 32.9pt，画进去必然压到相邻仪表上（回归锁见
/// `CPUCoreGaugeTests`）。占用强度改由弧长和色阶单独承担，精确数值走
/// `accessibilityValue` 与 tooltip。
private struct CompactCoreGaugeStyle: GaugeStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        ZStack {
            // strokeBorder 把描边收进形状内侧；换成 stroke 会让描边居中骑在路径上、
            // 视觉外径撑到 31pt，越过 28pt 的布局位挤掉相邻仪表的间距。
            Circle()
                .strokeBorder(
                    Theme.raisedStrong,
                    lineWidth: CoreGaugeLayout.ringLineWidth
                )
            // trim 之后不再是 InsettableShape，用不了 strokeBorder，
            // 先 inset 半个线宽把路径收进来，效果与上面的槽同心等径。
            Circle()
                .inset(by: CoreGaugeLayout.ringLineWidth / 2)
                .trim(from: 0, to: CGFloat(configuration.value))
                .stroke(
                    tint,
                    style: StrokeStyle(
                        lineWidth: CoreGaugeLayout.ringLineWidth,
                        lineCap: .round
                    )
                )
                .rotationEffect(.degrees(-90))
        }
    }
}

/// 单个逻辑核心利用率环形仪表，支持可选集群相对标签（如 `P1` / `E1`）并在 tooltip 与 VoiceOver 中保留真实系统核心编号。
struct CoreUtilizationGauge: View {
    let coreIndex: Int
    let usage: Double
    var displayLabel: String? = nil

    var normalizedUsage: Double {
        CoreUtilizationBand.normalized(usage)
    }

    var accessibilityLabelText: String {
        let coreText = String(
            format: NSLocalizedString("Core %lld", comment: ""),
            Int64(coreIndex + 1)
        )
        if let displayLabel, !displayLabel.isEmpty {
            return "\(displayLabel) · \(coreText)"
        }
        return coreText
    }

    var accessibilityValueText: String {
        Formatters.percent(normalizedUsage)
    }

    var tooltipText: String {
        "\(accessibilityLabelText) · \(accessibilityValueText)"
    }

    var body: some View {
        VStack(spacing: 1) {
            Gauge(value: normalizedUsage, in: 0...1) {
                Text(accessibilityLabelText)
            }
            .gaugeStyle(
                CompactCoreGaugeStyle(
                    tint: CoreUtilizationBand.resolve(usage).tint
                )
            )
            .frame(
                width: CoreGaugeLayout.gaugeDiameter,
                height: CoreGaugeLayout.gaugeDiameter
            )

            Text(displayLabel ?? "\(coreIndex + 1)")
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(width: CoreGaugeLayout.itemWidth)
        // 环内放不下读数，精确数值改由悬停 tooltip 补齐，鼠标用户不必只靠色阶估读。
        .help(Text(tooltipText))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabelText))
        .accessibilityValue(Text(accessibilityValueText))
    }
}

/// 统一核心网格回退视图（Intel / 拓扑未通过交叉验证时使用），每行最多 12 核自动折行，避免隐藏横向滚动。
private struct CoreDistribution: View {
    let usages: [Double]

    private var columnCount: Int {
        min(max(usages.count, 1), CoreGaugeLayout.maxGridColumns)
    }

    var body: some View {
        let gridColumns = Array(
            repeating: GridItem(
                .fixed(CoreGaugeLayout.itemWidth),
                spacing: CoreGaugeLayout.itemSpacing,
                alignment: .bottom
            ),
            count: columnCount
        )
        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 5) {
            ForEach(Array(usages.enumerated()), id: \.offset) { index, usage in
                CoreUtilizationGauge(coreIndex: index, usage: usage)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Logical cores")
    }
}

#if DEBUG
private enum CoreGaugeVisualQAFixture {
    static let usages = [
        0.620, 0.549, 0.449, 0.356, 0.301, 0.256,
        0.428, 0.415, 0.332, 0.298, 0.406, 0.236,
    ]
}
#endif
