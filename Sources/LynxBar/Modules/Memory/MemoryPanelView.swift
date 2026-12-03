import SwiftUI

/// 内存趋势卡双视角切换：总容量占比 vs Swap 已用字节数。
enum MemoryTrendMode: String, CaseIterable, Hashable {
    case usage = "Usage"
    case swap = "Swap"
}

/// 内存大头榜粒度切换：按应用聚合（默认）vs 按单进程 PID，彻底移除越界的 CPU 排序切换。
enum MemoryDistributionGrouping: String, CaseIterable, Hashable {
    case apps = "Apps"
    case pids = "PIDs"
}

/// 内存构成可视化条的单个分段模型（纯值类型，便于单测验证比例和与零总量边界）。
struct MemoryCompositionSegment: Identifiable, Equatable {
    enum Kind: String, CaseIterable, Sendable {
        case app
        case wired
        case compressed
        case cached
        case free
    }

    let kind: Kind
    let labelKey: String
    let bytes: UInt64
    let fraction: Double

    var id: Kind { kind }
}

/// 内存面板展示纯逻辑辅助，统一构成条分段计算与 Swap 副标题拼装。
enum MemoryPanelPresentation {
    /// 将 `MemorySnapshot` 的五大内存构成换算为总和不超过 `1.0` 的归一化分段数组。
    static func compositionSegments(for snapshot: MemorySnapshot) -> [MemoryCompositionSegment] {
        let rawValues: [(MemoryCompositionSegment.Kind, String, UInt64)] = [
            (.app, "App Memory", snapshot.appMemory),
            (.wired, "Wired", snapshot.wired),
            (.compressed, "Compressed", snapshot.compressed),
            (.cached, "Cached", snapshot.cached),
            (.free, "Free", snapshot.free),
        ]
        let sum = rawValues.reduce(UInt64(0)) { partial, item in
            let (next, overflow) = partial.addingReportingOverflow(item.2)
            return overflow ? .max : next
        }
        let denominator = Double(max(snapshot.total, sum))
        guard denominator > 0 else {
            return rawValues.map { kind, key, bytes in
                MemoryCompositionSegment(kind: kind, labelKey: key, bytes: bytes, fraction: 0)
            }
        }
        return rawValues.map { kind, key, bytes in
            MemoryCompositionSegment(
                kind: kind,
                labelKey: key,
                bytes: bytes,
                fraction: min(1.0, max(0.0, Double(bytes) / denominator))
            )
        }
    }

    /// 计算内存构成条各可见分段的精确渲染宽度，扣除段间间距并在最小段宽触发时按比例缩减，保证总宽度严格不超过 `totalWidth`。
    static func compositionBarWidths(
        segments: [MemoryCompositionSegment],
        totalWidth: CGFloat,
        spacing: CGFloat = 1,
        minimumSegmentWidth: CGFloat = 2
    ) -> [(segment: MemoryCompositionSegment, width: CGFloat)] {
        let visible = segments.filter { $0.fraction > 0 }
        guard !visible.isEmpty, totalWidth.isFinite, totalWidth > 0 else { return [] }

        let totalSpacing = CGFloat(max(0, visible.count - 1)) * max(0, spacing)
        let usableWidth = max(0, totalWidth - totalSpacing)
        guard usableWidth > 0 else { return [] }

        let effectiveMin = min(max(0, minimumSegmentWidth), usableWidth / CGFloat(visible.count))
        let totalFraction = visible.reduce(0.0) { $0 + $1.fraction }
        guard totalFraction > 0 else { return [] }

        var widths = visible.map { segment in
            max(effectiveMin, usableWidth * CGFloat(segment.fraction / totalFraction))
        }
        let currentSum = widths.reduce(0, +)
        if currentSum > usableWidth {
            let excess = currentSum - usableWidth
            let reducible = widths.map { max(0, $0 - effectiveMin) }
            let totalReducible = reducible.reduce(0, +)
            if totalReducible > 0 {
                let scale = min(1, excess / totalReducible)
                widths = zip(widths, reducible).map { width, margin in
                    width - margin * scale
                }
            } else {
                let evenWidth = usableWidth / CGFloat(visible.count)
                widths = Array(repeating: evenWidth, count: visible.count)
            }
        }
        return Array(zip(visible, widths)).map { (segment: $0.0, width: max(0, $0.1)) }
    }

    /// 组装 Swap 副标题：存在 `swapTotal` 时展示总量上下文，高 Swap 时追加状态告警。
    static func swapDetailText(swapUsed: UInt64, swapTotal: UInt64) -> String? {
        let totalText: String? = swapTotal > 0
            ? String(format: NSLocalizedString("of %@", comment: ""), Formatters.bytes(swapTotal))
            : nil
        let statusText: String?
        if swapUsed >= 8 * 1_073_741_824 {
            statusText = NSLocalizedString("High swap", comment: "")
        } else if swapUsed >= 2 * 1_073_741_824 {
            statusText = NSLocalizedString("Elevated", comment: "")
        } else {
            statusText = nil
        }

        switch (totalText, statusText) {
        case let (total?, status?):
            return "\(total) · \(status)"
        case let (total?, nil):
            return total
        case let (nil, status?):
            return status
        case (nil, nil):
            return nil
        }
    }
}

/// 内存详情页：聚焦 macOS 内存压力、首屏可回收构成条、容量/Swap 双视角趋势与纯内存维度应用/进程排行。
struct MemoryPanelView: View {
    @ObservedObject var viewModel: MemoryViewModel
    @ObservedObject var processViewModel: ProcessViewModel
    var remediationContextProvider: @MainActor () -> ProcessRemediationContext
    @StateObject private var sessionState: DashboardSessionState
    @State private var selectedApp: LiveAppMemoryEntry?
    @State private var compositionExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let compositionSectionID = "memory-composition"

    /// 创建内存详情页，保留 `compositionInitiallyExpanded` 以兼容布局回归测试，并支持注入 `DashboardSessionState` 跨关窗保留趋势与分组模式。
    init(
        viewModel: MemoryViewModel,
        processViewModel: ProcessViewModel,
        compositionInitiallyExpanded: Bool = false,
        remediationContextProvider: @escaping @MainActor () -> ProcessRemediationContext = { .inspectionOnly },
        sessionState: DashboardSessionState? = nil
    ) {
        self.viewModel = viewModel
        self.processViewModel = processViewModel
        self.remediationContextProvider = remediationContextProvider
        _compositionExpanded = State(initialValue: compositionInitiallyExpanded)
        _sessionState = StateObject(wrappedValue: sessionState ?? DashboardSessionState())
    }

    private var trendMode: MemoryTrendMode {
        sessionState.memoryTrendMode
    }

    private var grouping: MemoryDistributionGrouping {
        sessionState.memoryGrouping
    }

    /// 按内存占用降序排列的实时进程列表（兼容 DEBUG QA fixture）。
    private var memoryProcesses: [DisplayProcess] {
#if DEBUG
        if let rows = NetworkInsightsVisualQAFixture.processRows {
            return rows.sorted { $0.memoryBytes > $1.memoryBytes }
        }
#endif
        return processViewModel.byMemory
    }

    /// 按应用聚合的实时内存占用排行。
    private var memoryApps: [LiveAppMemoryEntry] {
        processViewModel.liveAppsByMemory
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 6) {
                    headerRow
                    heroCard
                    compositionStripCard
                    trendCard
                    swapAndCompressedRow
                    memoryConsumersCard
                    compositionDisclosureCard
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
            .sheet(item: $selectedApp) { entry in
                MemoryAppDetailSheet(
                    entry: entry,
                    totalSystemMemory: viewModel.snapshot.total,
                    remediationContextProvider: remediationContextProvider,
                    resolveActionProcess: { processViewModel.resolvedActionProcess(for: $0) }
                )
            }
            .onChange(of: compositionExpanded) { _, expanded in
                guard expanded else { return }
                Task { @MainActor in
                    // Disclosure 自身仍在做高度动画。必须等它完成后按最终高度
                    // 计算 anchor；只 yield 一帧会在英文等较高内容中偶发滚动不足。
                    try? await Task.sleep(
                        nanoseconds: V2LayoutPolicy.expandedSectionRevealDelayNanoseconds
                    )
                    guard compositionExpanded else { return }
                    if reduceMotion {
                        proxy.scrollTo(compositionSectionID, anchor: .bottom)
                    } else {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo(compositionSectionID, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    /// 顶部标题与 `1m / 1h / 5h / 1d` 时间窗口选择器。
    private var headerRow: some View {
        HStack {
            Label("Memory", systemImage: "memorychip")
                .font(Theme.Font.title2.weight(.bold))
                .foregroundStyle(Theme.memory)
            Spacer()
            RangePicker(
                ranges: MemoryViewModel.allowedRanges,
                selection: viewModel.selectedRange,
                select: viewModel.selectRange
            )
        }
        .frame(height: 28)
    }

    /// 双栏 Hero 卡：左侧优先呈现 macOS 内核压力等级，右侧呈现容量已用比例与总量。
    private var heroCard: some View {
        V2Card(accentTint: pressureAccentTint) {
            HStack(spacing: 0) {
                HStack(spacing: 9) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(pressureColor.opacity(0.15))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(pressureColor.opacity(0.28), lineWidth: 0.5)
                            }
                        Image(systemName: "gauge.medium")
                            .font(Theme.Font.title3.weight(.semibold))
                            .foregroundStyle(pressureColor)
                    }
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)

                    HStack(alignment: .bottom, spacing: 3) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(LocalizedStringKey(pressureTitle))
                                .font(Theme.Font.title3.weight(.bold))
                                .foregroundStyle(pressureColor)
                            Text("Memory pressure")
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.mutedInk)
                                .lineLimit(1)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Memory pressure")
                        .accessibilityValue(Text(LocalizedStringKey(pressureTitle)))

                        MetricHelpBadge(topic: .memoryPressure, tint: pressureColor)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Rectangle()
                    .fill(Theme.cardHairline)
                    .frame(width: 0.5)
                    .padding(.vertical, 10)

                HStack(spacing: 8) {
                    Image(systemName: "memorychip")
                        .font(Theme.Font.title3.weight(.semibold))
                        .foregroundStyle(Theme.memory)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Formatters.percent(viewModel.snapshot.usage))
                            .font(Theme.Font.metricValue.weight(.bold))
                            .foregroundStyle(Theme.memory)
                            .monospacedDigit()
                            .lynxNumericTransition()
                        Text(
                            String(
                                format: NSLocalizedString("%@ of %@", comment: ""),
                                Formatters.bytes(usedMemory),
                                Formatters.bytes(viewModel.snapshot.total)
                            )
                        )
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                        .lynxNumericTransition()
                    }
                }
                .padding(.leading, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Memory usage")
            }
            .padding(.horizontal, 10)
            .frame(height: 66)
        }
    }

    /// 首屏内存构成可视化条：一眼区分不可立即释放内存与可回收 `Cached` 缓存及空闲空间。
    private var compositionStripCard: some View {
        let segments = MemoryPanelPresentation.compositionSegments(for: viewModel.snapshot)
        return V2Card {
            VStack(alignment: .leading, spacing: 6) {
                MemoryCompositionBar(segments: segments)
                HStack(spacing: 10) {
                    legendDot(color: Theme.memory, label: "App", bytes: viewModel.snapshot.appMemory)
                    legendDot(color: Theme.health, label: "Cached", bytes: viewModel.snapshot.cached)
                    Spacer(minLength: 4)
                    legendDot(color: Theme.mutedInk.opacity(0.55), label: "Free", bytes: viewModel.snapshot.free)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Memory composition")
        .accessibilityValue(
            String(
                format: NSLocalizedString("App %@, Cached %@, Free %@", comment: ""),
                Formatters.bytes(viewModel.snapshot.appMemory),
                Formatters.bytes(viewModel.snapshot.cached),
                Formatters.bytes(viewModel.snapshot.free)
            )
        )
    }

    /// 双视角趋势卡：支持在同一时间窗口下切换查看容量占用率曲线与 Swap 字节数曲线。
    private var trendCard: some View {
        let activeResult = trendMode == .usage ? viewModel.historyResult : viewModel.swapHistoryResult
        return V2Card {
            VStack(
                alignment: .leading,
                spacing: V2LayoutPolicy.chartHeaderToPlot
            ) {
                IconSectionHeader(
                    systemName: "chart.xyaxis.line",
                    title: trendMode == .usage ? "Usage trend" : "Swap trend",
                    tint: trendMode == .usage ? Theme.memory : (swapAlertTint ?? Theme.memory),
                    accessibilityLabel: trendMode == .usage ? "Memory capacity used" : "Swap history"
                ) {
                    HStack(spacing: 6) {
                        if let status = visibleHistoryStatus(activeResult) {
                            Text(status)
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.mutedInk)
                                .lineLimit(1)
                        }
                        LynxSegmentedPill(
                            options: MemoryTrendMode.allCases,
                            selection: trendMode,
                            title: { $0.rawValue },
                            minItemWidth: 42,
                            itemHeight: 19,
                            onSelect: { sessionState.memoryTrendMode = $0 }
                        )
                    }
                }
                if trendMode == .usage {
                    PercentHistoryChart(
                        result: viewModel.historyResult,
                        color: Theme.memory
                    )
                } else {
                    BytesHistoryChart(
                        result: viewModel.swapHistoryResult,
                        color: swapAlertTint ?? Theme.memory,
                        minimumUpperBound: Double(
                            max(
                                viewModel.snapshot.swapTotal,
                                UInt64(BytesHistoryChartScale.defaultMinimumUpperBound)
                            )
                        ),
                        accessibilityLabelKey: "Swap history"
                    )
                }
            }
            .padding(10)
            .frame(height: 148)
        }
    }

    /// Swap（含 `swapTotal` 上下文）与 Compressed 内存双列摘要卡。
    private var swapAndCompressedRow: some View {
        HStack(spacing: 6) {
            V2Card(accentTint: swapAlertTint) {
                ContextColumn(
                    systemName: "arrow.left.arrow.right",
                    label: "Swap",
                    value: Formatters.bytes(viewModel.snapshot.swapUsed),
                    detail: MemoryPanelPresentation.swapDetailText(
                        swapUsed: viewModel.snapshot.swapUsed,
                        swapTotal: viewModel.snapshot.swapTotal
                    ),
                    color: swapAlertTint ?? Theme.memory,
                    helpTopic: .memorySwap
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            V2Card {
                ContextColumn(
                    systemName: "rectangle.compress.vertical",
                    label: "Compressed",
                    value: Formatters.bytes(viewModel.snapshot.compressed),
                    detail: compressedDetailText,
                    color: Theme.memory,
                    helpTopic: .memoryCompressed
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .frame(minHeight: 62)
    }

    /// 内存大头榜：彻底聚焦内存维度，支持按应用聚合（默认）与按 PID 明细切换。
    private var memoryConsumersCard: some View {
        V2Card {
            VStack(spacing: 0) {
                IconSectionHeader(
                    systemName: "list.number",
                    title: grouping == .apps ? "Top memory apps" : "Top memory processes",
                    tint: Theme.memory,
                    accessibilityLabel: "Top processes by memory"
                ) {
                    HStack(spacing: 6) {
                        RankingOverflowHint(
                            rowCount: grouping == .apps ? memoryApps.count : memoryProcesses.count,
                            visibleRowCount: 4
                        )
                        .fixedSize(horizontal: true, vertical: false)
                        LynxSegmentedPill(
                            options: MemoryDistributionGrouping.allCases,
                            selection: grouping,
                            title: { $0.rawValue },
                            minItemWidth: 38,
                            itemHeight: 19,
                            onSelect: { sessionState.memoryGrouping = $0 }
                        )
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)

                Divider().overlay(Theme.divider)

                if grouping == .apps {
                    if memoryApps.isEmpty {
                        Text("Collecting process samples…")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.mutedInk)
                            .frame(maxWidth: .infinity, minHeight: 108)
                    } else {
                        ScrollableProcessRanking(
                            rowCount: memoryApps.count,
                            visibleRowCount: 4,
                            rowHeight: 34
                        ) {
                            ForEach(memoryApps) { app in
                                LiveAppMemoryRow(
                                    entry: app,
                                    totalSystemMemory: viewModel.snapshot.total
                                ) {
                                    selectedApp = app
                                }
                                Divider().overlay(Theme.divider)
                            }
                        }
                    }
                } else {
                    DualMetricProcessTable(
                        processes: memoryProcesses,
                        visibleRowCount: 4,
                        headerHeight: 16,
                        rowHeight: 24,
                        remediationContextProvider: remediationContextProvider
                    )
                }
            }
        }
    }

    /// 底部可展开的完整内存构成精确字节明细卡（保留 `compositionSectionID` 与布局回归锁兼容）。
    private var compositionDisclosureCard: some View {
        V2Card {
            DisclosureRow(
                title: "Composition",
                subtitle: "",
                systemName: "square.3.layers.3d",
                tint: Theme.memory,
                accessibilityLabel: "Memory composition",
                isExpanded: $compositionExpanded
            ) {
                VStack(spacing: 6) {
                    CompositionRow(label: "App Memory", value: viewModel.snapshot.appMemory, helpTopic: .memoryApp)
                    CompositionRow(label: "Wired", value: viewModel.snapshot.wired, helpTopic: .memoryWired)
                    CompositionRow(label: "Compressed", value: viewModel.snapshot.compressed, helpTopic: .memoryCompressed)
                    CompositionRow(label: "Cached", value: viewModel.snapshot.cached, helpTopic: .memoryCached)
                    CompositionRow(label: "Free", value: viewModel.snapshot.free)
                }
            }
        }
        .frame(minHeight: 42, alignment: .top)
        .id(compositionSectionID)
    }

    /// 渲染构成条下方单条颜色圆点图例（标签 + 字节读数）。
    private func legendDot(color: Color, label: String, bytes: UInt64) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(LocalizedStringKey(label))
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(1)
            Text(Formatters.bytes(bytes))
                .font(Theme.Font.microMono)
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    private var usedMemory: UInt64 {
        viewModel.snapshot.appMemory
            &+ viewModel.snapshot.wired
            &+ viewModel.snapshot.compressed
    }

    private var compressedDetailText: String? {
        guard viewModel.snapshot.total > 0 else { return nil }
        let ratio = Double(viewModel.snapshot.compressed) / Double(viewModel.snapshot.total)
        return String(
            format: NSLocalizedString("%@ of RAM", comment: ""),
            Formatters.percent(ratio)
        )
    }

    private var pressureTitle: String {
        switch viewModel.pressure {
        case .unknown: return "Collecting"
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }

    private var pressureColor: Color {
        switch viewModel.pressure {
        case .unknown: return Theme.secondaryInk
        case .normal: return Theme.health
        case .warning: return Theme.warning
        case .critical: return Theme.critical
        }
    }

    /// 内存压力非正常时给 Hero 卡叠加对应的语义环境光晕。
    private var pressureAccentTint: Color? {
        switch viewModel.pressure {
        case .warning: return Theme.warning
        case .critical: return Theme.critical
        case .normal: return Theme.memory
        case .unknown: return nil
        }
    }

    /// Swap 占用偏高（>= 2 GB 预警，>= 8 GB 严重）或内存压力升高时高亮提示，直观解释压力来源。
    private var swapAlertTint: Color? {
        let swapBytes = viewModel.snapshot.swapUsed
        if viewModel.pressure == .critical || swapBytes >= 8 * 1_073_741_824 {
            return Theme.critical
        }
        if viewModel.pressure == .warning || swapBytes >= 2 * 1_073_741_824 {
            return Theme.warning
        }
        return nil
    }
}

/// 五段内存构成水平比例条，清晰区分 App / Wired / Compressed / Cached（可回收）/ Free。
private struct MemoryCompositionBar: View {
    let segments: [MemoryCompositionSegment]

    var body: some View {
        GeometryReader { geometry in
            let layout = MemoryPanelPresentation.compositionBarWidths(
                segments: segments,
                totalWidth: geometry.size.width,
                spacing: 1,
                minimumSegmentWidth: 2
            )
            HStack(spacing: 1) {
                ForEach(layout, id: \.segment.id) { item in
                    Rectangle()
                        .fill(color(for: item.segment.kind))
                        .frame(width: item.width)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Theme.raisedStrong)
            .clipShape(Capsule(style: .continuous))
        }
        .frame(height: 7)
    }

    /// 为各内存构成类别映射双外观语义色。
    private func color(for kind: MemoryCompositionSegment.Kind) -> Color {
        switch kind {
        case .app: return Theme.memory
        case .wired: return Theme.warning
        case .compressed: return Theme.cpu
        case .cached: return Theme.health
        case .free: return Theme.mutedInk.opacity(0.45)
        }
    }
}

/// 内存页按应用聚合单行：展示应用图标、名称、进程数角标、总常驻内存与占整机内存占比条。
private struct LiveAppMemoryRow: View {
    let entry: LiveAppMemoryEntry
    let totalSystemMemory: UInt64
    let action: () -> Void

    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        let share = entry.shareOfSystemMemory(totalSystemMemory: totalSystemMemory)
        Button(action: action) {
            VStack(spacing: 3) {
                HStack(spacing: 7) {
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
                    Text(Formatters.bytes(entry.memoryBytes))
                        .font(Theme.Font.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .monospacedDigit()
                    if totalSystemMemory > 0 {
                        Text(Formatters.percent(share))
                            .font(Theme.Font.microMono)
                            .foregroundStyle(Theme.secondaryInk)
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                LynxProgressBar(value: share, tint: Theme.memory, height: 3)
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
                format: NSLocalizedString("%@, memory %@", comment: ""),
                entry.displayName,
                Formatters.bytes(entry.memoryBytes)
            )
        )
        .accessibilityHint(NSLocalizedString("Opens application memory details", comment: ""))
    }
}

/// 进程卡片右上角轻量“打开活动监视器”快捷按钮，收敛旧版独立大卡片以聚焦内置进程处置闭环。
private struct ActivityMonitorShortcutButton: View {
    let tint: Color
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        Button {
            ActivityMonitor.open()
        } label: {
            Image(systemName: "arrow.up.forward.app")
                .font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(isHovered ? tint : Theme.secondaryInk)
                .frame(width: 24, height: 24)
                .v2InteractiveSurface()
                .background(isHovered ? Theme.hoverFill : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    if isFocused {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Theme.selection, lineWidth: 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .help(NSLocalizedString("Open Activity Monitor", comment: ""))
        .accessibilityLabel("Review memory-heavy apps")
        .accessibilityHint("Opens Activity Monitor")
    }
}

/// 内存构成展开明细单行，支持在术语旁附加 `?` 悬停解释。
private struct CompositionRow: View {
    let label: String
    let value: UInt64
    var helpTopic: MetricHelpTopic? = nil

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 3) {
                Text(LocalizedStringKey(label))
                    .foregroundStyle(Theme.secondaryInk)
                if let helpTopic {
                    MetricHelpBadge(topic: helpTopic)
                }
            }
            Spacer()
            Text(Formatters.bytes(value))
                .monospacedDigit()
        }
        .font(Theme.Font.caption)
    }
}
