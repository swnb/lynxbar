import AppKit
import SwiftUI

/// Resolves valid macOS 14+ SF Symbol names for battery charge level, charge state, and power source.
enum BatterySymbolResolver {
    /// Returns a valid SF Symbol representing the battery icon for `snapshot`.
    /// Uses `"battery.100percent.bolt"` while charging because `"battery.75percent.bolt"` does not exist in SF Symbols.
    static func batterySymbolName(for snapshot: BatterySnapshot) -> String {
        if snapshot.chargeState == .charging {
            return "battery.100percent.bolt"
        }
        guard let level = snapshot.level, level.isFinite else {
            return "battery.75percent"
        }
        switch level {
        case ..<0.125: return "battery.0percent"
        case ..<0.375: return "battery.25percent"
        case ..<0.625: return "battery.50percent"
        case ..<0.875: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    /// Returns a valid SF Symbol representing the active `powerSource` and `chargeState`.
    static func powerSourceSymbolName(
        for powerSource: BatteryPowerSource,
        chargeState: BatteryChargeState
    ) -> String {
        switch powerSource {
        case .ac:
            return chargeState == .charging ? "bolt.fill" : "powerplug.fill"
        case .battery:
            return "battery.75percent"
        case .unknown:
            return "questionmark.circle"
        }
    }

    /// Returns an optional badge SF Symbol paired with the primary charge state label.
    static func chargeBadgeSymbolName(for chargeState: BatteryChargeState) -> String? {
        switch chargeState {
        case .charging: return "bolt.fill"
        case .charged: return "checkmark.circle.fill"
        case .notCharging: return "powerplug.fill"
        case .discharging, .unknown: return nil
        }
    }
}

/// 电池面板的纯函数格式化与系统跳转入口，便于离线单元测试并避免视图层重复拼装。
enum BatteryPanelPresentation {
    /// macOS 系统设置 → 电池深链地址。
    static let batterySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Battery-Settings.extension"
    )

    /// 按充放电状态与可用硬件诊断生成首屏功率摘要；硬件字段全缺失时返回 `nil` 交由视图回退基础状态文案。
    static func powerSummary(for snapshot: BatterySnapshot) -> String? {
        guard let hardware = snapshot.hardware else { return nil }
        var parts: [String] = []

        switch snapshot.chargeState {
        case .discharging:
            if let watts = hardware.batteryPowerWatts, watts.isFinite, watts < -0.05 {
                parts.append(String(format: "−%.1f W", abs(watts)))
            } else if let load = hardware.systemLoadWatts, load.isFinite, load > 0 {
                parts.append(
                    String(format: NSLocalizedString("System %.1f W", comment: ""), load)
                )
            }
        case .charging:
            if let watts = hardware.batteryPowerWatts, watts.isFinite, watts > 0.05 {
                parts.append(String(format: "+%.1f W", watts))
            } else if let load = hardware.systemLoadWatts, load.isFinite, load > 0 {
                parts.append(
                    String(format: NSLocalizedString("System %.1f W", comment: ""), load)
                )
            }
            if let adapter = hardware.adapterWatts, adapter > 0 {
                parts.append(
                    String(format: NSLocalizedString("%lldW adapter", comment: ""), Int64(adapter))
                )
            }
        case .charged, .notCharging:
            if let load = hardware.systemLoadWatts, load.isFinite, load > 0 {
                parts.append(
                    String(format: NSLocalizedString("System %.1f W", comment: ""), load)
                )
            }
            if let adapter = hardware.adapterWatts, adapter > 0 {
                parts.append(
                    String(format: NSLocalizedString("%lldW adapter", comment: ""), Int64(adapter))
                )
            }
        case .unknown:
            return nil
        }

        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 计算窗口内四舍五入后的整数电量变化百分点，供展示文本与正负语义着色共用同一口径。
    static func chargeDeltaPercentagePoints(for result: MetricHistoryResult) -> Int? {
        guard let delta = BatteryViewModel.chargeDelta(in: result), delta.isFinite else {
            return nil
        }
        return Int((delta * 100).rounded())
    }

    /// 将窗口内首尾电量差格式化为紧凑有符号百分比（如 `−12%`、`+18%`、`0%`），样本不足返回 `nil`。
    static func chargeDeltaLabel(for result: MetricHistoryResult) -> String? {
        guard let points = chargeDeltaPercentagePoints(for: result) else {
            return nil
        }
        if points > 0 { return "+\(points)%" }
        if points < 0 { return "−\(abs(points))%" }
        return "0%"
    }

    /// 裁剪硬件最大容量比例至展示范围 `0...1`，使新电池 101%–115% 出厂冗余与系统设置一致显示为 `100%`。
    static func maxCapacityPercent(for hardware: BatteryHardwareTelemetry?) -> Double? {
        guard let ratio = hardware?.maximumCapacityRatio, ratio.isFinite else { return nil }
        return min(1.0, max(0.0, ratio))
    }

    /// 格式化电池循环次数与设计寿命参考（如 `334 / 1000` 或 `334`）。
    static func cycleSummary(for hardware: BatteryHardwareTelemetry?) -> String? {
        guard let cycles = hardware?.cycleCount else { return nil }
        if let design = hardware?.designCycleCount, design > 0 {
            return "\(cycles) / \(design)"
        }
        return "\(cycles)"
    }

    /// 格式化电池实时充放电功率（用于详情行展示，保留正负方向符号）。
    static func signedWatts(_ watts: Double) -> String {
        guard watts.isFinite else { return NSLocalizedString("Unavailable", comment: "") }
        if watts > 0.05 { return String(format: "+%.1f W", watts) }
        if watts < -0.05 { return String(format: "−%.1f W", abs(watts)) }
        return "0.0 W"
    }

    /// 打开 macOS 系统设置的“电池”面板；深链不可达时优雅回落至系统设置应用。
    @MainActor
    static func openBatterySettings() {
        if let url = batterySettingsURL, NSWorkspace.shared.open(url) {
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}

/// 内置电池与外设电源详情页：展示实时电量与功耗瓦数、零轮询历史曲线、健康度/循环次数、耗电大头联动与外设电量。
struct BatteryPanelView: View {
    @ObservedObject var viewModel: BatteryViewModel
    var accessoryPower: AccessoryPowerViewModel? = nil
    var processViewModel: ProcessViewModel? = nil
    var onOpenCPU: (() -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil
    @State private var detailsExpanded = false

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 6) {
                headerRow
                heroCard
                if viewModel.snapshot.availability == .available {
                    chargeTrendCard
                }
                conditionCard
                if viewModel.snapshot.availability == .available,
                   let processViewModel {
                    BatteryEnergyConsumersCard(
                        processViewModel: processViewModel,
                        onOpenCPU: onOpenCPU
                    )
                }
                detailsCard
                if let accessoryPower {
                    AccessoryPowerSection(
                        viewModel: accessoryPower,
                        onOpenSettings: onOpenSettings
                    )
                }
                footerInfo
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .task(id: viewModel.snapshot.availability) {
            guard viewModel.snapshot.availability == .available,
                  let processViewModel else {
                return
            }
            let targetRange = processViewModel.recentAttributionRange == .minute
                ? .hour
                : processViewModel.recentAttributionRange
            processViewModel.refreshRecentAttribution(for: targetRange)
        }
    }

    /// 顶部标题与当前电源来源指示。
    private var headerRow: some View {
        HStack {
            Label("Battery", systemImage: batteryIcon)
                .font(Theme.Font.title2.weight(.bold))
                .foregroundStyle(Theme.battery)
            Spacer()
            Label(powerSourceLabel, systemImage: powerSourceIcon)
                .font(Theme.Font.caption.weight(.medium))
                .foregroundStyle(powerSourceColor)
        }
        .frame(height: 28)
    }

    /// 电量百分比、充放电状态胶囊、实时功耗/适配器摘要与统一 `LynxProgressBar` 进度条。
    private var heroCard: some View {
        let showsPowerHelp = BatteryPanelPresentation.powerSummary(for: viewModel.snapshot) != nil
        return V2Card(accentTint: viewModel.snapshot.chargeState == .charging ? Theme.health : nil) {
            VStack(spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(levelLabel)
                                .font(
                                    viewModel.snapshot.level == nil
                                        ? Theme.Font.title.weight(.bold)
                                        : Theme.Font.metricValue.weight(.bold)
                                )
                                .foregroundStyle(
                                    viewModel.snapshot.level == nil
                                        ? Theme.secondaryInk : Theme.battery
                                )
                                .monospacedDigit()
                                .lynxNumericTransition()
                            chargeStateBadge
                        }
                        HStack(spacing: 3) {
                            Text(primaryStatusDetail)
                                .font(Theme.Font.microMono)
                                .foregroundStyle(Theme.mutedInk)
                                .monospacedDigit()
                                .lineLimit(1)
                            if showsPowerHelp {
                                MetricHelpBadge(topic: .batteryPowerAndSystemLoad)
                            }
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        Text(timeLabel)
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.mutedInk)
                        Text(remainingTimeLabel)
                            .font(Theme.Font.title3Rounded.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .monospacedDigit()
                    }
                }

                LynxProgressBar(
                    value: viewModel.snapshot.level ?? 0,
                    tint: viewModel.snapshot.chargeState == .charging ? Theme.health : Theme.battery,
                    height: 6
                )
                .opacity(viewModel.snapshot.level == nil ? 0.25 : 1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .accessibilityElement(children: showsPowerHelp ? .contain : .combine)
            .accessibilityLabel("Battery status")
        }
    }

    /// 多时间窗电量历史趋势卡（`1h / 5h / 1d`），由零轮询系统电源事件与前台/后台采样共同驱动。
    private var chargeTrendCard: some View {
        let deltaPoints = BatteryPanelPresentation.chargeDeltaPercentagePoints(for: viewModel.historyResult)
        let deltaLabel = BatteryPanelPresentation.chargeDeltaLabel(for: viewModel.historyResult)
        let warmupStatus = deltaLabel == nil ? visibleHistoryStatus(viewModel.historyResult) : nil

        return V2Card {
            VStack(alignment: .leading, spacing: V2LayoutPolicy.chartHeaderToPlot) {
                IconSectionHeader(
                    systemName: "chart.xyaxis.line",
                    title: "Charge trend",
                    tint: Theme.battery,
                    accessibilityLabel: "Battery charge history"
                ) {
                    HStack(spacing: 6) {
                        if let deltaLabel {
                            Text(deltaLabel)
                                .font(Theme.Font.microMono.weight(.semibold))
                                .foregroundStyle((deltaPoints ?? 0) > 0 ? Theme.health : Theme.secondaryInk)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        RangePicker(
                            ranges: BatteryViewModel.allowedRanges,
                            selection: viewModel.selectedRange,
                            select: viewModel.selectRange
                        )
                    }
                }
                if let warmupStatus {
                    Text(warmupStatus)
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                }
                PercentHistoryChart(
                    result: viewModel.historyResult,
                    color: Theme.battery
                )
            }
            .padding(10)
            .frame(height: warmupStatus == nil ? 148 : 158)
        }
    }

    /// 电池健康度（最大容量 % 与循环次数）、低电量模式与内置电池机型专属 macOS 电池设置直达按钮。
    private var conditionCard: some View {
        V2Card {
            VStack(spacing: 0) {
                IconSectionHeader(
                    systemName: "heart.text.square",
                    title: "Power & condition",
                    tint: healthColor,
                    accessibilityLabel: "Battery power and condition"
                ) {
                    if viewModel.snapshot.availability == .available {
                        BatteryHeaderLinkButton(
                            title: "Battery Settings",
                            systemName: "arrow.up.forward.app",
                            tint: Theme.secondaryInk,
                            accessibilityLabel: NSLocalizedString("Open macOS Battery Settings", comment: ""),
                            action: { BatteryPanelPresentation.openBatterySettings() }
                        )
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)

                HStack {
                    ContextColumn(
                        systemName: healthIcon,
                        label: "Battery health",
                        value: healthLabel,
                        detail: healthDetail,
                        color: healthColor,
                        helpTopic: .batteryHealthAndCycles
                    )
                    Divider().overlay(Theme.divider)
                    ContextColumn(
                        systemName: "leaf",
                        label: "Low Power Mode",
                        value: viewModel.snapshot.isLowPowerModeEnabled
                            ? NSLocalizedString("On", comment: "")
                            : NSLocalizedString("Off", comment: ""),
                        detail: lowPowerDetail,
                        color: viewModel.snapshot.isLowPowerModeEnabled
                            ? Theme.warning : Theme.battery,
                        helpTopic: .batteryLowPowerMode
                    )
                }
                .padding(.horizontal, 10)
                .frame(height: 74)
            }
        }
    }

    /// 可展开硬件诊断详情卡：动态渲染设备名、循环次数、最大容量、适配器、实时功率、可选温度与数据来源。
    private var detailsCard: some View {
        let rows = detailRows
        return V2Card {
            DisclosureRow(
                title: "Details",
                subtitle: "",
                systemName: "info.circle",
                tint: Theme.secondaryInk,
                accessibilityLabel: "Battery details",
                isExpanded: $detailsExpanded
            ) {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 {
                            Divider().overlay(Theme.divider)
                        }
                        BatteryDetailRow(label: row.label, value: row.value, helpTopic: row.helpTopic)
                    }
                }
            }
        }
        .frame(minHeight: 42, alignment: .top)
    }

    /// 底部数据口径说明。
    private var footerInfo: some View {
        HStack(spacing: 8) {
            Image(systemName: availabilityIcon)
                .foregroundStyle(availabilityColor)
                .accessibilityHidden(true)
            Text(availabilityDetail)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.mutedInk)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// 按可用硬件字段动态构造详情行，避免为不支持的传感器展示伪造占位值。
    private var detailRows: [BatteryDetailItem] {
        var rows: [BatteryDetailItem] = [
            BatteryDetailItem(
                label: "Device",
                value: viewModel.snapshot.name ?? NSLocalizedString("Unavailable", comment: "")
            )
        ]
        if let hardware = viewModel.snapshot.hardware {
            if let cycles = BatteryPanelPresentation.cycleSummary(for: hardware) {
                rows.append(BatteryDetailItem(label: "Cycle count", value: cycles))
            }
            if let maxCap = BatteryPanelPresentation.maxCapacityPercent(for: hardware) {
                rows.append(BatteryDetailItem(label: "Maximum capacity", value: Formatters.percent(maxCap)))
            }
            if let adapterWatts = hardware.adapterWatts {
                rows.append(BatteryDetailItem(label: "Adapter", value: "\(adapterWatts) W"))
            }
            if let batteryWatts = hardware.batteryPowerWatts {
                rows.append(BatteryDetailItem(
                    label: "Charge / discharge",
                    value: BatteryPanelPresentation.signedWatts(batteryWatts),
                    helpTopic: .batteryPowerAndSystemLoad
                ))
            }
            if let systemWatts = hardware.systemLoadWatts {
                rows.append(BatteryDetailItem(
                    label: "System power",
                    value: String(format: "%.1f W", systemWatts),
                    helpTopic: .batteryPowerAndSystemLoad
                ))
            }
            if let temp = hardware.temperatureCelsius {
                rows.append(BatteryDetailItem(label: "Temperature", value: String(format: "%.1f °C", temp)))
            }
        }
        rows.append(BatteryDetailItem(
            label: "Data source",
            value: viewModel.snapshot.hardware != nil
                ? NSLocalizedString("macOS power sources & IOKit", comment: "")
                : NSLocalizedString("macOS power sources", comment: "")
        ))
        return rows
    }

    private var levelLabel: String {
        viewModel.snapshot.level
            .map(Formatters.percent) ?? NSLocalizedString("No battery", comment: "")
    }

    private var chargeStateLabel: String {
        switch viewModel.snapshot.chargeState {
        case .charging: return NSLocalizedString("Charging", comment: "")
        case .charged: return NSLocalizedString("Charged", comment: "")
        case .discharging: return NSLocalizedString("Discharging", comment: "")
        case .notCharging: return NSLocalizedString("Not charging", comment: "")
        case .unknown: return NSLocalizedString("Unknown", comment: "")
        }
    }

    private var chargeStateColor: Color {
        switch viewModel.snapshot.chargeState {
        case .charging, .charged: return Theme.health
        case .discharging, .notCharging: return Theme.secondaryInk
        case .unknown: return Theme.mutedInk
        }
    }

    private var primaryStatusDetail: String {
        if let hardwareSummary = BatteryPanelPresentation.powerSummary(for: viewModel.snapshot) {
            return hardwareSummary
        }
        switch viewModel.snapshot.chargeState {
        case .charging, .charged, .notCharging:
            return NSLocalizedString("External power connected", comment: "")
        case .discharging:
            return NSLocalizedString("Running on battery", comment: "")
        case .unknown:
            return viewModel.snapshot.availability == .available
                ? NSLocalizedString("Status unavailable", comment: "")
                : NSLocalizedString("No internal battery", comment: "")
        }
    }

    /// Renders a highlighted capsule badge with icon while charging or on external power, falling back to plain state text otherwise.
    @ViewBuilder
    private var chargeStateBadge: some View {
        let state = viewModel.snapshot.chargeState
        if let badgeSymbol = BatterySymbolResolver.chargeBadgeSymbolName(for: state) {
            let tint = chargeStateColor
            HStack(spacing: 4) {
                Image(systemName: badgeSymbol)
                    .font(Theme.Font.micro.weight(.semibold))
                    .accessibilityHidden(true)
                Text(chargeStateLabel)
                    .font(Theme.Font.caption.weight(.semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(state == .charging ? 0.14 : 0.10))
            .clipShape(Capsule(style: .circular))
            .overlay {
                Capsule(style: .circular)
                    .strokeBorder(tint.opacity(state == .charging ? 0.28 : 0.18), lineWidth: 0.5)
            }
            .lineLimit(1)
        } else {
            Text(chargeStateLabel)
                .font(Theme.Font.subheadline.weight(.semibold))
                .foregroundStyle(chargeStateColor)
                .lineLimit(1)
        }
    }

    /// Returns the semantic color used for the top-right power source indicator.
    private var powerSourceColor: Color {
        viewModel.snapshot.chargeState == .charging ? Theme.health : Theme.secondaryInk
    }

    private var powerSourceLabel: String {
        switch viewModel.snapshot.powerSource {
        case .ac: return NSLocalizedString("AC power", comment: "")
        case .battery: return NSLocalizedString("Battery power", comment: "")
        case .unknown: return NSLocalizedString("Unknown", comment: "")
        }
    }

    /// Returns a valid SF Symbol name for the current power source and charging status.
    private var powerSourceIcon: String {
        BatterySymbolResolver.powerSourceSymbolName(
            for: viewModel.snapshot.powerSource,
            chargeState: viewModel.snapshot.chargeState
        )
    }

    /// Returns a valid SF Symbol name representing the internal battery's charge state and level.
    private var batteryIcon: String {
        BatterySymbolResolver.batterySymbolName(for: viewModel.snapshot)
    }

    private var timeLabel: String {
        switch viewModel.snapshot.chargeState {
        case .charging:
            return NSLocalizedString("Until full", comment: "")
        case .discharging:
            return NSLocalizedString("Remaining", comment: "")
        case .charged, .notCharging, .unknown:
            return NSLocalizedString("Time estimate", comment: "")
        }
    }

    private var remainingTimeLabel: String {
        if viewModel.snapshot.chargeState == .charged {
            return NSLocalizedString("Not needed", comment: "")
        }
        return viewModel.snapshot.timeRemaining
            .map(Formatters.duration) ?? NSLocalizedString("Unavailable", comment: "")
    }

    private var healthStateWord: String? {
        switch viewModel.snapshot.health {
        case .good: return NSLocalizedString("Good", comment: "")
        case .fair: return NSLocalizedString("Fair", comment: "")
        case .poor: return NSLocalizedString("Poor", comment: "")
        case .unknown: return nil
        }
    }

    private var healthLabel: String {
        if let condition = viewModel.snapshot.healthCondition {
            return NSLocalizedString(condition, comment: "")
        }
        if let maxCap = BatteryPanelPresentation.maxCapacityPercent(for: viewModel.snapshot.hardware) {
            return Formatters.percent(maxCap)
        }
        return healthStateWord ?? NSLocalizedString("Unavailable", comment: "")
    }

    private var healthDetail: String? {
        if viewModel.snapshot.healthCondition != nil {
            return NSLocalizedString("Service recommended", comment: "")
        }
        if BatteryPanelPresentation.maxCapacityPercent(for: viewModel.snapshot.hardware) != nil {
            if let cycles = viewModel.snapshot.hardware?.cycleCount {
                if let healthStateWord {
                    return String(
                        format: NSLocalizedString("%lld cycles · %@", comment: ""),
                        Int64(cycles),
                        healthStateWord
                    )
                }
                return String(format: NSLocalizedString("%lld cycles", comment: ""), Int64(cycles))
            }
            return healthStateWord
        }
        if let cycles = viewModel.snapshot.hardware?.cycleCount {
            return String(format: NSLocalizedString("%lld cycles", comment: ""), Int64(cycles))
        }
        switch viewModel.snapshot.health {
        case .good: return NSLocalizedString("No service issue reported", comment: "")
        case .fair: return NSLocalizedString("Capacity may be limited", comment: "")
        case .poor: return NSLocalizedString("Service may be required", comment: "")
        case .unknown: return nil
        }
    }

    private var healthColor: Color {
        if viewModel.snapshot.healthCondition != nil { return Theme.critical }
        switch viewModel.snapshot.health {
        case .good: return Theme.health
        case .fair: return Theme.warning
        case .poor: return Theme.critical
        case .unknown:
            if let maxCap = BatteryPanelPresentation.maxCapacityPercent(for: viewModel.snapshot.hardware) {
                return maxCap >= 0.80 ? Theme.health : Theme.warning
            }
            return Theme.secondaryInk
        }
    }

    private var healthIcon: String {
        if viewModel.snapshot.healthCondition != nil { return "exclamationmark.octagon" }
        switch viewModel.snapshot.health {
        case .good: return "checkmark.circle"
        case .fair: return "exclamationmark.triangle"
        case .poor: return "exclamationmark.octagon"
        case .unknown:
            if let maxCap = BatteryPanelPresentation.maxCapacityPercent(for: viewModel.snapshot.hardware) {
                return maxCap >= 0.80 ? "checkmark.circle" : "exclamationmark.triangle"
            }
            return "questionmark.circle"
        }
    }

    private var lowPowerDetail: String? {
        viewModel.snapshot.isLowPowerModeEnabled
            ? NSLocalizedString("Performance is reduced", comment: "")
            : NSLocalizedString("Standard performance", comment: "")
    }

    private var availabilityIcon: String {
        viewModel.snapshot.availability == .available
            ? "checkmark.circle" : "info.circle"
    }

    private var availabilityColor: Color {
        viewModel.snapshot.availability == .available
            ? Theme.health : Theme.secondaryInk
    }

    private var availabilityDetail: String {
        viewModel.snapshot.availability == .available
            ? NSLocalizedString("Battery status uses macOS power-source data.", comment: "")
            : NSLocalizedString("This Mac reports no internal battery.", comment: "")
    }
}

/// 复用 P0 近期 CPU 归因结果的轻量耗电大头卡片，支持一键跳转至 CPU 面板深入排查或结束异常应用。
private struct BatteryEnergyConsumersCard: View {
    @ObservedObject var processViewModel: ProcessViewModel
    let onOpenCPU: (() -> Void)?

    var body: some View {
        let entries = Array(processViewModel.recentAppsRanking.entries.prefix(3))
        if !entries.isEmpty {
            V2Card {
                VStack(spacing: 0) {
                    IconSectionHeader(
                        systemName: "flame",
                        title: "Top energy consumers",
                        tint: Theme.battery,
                        accessibilityLabel: "Top energy consumers"
                    ) {
                        if let onOpenCPU {
                            BatteryHeaderLinkButton(
                                title: "Inspect in CPU",
                                systemName: "chevron.right",
                                tint: Theme.selection,
                                accessibilityLabel: NSLocalizedString("Inspect top energy consumers in CPU", comment: ""),
                                action: onOpenCPU
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)

                    HStack {
                        Text(
                            String(
                                format: NSLocalizedString("Based on recent CPU load (%@)", comment: ""),
                                processViewModel.recentAppsRanking.range.rawValue
                            )
                        )
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)

                    Divider().overlay(Theme.divider)

                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 {
                            Divider().overlay(Theme.divider)
                        }
                        BatteryEnergyConsumerRow(entry: entry, onTap: onOpenCPU)
                    }
                }
            }
        }
    }
}

/// 单个近期高耗能应用摘要行：展示应用图标、名称与窗口平均 CPU 占比，支持点击直达 CPU 面板。
private struct BatteryEnergyConsumerRow: View {
    let entry: RecentAppCPUEntry
    let onTap: (() -> Void)?
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        if let onTap {
            Button(action: onTap) {
                rowContent
                    .v2InteractiveSurface()
                    .background(isHovered ? Theme.hoverFill : Color.clear)
                    .overlay {
                        if isFocused {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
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
                    format: NSLocalizedString("%@, average CPU %@", comment: ""),
                    entry.displayName,
                    Formatters.percent(entry.windowAverageRatio)
                )
            )
        } else {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(spacing: 8) {
            AppAttributionIconView(
                kind: entry.key.kind,
                bundlePath: entry.bundlePath,
                sampleProcess: entry.primaryActionProcess ?? entry.activeProcesses.first,
                size: 16
            )
            Text(entry.displayName)
                .font(Theme.Font.caption.weight(.medium))
                .foregroundStyle(entry.isRunningNow ? Theme.ink : Theme.secondaryInk)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(Formatters.percent(entry.windowAverageRatio))
                .font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
    }
}

/// 电池卡片头部紧凑跳转按钮（含悬浮底色、焦点描边与 `v2InteractiveSurface` 合规命中区）。
private struct BatteryHeaderLinkButton: View {
    let title: String
    let systemName: String
    let tint: Color
    let accessibilityLabel: String
    let action: () -> Void
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(LocalizedStringKey(title))
                    .font(Theme.Font.micro.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: systemName)
                    .font(Theme.Font.micro.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(isHovered ? Theme.ink : tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .v2InteractiveSurface()
            .background(isHovered ? Theme.hoverFill : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .stroke(Theme.selection, lineWidth: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .accessibilityLabel(accessibilityLabel)
    }
}

/// 电池硬件诊断详情单行数据模型，关联本地化标题、格式化数值与可选指标解释主题。
private struct BatteryDetailItem {
    let label: String
    let value: String
    var helpTopic: MetricHelpTopic? = nil
}

/// 电池硬件诊断详情单行，支持在功率术语旁附加 `?` 悬停解释。
private struct BatteryDetailRow: View {
    let label: String
    let value: String
    var helpTopic: MetricHelpTopic? = nil

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 3) {
                Text(LocalizedStringKey(label))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                if let helpTopic {
                    MetricHelpBadge(topic: helpTopic)
                }
            }
            Spacer()
            Text(value)
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
                .lineLimit(1)
        }
        .font(Theme.Font.caption)
        .padding(.horizontal, 10)
        .frame(height: 34)
        .accessibilityElement(children: helpTopic == nil ? .combine : .contain)
    }
}
