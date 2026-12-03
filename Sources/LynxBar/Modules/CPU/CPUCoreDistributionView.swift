import SwiftUI

/// Descriptor pairing a heterogeneous Apple Silicon cluster role with its core kind, localized heading,
/// help topic, and compact ring label prefix (`P` / `E`).
private enum CoreClusterRole {
    case performance
    case efficiency

    var coreKind: CPUCoreKind {
        switch self {
        case .performance: return .performance
        case .efficiency: return .efficiency
        }
    }

    var titleKey: String {
        switch self {
        case .performance: return "P-Cores"
        case .efficiency: return "E-Cores"
        }
    }

    var helpTopic: MetricHelpTopic {
        switch self {
        case .performance: return MetricHelpTopic.cpuPerformanceCores
        case .efficiency: return MetricHelpTopic.cpuEfficiencyCores
        }
    }

    var labelPrefix: String {
        switch self {
        case .performance: return "P"
        case .efficiency: return "E"
        }
    }
}

/// Shared multi-row wrapping grid of `CoreUtilizationGauge` rings used by stacked P/E clusters and uniform core grids.
private struct CoreGaugeGrid: View {
    /// Display item for one logical core ring inside a `CoreGaugeGrid`.
    struct Item: Identifiable {
        let coreIndex: Int
        let usage: Double
        let displayLabel: String?

        var id: Int { coreIndex }
    }

    let items: [Item]
    let columns: Int
    var itemSpacing: CGFloat = CoreGaugeLayout.itemSpacing

    var body: some View {
        let gridColumns = Array(
            repeating: GridItem(
                .fixed(CoreGaugeLayout.itemWidth),
                spacing: itemSpacing,
                alignment: .bottom
            ),
            count: max(1, columns)
        )
        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 5) {
            ForEach(items) { item in
                CoreUtilizationGauge(
                    coreIndex: item.coreIndex,
                    usage: item.usage,
                    displayLabel: item.displayLabel
                )
            }
        }
    }
}

/// Apple Silicon P-Core / E-Core 分组瞬时核心分布视图。
/// 12 核及以下且双集群头宽安全时采用单行并排（Plan A）消除右侧留白并压缩高度，其余场景自动切为多行折行网格。
struct ClusteredCoreDistribution: View {
    let usages: [Double]
    let coreKinds: [CPUCoreKind]

    @ScaledMetric(relativeTo: .caption2)
    private var scaledClusterHeaderWidth: CGFloat = CoreGaugeLayout.minimumClusterHeaderWidth

    /// Filters `(coreIndex, usage)` pairs belonging to the requested heterogeneous cluster role.
    private func cores(for role: CoreClusterRole) -> [(index: Int, usage: Double)] {
        zip(usages.indices, usages).compactMap { index, usage in
            coreKinds.indices.contains(index) && coreKinds[index] == role.coreKind
                ? (index, usage)
                : nil
        }
    }

    /// Maps a cluster's logical core entries into `CoreGaugeGrid.Item` values with relative `P1–Pn` / `E1–En` labels.
    private func gridItems(
        for role: CoreClusterRole,
        cores: [(index: Int, usage: Double)]
    ) -> [CoreGaugeGrid.Item] {
        cores.enumerated().map { offset, item in
            CoreGaugeGrid.Item(
                coreIndex: item.index,
                usage: item.usage,
                displayLabel: "\(role.labelPrefix)\(offset + 1)"
            )
        }
    }

    var body: some View {
        let pCores = cores(for: .performance)
        let eCores = cores(for: .efficiency)
        let effectiveMinHeaderWidth = max(
            CoreGaugeLayout.minimumClusterHeaderWidth,
            scaledClusterHeaderWidth
        )
        let layout = ClusteredCoreLayout.resolve(
            performanceCount: pCores.count,
            efficiencyCount: eCores.count,
            minimumHeaderWidth: effectiveMinHeaderWidth
        )

        Group {
            switch layout.arrangement {
            case let .sideBySide(itemSpacing, dividerSlotWidth, performanceSpan, efficiencySpan):
                HStack(alignment: .top, spacing: 0) {
                    sideBySideCluster(
                        role: .performance,
                        cores: pCores,
                        itemSpacing: itemSpacing,
                        span: performanceSpan
                    )
                    Rectangle()
                        .fill(Theme.divider)
                        .frame(width: 0.5)
                        .padding(.vertical, 2)
                        .frame(width: dividerSlotWidth)
                        .accessibilityHidden(true)
                    sideBySideCluster(
                        role: .efficiency,
                        cores: eCores,
                        itemSpacing: itemSpacing,
                        span: efficiencySpan
                    )
                    Spacer(minLength: 0)
                }
                .fixedSize(horizontal: false, vertical: true)
            case let .stackedGrid(performanceColumns, efficiencyColumns, itemSpacing):
                VStack(alignment: .leading, spacing: 6) {
                    if !pCores.isEmpty {
                        stackedCluster(
                            role: .performance,
                            cores: pCores,
                            columns: performanceColumns,
                            itemSpacing: itemSpacing
                        )
                    }
                    if !eCores.isEmpty {
                        stackedCluster(
                            role: .efficiency,
                            cores: eCores,
                            columns: efficiencyColumns,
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
        role: CoreClusterRole,
        cores: [(index: Int, usage: Double)],
        itemSpacing: CGFloat,
        span: CGFloat
    ) -> some View {
        let items = gridItems(for: role, cores: cores)
        return VStack(alignment: .leading, spacing: 3) {
            clusterHeader(role: role, cores: cores)
            HStack(alignment: .bottom, spacing: itemSpacing) {
                ForEach(items) { item in
                    CoreUtilizationGauge(
                        coreIndex: item.coreIndex,
                        usage: item.usage,
                        displayLabel: item.displayLabel
                    )
                }
            }
        }
        .frame(minWidth: span, alignment: .leading)
    }

    /// 渲染多行折行网格模式下的单个集群（每行最多 12 核，避免隐藏横向滚动裁切）。
    private func stackedCluster(
        role: CoreClusterRole,
        cores: [(index: Int, usage: Double)],
        columns: Int,
        itemSpacing: CGFloat
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            clusterHeader(role: role, cores: cores)
            CoreGaugeGrid(
                items: gridItems(for: role, cores: cores),
                columns: columns,
                itemSpacing: itemSpacing
            )
        }
    }

    /// 渲染核心集群标题行（集群名 + `?` 解释徽标 + 集群平均负载 %）。
    private func clusterHeader(
        role: CoreClusterRole,
        cores: [(index: Int, usage: Double)]
    ) -> some View {
        let average = cores.isEmpty
            ? 0
            : cores.reduce(0) { $0 + CoreUtilizationBand.normalized($1.usage) } / Double(cores.count)
        return HStack(spacing: 4) {
            HStack(spacing: 3) {
                Text(LocalizedStringKey(role.titleKey))
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                MetricHelpBadge(topic: role.helpTopic)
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

/// 统一核心网格回退视图（Intel / 拓扑未通过交叉验证时使用），每行最多 12 核自动折行，避免隐藏横向滚动。
struct CoreDistribution: View {
    let usages: [Double]

    private var columnCount: Int {
        min(max(usages.count, 1), CoreGaugeLayout.maxGridColumns)
    }

    var body: some View {
        let items = usages.enumerated().map { index, usage in
            CoreGaugeGrid.Item(coreIndex: index, usage: usage, displayLabel: nil)
        }
        CoreGaugeGrid(items: items, columns: columnCount)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Logical cores")
    }
}

/// 单核瞬时利用率强度分级（仅用于可视化弧色阶，不替代系统健康评估结论）。
enum CoreUtilizationBand: Equatable {
    case low
    case moderate
    case active
    case elevated
    case saturated

    /// 将单核采样值规范化到 `0...1`，非有限数一律安全归零。
    static func normalized(_ usage: Double) -> Double {
        guard usage.isFinite else { return 0 }
        return min(max(usage, 0), 1)
    }

    /// 按固定闭区间阈值将单核利用率映射到五档强度色阶。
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

    /// 返回当前强度档位对应的双外观语义色（均经 `CPUCoreGaugeTests` 校验对比度与单调性）。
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

/// CPU 逐核环形仪表几何常量与跨度计算辅助。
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

    /// 描边走 `strokeBorder` 收在形状内侧，环内可用直径为外径减去两侧各一个线宽。
    static var ringInnerDiameter: CGFloat { gaugeDiameter - 2 * ringLineWidth }

    /// 计算单行 `itemCount` 个核心圆环在给定间距下的总宽度（单位 pt）。
    static func rowWidth(itemCount: Int, spacing: CGFloat = itemSpacing) -> CGFloat {
        guard itemCount > 0 else { return 0 }
        return CGFloat(itemCount) * itemWidth
            + CGFloat(itemCount - 1) * spacing
    }

    /// 计算单个核心集群在单行中的最小水平跨度：同时满足圆环行宽与集群标题最小安全宽度。
    static func clusterSpan(
        itemCount: Int,
        spacing: CGFloat = itemSpacing,
        minimumHeaderWidth: CGFloat = minimumClusterHeaderWidth
    ) -> CGFloat {
        guard itemCount > 0 else { return 0 }
        return max(rowWidth(itemCount: itemCount, spacing: spacing), minimumHeaderWidth)
    }
}

/// 异构 P-Core / E-Core 集群的布局模式：单行并排（携带精确集群跨度）或纵向堆叠多行网格（携带精确列数）。
enum CoreClusterArrangement: Equatable, Sendable {
    case sideBySide(
        itemSpacing: CGFloat,
        dividerSlotWidth: CGFloat,
        performanceSpan: CGFloat,
        efficiencySpan: CGFloat
    )
    case stackedGrid(
        performanceColumns: Int,
        efficiencyColumns: Int,
        itemSpacing: CGFloat
    )

    /// 当前布局方案在水平方向上实际占用的最大行宽（单位 pt）。
    var totalWidth: CGFloat {
        switch self {
        case let .sideBySide(_, dividerSlotWidth, performanceSpan, efficiencySpan):
            return performanceSpan + dividerSlotWidth + efficiencySpan
        case let .stackedGrid(performanceColumns, efficiencyColumns, itemSpacing):
            let performanceWidth = CoreGaugeLayout.rowWidth(
                itemCount: performanceColumns,
                spacing: itemSpacing
            )
            let efficiencyWidth = CoreGaugeLayout.rowWidth(
                itemCount: efficiencyColumns,
                spacing: itemSpacing
            )
            return max(performanceWidth, efficiencyWidth)
        }
    }
}

/// 根据 P/E 核数量、可用内容宽度与集群标题最小宽度计算确定的 Plan A 布局决策（纯值类型，便于离线单元测试）。
struct ClusteredCoreLayout: Equatable, Sendable {
    let arrangement: CoreClusterArrangement

    /// 当前布局实际占用的最大行宽，与 `arrangement.totalWidth` 保持单一事实来源。
    var totalWidth: CGFloat { arrangement.totalWidth }

    /// 解析 P/E 核集群的最优布局：双非空且总核数 `<= 12` 时依次尝试 `4pt` / `3pt` 间距并排，
    /// 否则降级为每行最多 12 列的纵向堆叠网格。
    static func resolve(
        performanceCount: Int,
        efficiencyCount: Int,
        availableWidth: CGFloat = CoreGaugeLayout.baselineContentWidth,
        minimumHeaderWidth: CGFloat = CoreGaugeLayout.minimumClusterHeaderWidth
    ) -> ClusteredCoreLayout {
        let pCount = max(0, performanceCount)
        let eCount = max(0, efficiencyCount)

        if pCount > 0, eCount > 0, pCount + eCount <= CoreGaugeLayout.maxGridColumns {
            for spacing in [CoreGaugeLayout.itemSpacing, CoreGaugeLayout.compactSideBySideSpacing] {
                let performanceSpan = CoreGaugeLayout.clusterSpan(
                    itemCount: pCount,
                    spacing: spacing,
                    minimumHeaderWidth: minimumHeaderWidth
                )
                let efficiencySpan = CoreGaugeLayout.clusterSpan(
                    itemCount: eCount,
                    spacing: spacing,
                    minimumHeaderWidth: minimumHeaderWidth
                )
                if performanceSpan + CoreGaugeLayout.minimumDividerSlotWidth + efficiencySpan <= availableWidth {
                    let dividerSlotWidth = min(
                        CoreGaugeLayout.maximumDividerSlotWidth,
                        availableWidth - performanceSpan - efficiencySpan
                    )
                    return ClusteredCoreLayout(
                        arrangement: .sideBySide(
                            itemSpacing: spacing,
                            dividerSlotWidth: dividerSlotWidth,
                            performanceSpan: performanceSpan,
                            efficiencySpan: efficiencySpan
                        )
                    )
                }
            }
        }

        return ClusteredCoreLayout(
            arrangement: .stackedGrid(
                performanceColumns: min(pCount, CoreGaugeLayout.maxGridColumns),
                efficiencyColumns: min(eCount, CoreGaugeLayout.maxGridColumns),
                itemSpacing: CoreGaugeLayout.itemSpacing
            )
        )
    }
}

/// 环内不画任何文本：28pt 圆环减去两侧描边只剩 22pt 可用直径，而随 Dynamic Type
/// 缩放的百分比读数最宽要 32.9pt，画进去必然压到相邻仪表上（回归锁见 `CPUCoreGaugeTests`）。
/// 占用强度改由弧长和色阶单独承担，精确数值走 `accessibilityValue` 与 tooltip。
private struct CompactCoreGaugeStyle: GaugeStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        ZStack {
            Circle()
                .strokeBorder(
                    Theme.raisedStrong,
                    lineWidth: CoreGaugeLayout.ringLineWidth
                )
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
        .help(Text(tooltipText))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabelText))
        .accessibilityValue(Text(accessibilityValueText))
    }
}

#if DEBUG
enum CoreGaugeVisualQAFixture {
    static let usages = [
        0.620, 0.549, 0.449, 0.356, 0.301, 0.256,
        0.428, 0.415, 0.332, 0.298, 0.406, 0.236,
    ]
}
#endif
