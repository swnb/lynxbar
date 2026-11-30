import SwiftUI

struct DiskPanelView: View {
    @ObservedObject var viewModel: DiskViewModel
    @ObservedObject private var settings = Settings.shared
    @State private var volumesExpanded = false
    @State private var selectedProcess: DiskProcessProvider.Usage?
    private let openCleanup: () -> Void

    init(
        viewModel: DiskViewModel,
        openCleanup: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel
        self.openCleanup = openCleanup
    }

    private var primary: DiskVolume? { viewModel.snapshot.primaryVolume }
    private var otherVolumes: [DiskVolume] {
        viewModel.snapshot.volumes.filter { $0.id != primary?.id }
    }
    private var physicalDisks: [PhysicalDiskActivity] {
        viewModel.activitySnapshot.disks
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                headerRow
                primaryCapacityCard
                if isStorageConstrained {
                    // 存储处于 Attention/Critical 时，将安全清理行动卡片置顶至主卷容量卡正下方，一步直达清理。
                    safeCleanupCard
                }
                activityHeroRow
                activityTrendCard
                processActivityCard
                if !isStorageConstrained {
                    safeCleanupCard
                }
                capacityTrendCard
                disksAndVolumesCard
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .sheet(item: $selectedProcess) { process in
            DiskProcessWriteTargetsSheet(process: process)
        }
    }

    // MARK: - 顶部标题行

    private var headerRow: some View {
        HStack {
            Label("Disk", systemImage: "externaldrive")
                .font(Theme.Font.title2.weight(.bold))
                .foregroundStyle(Theme.disk)
            Spacer()
            CompactRefreshButton(
                isRefreshing: viewModel.isRefreshing,
                hasError: viewModel.lastSampleFailed,
                tint: Theme.disk,
                accessibilityLabel: NSLocalizedString(
                    "Refresh disk capacity",
                    comment: ""
                ),
                helpText: refreshHelp,
                action: viewModel.refreshNow
            )
        }
        .frame(height: 28)
    }

    // MARK: - 主卷容量摘要卡

    private var primaryCapacityCard: some View {
        V2Card(accentTint: storageColor) {
            if let primary {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 9) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(storageTint.opacity(0.14))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(storageTint.opacity(0.26), lineWidth: 0.5)
                                }
                            Image(systemName: "externaldrive.fill")
                                .font(Theme.Font.title3.weight(.semibold))
                                .foregroundStyle(storageTint)
                        }
                        .frame(width: 30, height: 30)
                        .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(primary.name)
                                .font(Theme.Font.body.weight(.semibold))
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                Circle().fill(storageColor).frame(width: 6, height: 6)
                                Text(LocalizedStringKey(storageState))
                                    .font(Theme.Font.caption.weight(.medium))
                                    .foregroundStyle(storageColor)
                                Image(systemName: "info.circle")
                                    .font(Theme.Font.micro.weight(.medium))
                                    .foregroundStyle(Theme.mutedInk)
                                    .help(thresholdTooltip)
                                    .accessibilityLabel("Storage thresholds")
                                    .accessibilityValue(thresholdTooltip)
                            }
                        }
                        Spacer()
                        Text(Formatters.percent(primary.usage))
                            .font(Theme.Font.metricValue.weight(.bold))
                            .foregroundStyle(storageTint)
                            .monospacedDigit()
                            .lynxNumericTransition()
                    }

                    LynxProgressBar(
                        value: primary.usage,
                        tint: storageTint,
                        height: 6
                    )

                    HStack {
                        Text(
                            String(
                                format: NSLocalizedString("%@ of %@", comment: ""),
                                Formatters.bytes(primary.usedBytes),
                                Formatters.bytes(primary.totalBytes)
                            )
                        )
                        Spacer()
                        Text(
                            String(
                                format: NSLocalizedString("%@ free", comment: ""),
                                Formatters.bytes(primary.freeBytes)
                            )
                        )
                        .foregroundStyle(isStorageConstrained ? storageColor : Theme.secondaryInk)
                        .fontWeight(isStorageConstrained ? .semibold : .regular)
                    }
                    .font(Theme.Font.captionMono)
                    .foregroundStyle(Theme.secondaryInk)
                    .lynxNumericTransition()
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
            } else {
                Text("Collecting disk capacity…")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.mutedInk)
                    .frame(maxWidth: .infinity)
                    .padding(20)
            }
        }
    }

    // MARK: - 实时读写活动双 Hero 卡

    private var activityHeroRow: some View {
        HStack(spacing: 8) {
            V2Card {
                DiskRateHero(
                    label: "Read",
                    rateText: formattedActivityRate(viewModel.activitySnapshot.readBytesPerSecond),
                    iopsText: formattedActivityIOPS(viewModel.activitySnapshot.readOpsPerSecond),
                    systemName: "arrow.down.circle",
                    color: Theme.diskRead
                )
            }
            V2Card {
                DiskRateHero(
                    label: "Write",
                    rateText: formattedActivityRate(viewModel.activitySnapshot.writeBytesPerSecond),
                    iopsText: formattedActivityIOPS(viewModel.activitySnapshot.writeOpsPerSecond),
                    systemName: "arrow.up.circle",
                    color: Theme.diskWrite
                )
            }
        }
    }

    // MARK: - 读写活动趋势卡（含区间累计读写摘要）

    private var activityTrendCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 0) {
                VStack(
                    alignment: .leading,
                    spacing: V2LayoutPolicy.chartHeaderToPlot
                ) {
                    IconSectionHeader(
                        systemName: "waveform.path.ecg",
                        title: "Activity",
                        tint: Theme.disk,
                        accessibilityLabel: "Disk activity throughput"
                    ) {
                        HStack(spacing: 6) {
                            DiskActivitySeriesLegend()
                            LynxSegmentedPill(
                                options: DiskViewModel.allowedActivityRanges,
                                selection: viewModel.selectedActivityRange,
                                title: \.rawValue,
                                minItemWidth: 25,
                                itemHeight: 19,
                                onSelect: viewModel.selectActivityRange
                            )
                            .accessibilityLabel("Disk activity range")
                        }
                    }

                    DiskActivityThroughputChart(
                        read: viewModel.readHistoryResult,
                        write: viewModel.writeHistoryResult
                    )
                }
                .padding(.horizontal, 10)
                .padding(.top, 9)
                .padding(.bottom, 6)
                .frame(height: 136)

                Divider().overlay(Theme.divider)

                DiskActivityRangeTotalsStrip(totals: viewModel.selectedActivityTotals)
            }
        }
    }

    // MARK: - 读写进程排行卡（点击查看具体写入路径）

    private var processActivityCard: some View {
        V2Card {
            DiskProcessActivityCard(
                usages: viewModel.processActivity,
                availability: viewModel.processAttributionAvailability,
                onSelect: { selectedProcess = $0 }
            )
        }
    }

    // MARK: - 安全释放空间卡片

    private var safeCleanupCard: some View {
        V2Card(accentTint: isStorageConstrained ? storageColor : nil) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill((isStorageConstrained ? storageColor : Theme.disk).opacity(0.14))
                    Image(systemName: "trash.slash")
                        .font(Theme.Font.callout.weight(.semibold))
                        .foregroundStyle(isStorageConstrained ? storageColor : Theme.disk)
                }
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Free up space safely")
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Text("Review exact files before moving them to Trash")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                LynxActionPillButton(
                    title: "Review Files…",
                    tint: isStorageConstrained ? storageColor : Theme.disk,
                    isProminent: isStorageConstrained,
                    action: openCleanup
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
        }
    }

    // MARK: - 磁盘容量趋势卡（低频）

    private var capacityTrendCard: some View {
        V2Card {
            VStack(
                alignment: .leading,
                spacing: V2LayoutPolicy.chartHeaderToPlot
            ) {
                IconSectionHeader(
                    systemName: "chart.xyaxis.line",
                    title: "Capacity trend",
                    tint: Theme.disk,
                    accessibilityLabel: "Disk capacity used"
                ) {
                    HStack(spacing: 6) {
                        LynxSegmentedPill(
                            options: DiskViewModel.allowedRanges,
                            selection: viewModel.selectedRange,
                            title: \.rawValue,
                            minItemWidth: 25,
                            itemHeight: 19,
                            onSelect: viewModel.selectRange
                        )
                        .accessibilityLabel("Disk capacity range")
                        Image(systemName: "clock")
                            .font(Theme.Font.caption.weight(.medium))
                            .foregroundStyle(Theme.mutedInk)
                            .help(settings.diskCapacityCadence.scheduleLabel)
                            .accessibilityLabel("Sampling schedule")
                            .accessibilityValue(
                                Text(LocalizedStringKey(
                                    settings.diskCapacityCadence.scheduleLabel
                                ))
                            )
                        Image(systemName: "info.circle")
                            .font(Theme.Font.caption.weight(.medium))
                            .foregroundStyle(Theme.mutedInk)
                            .help(NSLocalizedString(
                                "Capacity trend · not disk I/O",
                                comment: ""
                            ))
                            .accessibilityLabel("Capacity trend, not disk I/O")
                    }
                }
                PercentHistoryChart(
                    result: viewModel.historyResult,
                    color: Theme.disk,
                    // 慢 cadence 使用有界的 forward-only 展示段，不能让
                    // 10 分钟到 1 天的采样周期等比例变成 UI 延迟。
                    cadenceHint: settings.diskCapacityCadence.rawValue
                )
            }
            .padding(10)
            .frame(height: 164)
        }
    }

    // MARK: - 物理磁盘与已挂载卷折叠卡

    private var disksAndVolumesCard: some View {
        V2Card {
            DisclosureRow(
                title: "Disks & volumes",
                subtitle: disksAndVolumesSubtitle,
                systemName: "externaldrive",
                tint: Theme.disk,
                accessibilityLabel: "Physical disks and mounted volumes",
                isExpanded: $volumesExpanded
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    if !physicalDisks.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Physical disks")
                                .font(Theme.Font.micro.weight(.semibold))
                                .foregroundStyle(Theme.mutedInk)
                            ForEach(physicalDisks) { disk in
                                PhysicalDiskActivityRow(
                                    disk: disk,
                                    isReady: viewModel.activitySnapshot.availability == .ready
                                )
                            }
                        }
                        if !otherVolumes.isEmpty {
                            Divider().overlay(Theme.divider)
                        }
                    }

                    if otherVolumes.isEmpty {
                        if physicalDisks.isEmpty {
                            Text("No additional volumes")
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.mutedInk)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Mounted volumes")
                                .font(Theme.Font.micro.weight(.semibold))
                                .foregroundStyle(Theme.mutedInk)
                            ForEach(otherVolumes) { volume in
                                VStack(spacing: 4) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(volume.name)
                                                .font(Theme.Font.subheadline.weight(.medium))
                                            Text("\(volume.fileSystem) · \(volume.mountPoint)")
                                                .font(Theme.Font.micro)
                                                .foregroundStyle(Theme.mutedInk)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text(Formatters.percent(volume.usage))
                                            .font(Theme.Font.caption.weight(.medium))
                                            .monospacedDigit()
                                    }
                                    LynxProgressBar(value: volume.usage, tint: Theme.disk, height: 4)
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(minHeight: 42, alignment: .top)
    }

    // MARK: - 展示辅助属性

    private var disksAndVolumesSubtitle: String {
        if physicalDisks.isEmpty {
            return String(
                format: NSLocalizedString("%lld mounted volumes", comment: ""),
                viewModel.snapshot.volumes.count
            )
        }
        return String(
            format: NSLocalizedString("%lld physical disks · %lld volumes", comment: ""),
            physicalDisks.count,
            viewModel.snapshot.volumes.count
        )
    }

    private func formattedActivityRate(_ bytesPerSecond: Double) -> String {
        switch viewModel.activitySnapshot.availability {
        case .ready:
            return Formatters.rate(bytesPerSecond)
        case .collecting, .unavailable:
            return "—"
        }
    }

    private func formattedActivityIOPS(_ opsPerSecond: Double) -> String {
        switch viewModel.activitySnapshot.availability {
        case .ready:
            return Formatters.iops(opsPerSecond)
        case .collecting:
            return NSLocalizedString("Collecting…", comment: "")
        case .unavailable:
            return NSLocalizedString("Unavailable", comment: "")
        }
    }

    private var isStorageConstrained: Bool {
        storageState == "Storage critical" || storageState == "Storage needs attention"
    }

    private var storageTint: Color {
        switch storageState {
        case "Storage critical": return Theme.critical
        case "Storage needs attention": return Theme.warning
        default: return Theme.disk
        }
    }

    private var thresholdTooltip: String {
        let attention = NSLocalizedString("below 15% or 30 GB free", comment: "")
        let critical = NSLocalizedString("below 5% or 10 GB free", comment: "")
        return "\(NSLocalizedString("Attention", comment: "")): \(attention) · \(NSLocalizedString("Critical", comment: "")): \(critical)"
    }

    private var storageState: String {
        guard let primary else { return "Collecting" }
        let fraction = primary.totalBytes > 0
            ? Double(primary.freeBytes) / Double(primary.totalBytes)
            : 0
        if fraction <= 0.05 || primary.freeBytes <= SystemHealthEvaluator.diskCriticalBytes {
            return "Storage critical"
        }
        if fraction <= 0.15 || primary.freeBytes <= SystemHealthEvaluator.diskAttentionBytes {
            return "Storage needs attention"
        }
        return "Storage healthy"
    }

    private var storageColor: Color {
        switch storageState {
        case "Storage critical": return Theme.critical
        case "Storage needs attention": return Theme.warning
        default: return Theme.health
        }
    }

    private var refreshHelp: String {
        if viewModel.isRefreshing {
            return NSLocalizedString("Refreshing disk capacity…", comment: "")
        }
        if viewModel.lastSampleFailed {
            return NSLocalizedString(
                "Refresh failed · showing the last successful sample",
                comment: ""
            )
        }
        if let lastSuccessfulSampleAt = viewModel.lastSuccessfulSampleAt {
            return String(
                format: NSLocalizedString("Refresh now · last updated %@", comment: ""),
                Formatters.clockTime(lastSuccessfulSampleAt)
            )
        }
        return NSLocalizedString("Refresh disk capacity", comment: "")
    }
}

// MARK: - 磁盘活动子组件

private struct DiskRateHero: View {
    let label: String
    let rateText: String
    let iopsText: String
    let systemName: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: systemName)
                    .font(Theme.Font.callout.weight(.semibold))
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(label))
                    .font(Theme.Font.caption.weight(.medium))
                    .foregroundStyle(Theme.secondaryInk)
                Spacer(minLength: 2)
                Text(iopsText)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Text(rateText)
                .font(Theme.Font.statValue.weight(.bold))
                .foregroundStyle(color)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .lynxNumericTransition()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 52)
        .accessibilityElement(children: .combine)
    }
}

private struct DiskActivityRangeTotalsStrip: View {
    let totals: DiskRangeTransferTotals

    var body: some View {
        HStack(spacing: 8) {
            Text(
                String(
                    format: NSLocalizedString("Total (%@)", comment: ""),
                    totals.range.rawValue
                )
            )
            .font(Theme.Font.micro.weight(.semibold))
            .foregroundStyle(Theme.secondaryInk)

            HStack(spacing: 3) {
                Text("R")
                    .font(Theme.Font.micro.weight(.bold))
                    .foregroundStyle(Theme.diskRead)
                Text(formatted(totals.readBytes))
                    .font(Theme.Font.microMono.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .monospacedDigit()
            }

            HStack(spacing: 3) {
                Text("W")
                    .font(Theme.Font.micro.weight(.bold))
                    .foregroundStyle(Theme.diskWrite)
                Text(formatted(totals.writeBytes))
                    .font(Theme.Font.microMono.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .monospacedDigit()
            }

            Spacer(minLength: 4)

            Text(coverageText)
                .font(Theme.Font.micro)
                .foregroundStyle(coverageColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            String(
                format: NSLocalizedString(
                    "%@ disk totals, read %@, written %@, %@",
                    comment: ""
                ),
                totals.range.rawValue,
                formatted(totals.readBytes),
                formatted(totals.writeBytes),
                coverageText
            )
        )
    }

    private func formatted(_ bytes: UInt64?) -> String {
        bytes.map(Formatters.bytes) ?? "—"
    }

    private var coverageText: String {
        switch totals.status {
        case .complete:
            return NSLocalizedString("Recorded", comment: "")
        case .partial:
            let covered = min(totals.readCoveredDuration, totals.writeCoveredDuration)
            return Formatters.compactDuration(covered)
        case .collecting:
            return NSLocalizedString("Collecting…", comment: "")
        case .unavailable:
            return NSLocalizedString("Unavailable", comment: "")
        }
    }

    private var coverageColor: Color {
        switch totals.status {
        case .complete: return Theme.health
        case .partial, .collecting: return Theme.mutedInk
        case .unavailable: return Theme.warning
        }
    }
}

private struct DiskProcessActivityCard: View {
    let usages: [DiskProcessProvider.Usage]
    let availability: DiskProcessAttributionAvailability
    let onSelect: (DiskProcessProvider.Usage) -> Void

    var body: some View {
        VStack(spacing: 0) {
            IconSectionHeader(
                systemName: "list.number",
                title: "Processes",
                tint: Theme.disk,
                accessibilityLabel: "Top disk processes"
            ) {
                HStack(spacing: 6) {
                    RankingOverflowHint(
                        rowCount: usages.count,
                        visibleRowCount: 3
                    )
                    Label("Current user", systemImage: "person")
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(Theme.mutedInk)
                        .help(
                            NSLocalizedString(
                                "Includes current-user processes only; macOS restricts root/system daemon disk counters, so row totals may be lower than physical disk throughput. Click a row to inspect open writable files.",
                                comment: ""
                            )
                        )
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 27)

            HStack(spacing: 6) {
                Text("Process")
                Spacer()
                Text("Read")
                    .frame(width: 65, alignment: .trailing)
                Text("Write")
                    .frame(width: 65, alignment: .trailing)
            }
            .font(Theme.Font.micro)
            .foregroundStyle(Theme.mutedInk)
            .padding(.horizontal, 10)
            .frame(height: 17)

            Divider().overlay(Theme.divider)

            if availability == .ready, !usages.isEmpty {
                ScrollableProcessRanking(
                    rowCount: usages.count,
                    visibleRowCount: 3,
                    rowHeight: 25
                ) {
                    ForEach(usages) { usage in
                        DiskProcessActivityRow(usage: usage, action: { onSelect(usage) })
                        Divider().overlay(Theme.divider)
                    }
                }
            } else {
                Text(emptyStateText)
                    .font(Theme.Font.caption)
                    .foregroundStyle(
                        availability == .unavailable ? Theme.warning : Theme.mutedInk
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(emptyStateText)
            }
        }
        .frame(height: 119, alignment: .top)
    }

    private var emptyStateText: LocalizedStringKey {
        switch availability {
        case .collecting:
            return "Collecting process disk activity…"
        case .ready:
            return "No active process disk I/O"
        case .unavailable:
            return "Process disk activity unavailable"
        }
    }
}

private struct DiskProcessActivityRow: View {
    let usage: DiskProcessProvider.Usage
    let action: () -> Void
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                ApplicationProcessIconView(pid: usage.pid, size: 16)
                Text(usage.name)
                    .font(Theme.Font.caption.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Spacer(minLength: 3)
                Text(Formatters.rate(usage.readBytesPerSecond))
                    .foregroundStyle(Theme.diskRead)
                    .frame(width: 65, alignment: .trailing)
                Text(Formatters.rate(usage.writeBytesPerSecond))
                    .foregroundStyle(Theme.diskWrite)
                    .frame(width: 65, alignment: .trailing)
            }
            .font(Theme.Font.microMono)
            .monospacedDigit()
            .padding(.horizontal, 10)
            .frame(height: 25)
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
        .help(NSLocalizedString("Inspect open writable files for this process", comment: ""))
        .accessibilityLabel(
            String(
                format: NSLocalizedString("%@, read %@, write %@", comment: ""),
                usage.name,
                Formatters.rate(usage.readBytesPerSecond),
                Formatters.rate(usage.writeBytesPerSecond)
            )
        )
        .accessibilityHint(NSLocalizedString("Inspects open writable files", comment: ""))
    }
}

private struct PhysicalDiskActivityRow: View {
    let disk: PhysicalDiskActivity
    let isReady: Bool

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(disk.name)
                        .font(Theme.Font.caption.weight(.medium))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text(LocalizedStringKey(disk.isInternal ? "Internal" : "External"))
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                }
                Text(disk.bsdName)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
            }
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                Text(isReady ? Formatters.rate(disk.readBytesPerSecond) : "—")
                    .foregroundStyle(Theme.diskRead)
                Text(isReady ? Formatters.rate(disk.writeBytesPerSecond) : "—")
                    .foregroundStyle(Theme.diskWrite)
            }
            .font(Theme.Font.microMono)
            .monospacedDigit()
        }
    }
}
