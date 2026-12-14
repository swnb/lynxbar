import SwiftUI

/// 磁盘面板双子视角：将低频空间管理（`Storage`）与按需实时读写排查（`Activity`）清晰分流，避免单屏卡片与双时间轴互相干扰。
enum DiskPanelMode: String, CaseIterable, Hashable, Sendable {
    case storage = "Storage"
    case activity = "Activity"
}

/// 磁盘面板纯展示判定与格式化辅助，便于脱离 AppKit/SwiftUI 单元测试。
enum DiskPanelPresentation {
    /// 忽略小于 1 MiB 的微小文件系统抖动，避免容量净变化标签在正常静息状态下频繁闪烁。
    static let minimumSignificantDeltaBytes: Int64 = 1_048_576

    /// 返回除主卷之外的其余可浏览卷；主卷已由顶部 `primaryCapacityCard` 展示，底部卷列表不再重复渲染主卷。
    static func secondaryVolumes(
        from visibleVolumes: [DiskVolume],
        primary: DiskVolume?
    ) -> [DiskVolume] {
        guard let primary else { return visibleVolumes }
        return visibleVolumes.filter { $0.id != primary.id }
    }

    /// 仅当存在主卷之外的其他挂载卷（或唯一卷本身与主卷不同/可弹出）时，才展示底部「已挂载卷」卡片。
    static func shouldShowMountedVolumesCard(
        visibleVolumes: [DiskVolume],
        primary: DiskVolume?
    ) -> Bool {
        if !secondaryVolumes(from: visibleVolumes, primary: primary).isEmpty {
            return true
        }
        return visibleVolumes.count == 1 && visibleVolumes[0].isEjectable
    }

    /// 将选定容量趋势窗口内已用空间的净变化格式化为带符号紧凑字节文案（`+2.4 GB` / `−1.8 GB` / `0 B`）。
    static func formattedCapacityDelta(_ deltaBytes: Int64?) -> String? {
        guard let deltaBytes else { return nil }
        let magnitude = deltaBytes.magnitude
        if magnitude < UInt64(minimumSignificantDeltaBytes) {
            return "0 B"
        }
        let formatted = Formatters.bytes(magnitude)
        return deltaBytes > 0 ? "+\(formatted)" : "−\(formatted)"
    }

    /// 当用户手动关闭后台磁盘读写历史且正在查看非 1 分钟长窗口、覆盖度尚未完整时，返回 `true` 以展示设置提示。
    static func shouldShowBackgroundActivityHint(
        backgroundInterval: ScheduledRefreshInterval,
        selectedRange: HistoryRange,
        totalsStatus: NetworkTransferCoverageStatus
    ) -> Bool {
        !backgroundInterval.isEnabled
            && selectedRange != .minute
            && totalsStatus != .complete
    }

    /// 可展开 SMART 硬件详情行数据项。
    struct SMARTDetailItem: Equatable, Sendable {
        let label: String
        let value: String
    }

    /// 返回 SMART 健康级别对应的本地化状态词。
    static func smartHealthWord(for status: DiskSMARTHealthStatus) -> String {
        switch status {
        case .healthy:
            return NSLocalizedString("Healthy", comment: "")
        case .warning:
            return NSLocalizedString("Attention", comment: "")
        case .critical:
            return NSLocalizedString("Critical", comment: "")
        }
    }

    /// 格式化物理磁盘估算剩余寿命主读数（如 `92%`、`0%`）；无百分比的 ATA 盘回退为健康状态词。
    static func smartRemainingLifeText(for disk: PhysicalDiskSMART) -> String {
        if let remaining = disk.remainingLifePercent {
            return "\(remaining)%"
        }
        return smartHealthWord(for: disk.status)
    }

    /// 格式化剩余寿命副文案（如 `8% used · Healthy`、`108% used · Attention`）；无百分比时展示协议来源。
    static func smartWearDetailText(for disk: PhysicalDiskSMART) -> String {
        if let used = disk.percentageUsed {
            return String(
                format: NSLocalizedString("%lld%% used · %@", comment: ""),
                Int64(used),
                smartHealthWord(for: disk.status)
            )
        }
        return disk.protocolKind == .nvme ? "NVMe SMART" : "ATA SMART"
    }

    /// 格式化累计主机写入量（十进制 SI TBW，如 `204.4 TB`）。
    static func smartTBWValueText(for disk: PhysicalDiskSMART) -> String {
        disk.totalBytesWritten.map(Formatters.decimalBytes)
            ?? NSLocalizedString("Unavailable", comment: "")
    }

    /// 格式化累计写入列副文案（优先展示累计通电小时数，缺失时回退通电循环次数）。
    static func smartPowerOnDetailText(for disk: PhysicalDiskSMART) -> String? {
        if let hours = disk.powerOnHours {
            return String(
                format: NSLocalizedString("%lldh power-on", comment: ""),
                Int64(hours)
            )
        }
        if let cycles = disk.powerCycles {
            return String(
                format: NSLocalizedString("%lld power cycles", comment: ""),
                Int64(cycles)
            )
        }
        return nil
    }

    /// 按可用 SMART 硬件字段动态构造折叠详情行，避免为不支持的属性渲染伪造占位值。
    static func smartDetailItems(for disk: PhysicalDiskSMART) -> [SMARTDetailItem] {
        let modelValue = disk.firmwareRevision.map { "\(disk.modelName) (\($0))" } ?? disk.modelName
        let baseStatus = smartHealthWord(for: disk.status)
        let statusValue = disk.criticalWarningMask != 0
            ? String(format: "%@ (0x%02X)", baseStatus, disk.criticalWarningMask)
            : baseStatus

        var rows: [SMARTDetailItem] = [
            SMARTDetailItem(label: "Model", value: modelValue),
            SMARTDetailItem(label: "SMART status", value: statusValue),
        ]

        if let used = disk.percentageUsed, let remaining = disk.remainingLifePercent {
            rows.append(SMARTDetailItem(
                label: "Estimated life",
                value: String(
                    format: NSLocalizedString("%lld%% remaining (%lld%% used)", comment: ""),
                    Int64(remaining),
                    Int64(used)
                )
            ))
        }
        if let spare = disk.availableSparePercent {
            let spareText: String
            if let threshold = disk.availableSpareThresholdPercent, threshold > 0 {
                spareText = String(
                    format: NSLocalizedString("%lld%% (threshold %lld%%)", comment: ""),
                    Int64(spare),
                    Int64(threshold)
                )
            } else {
                spareText = "\(spare)%"
            }
            rows.append(SMARTDetailItem(label: "Available spare", value: spareText))
        }
        if let written = disk.totalBytesWritten {
            rows.append(SMARTDetailItem(
                label: "Data written (TBW)",
                value: Formatters.decimalBytes(written)
            ))
        }
        if let read = disk.totalBytesRead {
            rows.append(SMARTDetailItem(
                label: "Data read",
                value: Formatters.decimalBytes(read)
            ))
        }
        if let hours = disk.powerOnHours {
            rows.append(SMARTDetailItem(
                label: "Power-on hours",
                value: String(
                    format: NSLocalizedString("%lld hours", comment: ""),
                    Int64(hours)
                )
            ))
        }
        if let cycles = disk.powerCycles {
            rows.append(SMARTDetailItem(label: "Power cycles", value: "\(cycles)"))
        }
        if let unsafe = disk.unsafeShutdowns {
            rows.append(SMARTDetailItem(label: "Unsafe shutdowns", value: "\(unsafe)"))
        }
        if let errors = disk.mediaErrors {
            rows.append(SMARTDetailItem(label: "Media errors", value: "\(errors)"))
        }
        if let temp = disk.temperatureCelsius {
            rows.append(SMARTDetailItem(label: "Temperature", value: String(format: "%.1f °C", temp)))
        }
        return rows
    }
}

/// 磁盘详情页：支持 `Storage`（主卷容量、APFS 可清除空间说明、清理与废纸篓、容量趋势与净变化、多卷 Finder/安全弹出）与 `Activity`（实时读写、趋势峰值与总量、全量 `All/Read/Write` 进程榜与物理盘）双视角切换。
struct DiskPanelView: View {
    @ObservedObject var viewModel: DiskViewModel
    @ObservedObject private var settings = Settings.shared
    @StateObject private var sessionState: DashboardSessionState
    @State private var selectedProcess: DiskProcessProvider.Usage?
    @State private var ejectingMountPoint: String?
    @State private var volumeActionError: String?
    @State private var smartDetailsExpanded = false
    @State private var selectedSMARTBSDName: String?
    private let openCleanup: (DiskCleanupMode) -> Void
    private let onOpenSettings: (() -> Void)?

    /// 构造磁盘面板，默认展示 `Storage` 空间管理视角，支持注入 `DashboardSessionState` 与设置直达回调。
    init(
        viewModel: DiskViewModel,
        openCleanup: @escaping (DiskCleanupMode) -> Void = { _ in },
        initialMode: DiskPanelMode = .storage,
        sessionState: DashboardSessionState? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.openCleanup = openCleanup
        self.onOpenSettings = onOpenSettings
        _sessionState = StateObject(
            wrappedValue: sessionState ?? DashboardSessionState(diskPanelMode: initialMode)
        )
    }

    private var panelMode: DiskPanelMode {
        sessionState.diskPanelMode
    }

    private var primary: DiskVolume? { viewModel.snapshot.primaryVolume }
    private var visibleVolumes: [DiskVolume] {
        let browsable = viewModel.snapshot.volumes.filter(\.isBrowsable)
        return browsable.isEmpty ? viewModel.snapshot.volumes : browsable
    }
    private var secondaryVolumes: [DiskVolume] {
        let others = DiskPanelPresentation.secondaryVolumes(
            from: visibleVolumes,
            primary: primary
        )
        if !others.isEmpty {
            return others
        }
        return visibleVolumes.count == 1 && visibleVolumes[0].isEjectable ? visibleVolumes : []
    }
    private var showsMountedVolumesCard: Bool {
        DiskPanelPresentation.shouldShowMountedVolumesCard(
            visibleVolumes: visibleVolumes,
            primary: primary
        )
    }
    private var physicalDisks: [PhysicalDiskActivity] {
        viewModel.activitySnapshot.disks
    }
    private var smartDisks: [PhysicalDiskSMART] {
        viewModel.snapshot.smartDisks
    }
    private var activeSMARTDisk: PhysicalDiskSMART? {
        if let selected = selectedSMARTBSDName,
           let matched = smartDisks.first(where: { $0.bsdName == selected }) {
            return matched
        }
        return viewModel.snapshot.primarySMARTDisk
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                headerRow
                if panelMode == .storage {
                    storageContent
                } else {
                    activityContent
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .sheet(item: $selectedProcess) { process in
            DiskProcessWriteTargetsSheet(
                process: resolvedSheetUsage(for: process),
                sessionStartedAt: viewModel.processAttributionSessionStartedAt
            )
            .id(process.identity)
        }
    }

    /// 空间与卷子视角内容：主卷容量（单卷时内嵌访达入口）、安全清理与废纸篓、容量趋势（含区间净变化）、物理盘 SMART 寿命与健康卡，以及多卷/外接卷时的「已挂载卷」卡片。
    @ViewBuilder
    private var storageContent: some View {
        primaryCapacityCard
        safeCleanupCard
        capacityTrendCard
        if let disk = activeSMARTDisk {
            diskHealthCard(for: disk)
        }
        if showsMountedVolumesCard {
            mountedVolumesCard
        }
    }

    /// 实时读写活动子视角内容：读写双 Hero、趋势峰值与累计总量、`All/Read/Write` 进程榜、物理磁盘明细。
    @ViewBuilder
    private var activityContent: some View {
        activityHeroRow
        activityTrendCard
        processActivityCard
        physicalDisksCard
    }

    /// 为已打开的写入目标 Sheet 解析实时进程速率与单调会话累计字节；进程已退出或重启时将瞬时速率归零，不回退到旧快照速率。
    private func resolvedSheetUsage(
        for process: DiskProcessProvider.Usage
    ) -> DiskProcessProvider.Usage {
        if let live = viewModel.liveSessionUsage(for: process) {
            return live
        }
        return DiskProcessProvider.Usage(
            identity: process.identity,
            name: process.name,
            readBytesPerSecond: 0,
            writeBytesPerSecond: 0,
            sessionReadBytes: process.sessionReadBytes,
            sessionWriteBytes: process.sessionWriteBytes
        )
    }

    // MARK: - 顶部标题与子视角切换栏

    private var headerRow: some View {
        HStack(spacing: 8) {
            Label("Disk", systemImage: "externaldrive")
                .font(Theme.Font.title2.weight(.bold))
                .foregroundStyle(Theme.disk)
            Spacer(minLength: 4)
            LynxSegmentedPill(
                options: DiskPanelMode.allCases,
                selection: panelMode,
                title: \.rawValue,
                minItemWidth: 56,
                itemHeight: 21,
                onSelect: { sessionState.diskPanelMode = $0 }
            )
            .accessibilityLabel("Disk view mode")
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
                            HStack(spacing: 4) {
                                Text(primary.name)
                                    .font(Theme.Font.body.weight(.semibold))
                                    .lineLimit(1)
                                PrimaryVolumeRevealButton(volumeName: primary.name) {
                                    DiskVolumeActions.revealInFinder(mountPoint: primary.mountPoint)
                                }
                            }
                            HStack(spacing: 5) {
                                Circle().fill(storageColor).frame(width: 6, height: 6)
                                Text(LocalizedStringKey(storageState))
                                    .font(Theme.Font.caption.weight(.medium))
                                    .foregroundStyle(storageColor)
                                MetricHelpBadge(
                                    topic: .diskStorageThresholds,
                                    tint: storageColor
                                )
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

                    if let purgeable = primary.purgeableHintBytes,
                       let importantAvailable = primary.importantUsageAvailableBytes {
                        HStack(alignment: .center, spacing: 4) {
                            MetricHelpBadge(topic: .diskPurgeable)
                            Text(
                                String(
                                    format: NSLocalizedString(
                                        "Finder may show %@ available (incl. %@ purgeable)",
                                        comment: ""
                                    ),
                                    Formatters.bytes(importantAvailable),
                                    Formatters.bytes(purgeable)
                                )
                            )
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.mutedInk)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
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

    // MARK: - 安全释放空间与废纸篓卡片

    private var safeCleanupCard: some View {
        V2Card(accentTint: isStorageConstrained ? storageColor : nil) {
            VStack(alignment: .leading, spacing: 8) {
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
                    Spacer(minLength: 0)
                }

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    LynxActionPillButton(
                        title: "Open Trash",
                        tint: Theme.secondaryInk,
                        action: { DiskVolumeActions.openTrash() }
                    )
                    LynxActionPillButton(
                        title: "Analyze",
                        tint: Theme.secondaryInk,
                        action: { openCleanup(.analyze) }
                    )
                    LynxActionPillButton(
                        title: "Clean Space…",
                        tint: isStorageConstrained ? storageColor : Theme.disk,
                        isProminent: true,
                        action: { openCleanup(.clean) }
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
        }
    }

    // MARK: - 磁盘容量趋势卡（低频）

    private var capacityTrendCard: some View {
        let deltaLabel = DiskPanelPresentation.formattedCapacityDelta(viewModel.capacityDeltaBytes)
        return V2Card {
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
                        if let deltaLabel {
                            Text(deltaLabel)
                                .font(Theme.Font.microMono.weight(.semibold))
                                .foregroundStyle(capacityDeltaColor)
                                .monospacedDigit()
                                .lineLimit(1)
                                .help(
                                    String(
                                        format: NSLocalizedString("Net used-space change over %@", comment: ""),
                                        viewModel.selectedRange.rawValue
                                    )
                                )
                                .accessibilityLabel(
                                    String(
                                        format: NSLocalizedString("Capacity change in %@: %@", comment: ""),
                                        viewModel.selectedRange.rawValue,
                                        deltaLabel
                                    )
                                )
                        }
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
                        MetricHelpBadge(topic: .diskCapacityVsIO)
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
            .frame(height: 156)
        }
    }

    // MARK: - 物理磁盘 SMART 寿命与健康度卡片

    /// 展示物理 SSD 估算剩余寿命、累计写入（TBW）及可折叠完整 SMART 硬件详情；多块 SMART 盘时支持在卡片头部切换。
    private func diskHealthCard(for disk: PhysicalDiskSMART) -> some View {
        let tint = smartTint(for: disk.status)
        let rows = DiskPanelPresentation.smartDetailItems(for: disk)
        return V2Card(accentTint: disk.status == .healthy ? nil : tint) {
            VStack(spacing: 0) {
                IconSectionHeader(
                    systemName: "heart.text.square",
                    title: "Disk health",
                    tint: tint,
                    accessibilityLabel: "Disk health and lifespan",
                    helpTopic: .diskSMARTLifespan
                ) {
                    if smartDisks.count > 1 {
                        LynxSegmentedPill(
                            options: smartDisks.map(\.bsdName),
                            selection: disk.bsdName,
                            title: { $0 },
                            minItemWidth: 38,
                            itemHeight: 19,
                            onSelect: { selectedSMARTBSDName = $0 }
                        )
                        .accessibilityLabel("Select SMART physical disk")
                    } else {
                        Text(disk.modelName)
                            .font(Theme.Font.microMono)
                            .foregroundStyle(Theme.mutedInk)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)

                HStack {
                    ContextColumn(
                        systemName: smartIcon(for: disk.status),
                        label: "Lifespan remaining",
                        value: DiskPanelPresentation.smartRemainingLifeText(for: disk),
                        detail: DiskPanelPresentation.smartWearDetailText(for: disk),
                        color: tint
                    )
                    Divider().overlay(Theme.divider)
                    ContextColumn(
                        systemName: "internaldrive",
                        label: "Total written (TBW)",
                        value: DiskPanelPresentation.smartTBWValueText(for: disk),
                        detail: DiskPanelPresentation.smartPowerOnDetailText(for: disk),
                        color: Theme.disk
                    )
                }
                .padding(.horizontal, 10)
                .frame(height: 68)

                Divider().overlay(Theme.divider)

                DisclosureRow(
                    title: "SMART details",
                    subtitle: "",
                    systemName: "info.circle",
                    tint: Theme.secondaryInk,
                    accessibilityLabel: "Disk SMART details",
                    isExpanded: $smartDetailsExpanded
                ) {
                    VStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                            if index > 0 {
                                Divider().overlay(Theme.divider)
                            }
                            DiskSMARTDetailRow(label: row.label, value: row.value)
                        }
                    }
                }
            }
        }
    }

    /// 返回 SMART 健康级别对应的语义色。
    private func smartTint(for status: DiskSMARTHealthStatus) -> Color {
        switch status {
        case .healthy: return Theme.health
        case .warning: return Theme.warning
        case .critical: return Theme.critical
        }
    }

    /// 返回 SMART 健康级别对应的 SF Symbol 图标名。
    private func smartIcon(for status: DiskSMARTHealthStatus) -> String {
        switch status {
        case .healthy: return "checkmark.circle"
        case .warning: return "exclamationmark.triangle"
        case .critical: return "exclamationmark.octagon"
        }
    }

    // MARK: - 已挂载卷列表（自动隐藏内核 `MNT_DONTBROWSE` 系统分区，支持 Finder 显示与外接卷安全弹出）

    private var mountedVolumesCard: some View {
        let volumes = secondaryVolumes
        return V2Card {
            VStack(alignment: .leading, spacing: 0) {
                IconSectionHeader(
                    systemName: "externaldrive.connected.to.line.below",
                    title: "Mounted volumes",
                    tint: Theme.disk,
                    accessibilityLabel: "Mounted volumes"
                ) {
                    Text(volumeCountLabel(volumes.count))
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)

                if let volumeActionError {
                    Divider().overlay(Theme.divider)
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.warning)
                            .accessibilityHidden(true)
                        Text(volumeActionError)
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.warning)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button {
                            self.volumeActionError = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(Theme.Font.micro.weight(.semibold))
                                .foregroundStyle(Theme.mutedInk)
                                .frame(width: 20, height: 20)
                                .v2InteractiveSurface()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss error")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }

                Divider().overlay(Theme.divider)

                if volumes.isEmpty {
                    Text("No mounted volumes detected")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.mutedInk)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(volumes.enumerated()), id: \.element.id) { index, volume in
                            if index > 0 {
                                Divider().overlay(Theme.divider)
                            }
                            DiskVolumeRow(
                                volume: volume,
                                isEjecting: ejectingMountPoint == volume.mountPoint,
                                anyEjectInFlight: ejectingMountPoint != nil,
                                onReveal: {
                                    DiskVolumeActions.revealInFinder(mountPoint: volume.mountPoint)
                                },
                                onEject: { ejectVolume(volume) }
                            )
                        }
                    }
                }
            }
        }
    }

    /// 异步执行外接可弹出卷的安全弹出，并更新内联状态反馈与容量列表。
    private func ejectVolume(_ volume: DiskVolume) {
        guard ejectingMountPoint == nil,
              DiskVolumeActions.canEject(
                mountPoint: volume.mountPoint,
                isEjectable: volume.isEjectable
              ) else {
            return
        }
        ejectingMountPoint = volume.mountPoint
        volumeActionError = nil
        let mountPoint = volume.mountPoint
        let isEjectable = volume.isEjectable

        Task { @MainActor in
            let result = await DiskVolumeActions.eject(
                mountPoint: mountPoint,
                isEjectable: isEjectable
            )
            ejectingMountPoint = nil
            switch result {
            case .success:
                volumeActionError = nil
                viewModel.requestRefreshAfterVolumeChange()
            case .failure(.notEjectable):
                volumeActionError = NSLocalizedString("This volume cannot be ejected.", comment: "")
            case let .failure(.ejectFailed(message)):
                volumeActionError = message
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
                    color: Theme.diskRead,
                    iopsHelpTopic: .diskIOPS
                )
            }
            V2Card {
                DiskRateHero(
                    label: "Write",
                    rateText: formattedActivityRate(viewModel.activitySnapshot.writeBytesPerSecond),
                    iopsText: formattedActivityIOPS(viewModel.activitySnapshot.writeOpsPerSecond),
                    systemName: "arrow.up.circle",
                    color: Theme.diskWrite,
                    iopsHelpTopic: .diskIOPS
                )
            }
        }
    }

    // MARK: - 读写活动趋势卡（含单行峰值与区间累计读写摘要）

    private var activityTrendCard: some View {
        let peaks = DiskViewModel.peakActivityRates(
            read: viewModel.readHistoryResult,
            write: viewModel.writeHistoryResult
        )
        return V2Card {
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

                    if peaks.read != nil || peaks.write != nil {
                        HStack(spacing: 6) {
                            Spacer(minLength: 0)
                            Text(
                                String(
                                    format: NSLocalizedString("Peak R %@ · W %@", comment: ""),
                                    peaks.read.map(Formatters.rate) ?? "—",
                                    peaks.write.map(Formatters.rate) ?? "—"
                                )
                            )
                            .font(Theme.Font.microMono)
                            .foregroundStyle(Theme.mutedInk)
                            .monospacedDigit()
                            .lineLimit(1)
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
                .frame(height: peaks.read != nil || peaks.write != nil ? 148 : 136)

                Divider().overlay(Theme.divider)

                DiskActivityRangeTotalsStrip(totals: viewModel.selectedActivityTotals)

                if DiskPanelPresentation.shouldShowBackgroundActivityHint(
                    backgroundInterval: settings.diskActivityBackgroundInterval,
                    selectedRange: viewModel.selectedActivityRange,
                    totalsStatus: viewModel.selectedActivityTotals.status
                ) {
                    Divider().overlay(Theme.divider)
                    DiskActivityBackgroundOffHintRow(onOpenSettings: onOpenSettings)
                }
            }
        }
    }

    // MARK: - 读写进程排行卡（全量 All / Read / Write 排序，点击查看写入目标与会话累计）

    private var processActivityCard: some View {
        V2Card {
            DiskProcessActivityCard(
                usages: viewModel.processActivity,
                availability: viewModel.processAttributionAvailability,
                sortMode: viewModel.processSortMode,
                onSelectSort: viewModel.selectProcessSortMode,
                onSelect: { selectedProcess = $0 }
            )
        }
    }

    // MARK: - 物理磁盘实时吞吐卡

    private var physicalDisksCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 0) {
                IconSectionHeader(
                    systemName: "internaldrive",
                    title: "Physical disks",
                    tint: Theme.disk,
                    accessibilityLabel: "Physical disks",
                    helpTopic: .diskPhysicalDisks
                ) {
                    Text(physicalDiskCountLabel(physicalDisks.count))
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)

                Divider().overlay(Theme.divider)

                if physicalDisks.isEmpty {
                    Text(
                        viewModel.activitySnapshot.availability == .unavailable
                            ? "Physical disk telemetry unavailable"
                            : "Collecting physical disk activity…"
                    )
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.mutedInk)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 10)
                } else {
                    VStack(spacing: 7) {
                        ForEach(physicalDisks) { disk in
                            PhysicalDiskActivityRow(
                                disk: disk,
                                isReady: viewModel.activitySnapshot.availability == .ready
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    // MARK: - 展示辅助属性

    /// 返回区分单复数的挂载卷数量文案（英文 `1 volume` / `N volumes`）。
    private func volumeCountLabel(_ count: Int) -> String {
        if count == 1 {
            return NSLocalizedString("1 volume", comment: "")
        }
        return String(format: NSLocalizedString("%lld volumes", comment: ""), Int64(count))
    }

    /// 返回区分单复数的物理磁盘数量文案（英文 `1 disk` / `N disks`）。
    private func physicalDiskCountLabel(_ count: Int) -> String {
        if count == 1 {
            return NSLocalizedString("1 disk", comment: "")
        }
        return String(format: NSLocalizedString("%lld disks", comment: ""), Int64(count))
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

    /// 根据容量净变化方向与当前主卷余量选择语义色：释放空间呈绿色，增长视余量呈琥珀/次要色，零变化呈中性色。
    private var capacityDeltaColor: Color {
        guard let delta = viewModel.capacityDeltaBytes else { return Theme.mutedInk }
        if delta.magnitude < UInt64(DiskPanelPresentation.minimumSignificantDeltaBytes) {
            return Theme.mutedInk
        }
        if delta < 0 {
            return Theme.health
        }
        return isStorageConstrained ? Theme.warning : Theme.secondaryInk
    }

    private var storageTint: Color {
        switch storageState {
        case "Storage critical": return Theme.critical
        case "Storage needs attention": return Theme.warning
        default: return Theme.disk
        }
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

// MARK: - 主卷卡内嵌访达定位按钮与已挂载卷单行

/// 单卷隐藏底部「已挂载卷」卡片时，内嵌于主卷容量卡标题行的紧凑访达定位按钮，保持与 `DiskVolumeRow` 一致的交互与无障碍规范。
private struct PrimaryVolumeRevealButton: View {
    let volumeName: String
    let action: () -> Void

    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "folder")
                .font(Theme.Font.micro.weight(.semibold))
                .foregroundStyle(isHovered ? Theme.ink : Theme.secondaryInk)
                .frame(width: 20, height: 20)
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
        .help(NSLocalizedString("Reveal in Finder", comment: ""))
        .accessibilityLabel(
            String(
                format: NSLocalizedString("Reveal %@ in Finder", comment: ""),
                volumeName
            )
        )
    }
}

/// 当用户将后台磁盘读写历史设为 `Off` 且在长窗口覆盖未满时显示的紧凑设置直达提示行。
private struct DiskActivityBackgroundOffHintRow: View {
    let onOpenSettings: (() -> Void)?

    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock")
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
                .accessibilityHidden(true)
            Text("Background disk history is off")
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let onOpenSettings {
                Button(action: onOpenSettings) {
                    Text("Open Settings")
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(Theme.selection)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .v2InteractiveSurface()
                        .background(isHovered ? Theme.selectionSoft : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay {
                            if isFocused {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .stroke(Theme.selection, lineWidth: 2)
                            }
                        }
                }
                .buttonStyle(.plain)
                .focused($isFocused)
                .onHover { isHovered = $0 }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
    }
}

private struct DiskVolumeRow: View {
    let volume: DiskVolume
    let isEjecting: Bool
    let anyEjectInFlight: Bool
    let onReveal: () -> Void
    let onEject: () -> Void

    @FocusState private var isRevealFocused: Bool
    @FocusState private var isEjectFocused: Bool
    @State private var isRevealHovered = false
    @State private var isEjectHovered = false

    private var canEject: Bool {
        DiskVolumeActions.canEject(
            mountPoint: volume.mountPoint,
            isEjectable: volume.isEjectable
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(volume.name)
                            .font(Theme.Font.caption.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        if let isInternal = volume.isInternal {
                            Text(LocalizedStringKey(isInternal ? "Internal" : "External"))
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.mutedInk)
                        }
                    }
                    Text("\(volume.fileSystem) · \(volume.mountPoint)")
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Text(Formatters.percent(volume.usage))
                    .font(Theme.Font.captionMono.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .monospacedDigit()

                Button(action: onReveal) {
                    Image(systemName: "folder")
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(isRevealHovered ? Theme.ink : Theme.secondaryInk)
                        .frame(width: 22, height: 22)
                        .v2InteractiveSurface()
                        .background(isRevealHovered ? Theme.hoverFill : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                        .overlay {
                            if isRevealFocused {
                                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                    .stroke(Theme.selection, lineWidth: 2)
                            }
                        }
                }
                .buttonStyle(.plain)
                .focused($isRevealFocused)
                .onHover { isRevealHovered = $0 }
                .help(NSLocalizedString("Reveal in Finder", comment: ""))
                .accessibilityLabel(
                    String(
                        format: NSLocalizedString("Reveal %@ in Finder", comment: ""),
                        volume.name
                    )
                )

                if canEject {
                    Button(action: onEject) {
                        Image(systemName: isEjecting ? "hourglass" : "eject")
                            .font(Theme.Font.micro.weight(.semibold))
                            .foregroundStyle(isEjectHovered ? Theme.disk : Theme.secondaryInk)
                            .frame(width: 22, height: 22)
                            .v2InteractiveSurface()
                            .background(isEjectHovered ? Theme.hoverFill : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                            .overlay {
                                if isEjectFocused {
                                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                        .stroke(Theme.selection, lineWidth: 2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(anyEjectInFlight)
                    .focused($isEjectFocused)
                    .onHover { isEjectHovered = $0 }
                    .help(NSLocalizedString("Eject volume", comment: ""))
                    .accessibilityLabel(
                        String(
                            format: NSLocalizedString("Eject %@", comment: ""),
                            volume.name
                        )
                    )
                }
            }

            LynxProgressBar(value: volume.usage, tint: Theme.disk, height: 4)

            HStack {
                Text(
                    String(
                        format: NSLocalizedString("%@ of %@", comment: ""),
                        Formatters.bytes(volume.usedBytes),
                        Formatters.bytes(volume.totalBytes)
                    )
                )
                Spacer()
                Text(
                    String(
                        format: NSLocalizedString("%@ free", comment: ""),
                        Formatters.bytes(volume.freeBytes)
                    )
                )
            }
            .font(Theme.Font.microMono)
            .foregroundStyle(Theme.mutedInk)
            .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

// MARK: - 磁盘活动子组件

/// 磁盘实时读写速率与 IOPS 摘要卡，支持在 IOPS 读数旁附加 `?` 悬停解释。
private struct DiskRateHero: View {
    let label: String
    let rateText: String
    let iopsText: String
    let systemName: String
    let color: Color
    var iopsHelpTopic: MetricHelpTopic? = nil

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
                HStack(spacing: 3) {
                    Text(iopsText)
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                        .monospacedDigit()
                        .lineLimit(1)
                    if let iopsHelpTopic {
                        MetricHelpBadge(topic: iopsHelpTopic, tint: color)
                    }
                }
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
        .accessibilityElement(children: iopsHelpTopic == nil ? .combine : .contain)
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
    let sortMode: DiskProcessSortMode
    let onSelectSort: (DiskProcessSortMode) -> Void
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
                        visibleRowCount: 4
                    )
                    LynxSegmentedPill(
                        options: DiskProcessSortMode.allCases,
                        selection: sortMode,
                        title: \.rawValue,
                        minItemWidth: 34,
                        itemHeight: 19,
                        onSelect: onSelectSort
                    )
                    .accessibilityLabel("Sort disk processes")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)

            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text("Process")
                    Label("Current user", systemImage: "person")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .help(
                            NSLocalizedString(
                                "Includes current-user processes only; macOS restricts root/system daemon disk counters, so row totals may be lower than physical disk throughput. Click a row to inspect open writable files.",
                                comment: ""
                            )
                        )
                }
                Spacer()
                Text("Read")
                    .foregroundStyle(sortMode == .read ? Theme.diskRead : Theme.mutedInk)
                    .fontWeight(sortMode == .read ? .semibold : .regular)
                    .frame(width: 65, alignment: .trailing)
                Text("Write")
                    .foregroundStyle(sortMode == .write ? Theme.diskWrite : Theme.mutedInk)
                    .fontWeight(sortMode == .write ? .semibold : .regular)
                    .frame(width: 65, alignment: .trailing)
            }
            .font(Theme.Font.micro)
            .foregroundStyle(Theme.mutedInk)
            .padding(.horizontal, 10)
            .frame(height: 18)

            Divider().overlay(Theme.divider)

            if availability == .ready, !usages.isEmpty {
                ScrollableProcessRanking(
                    rowCount: usages.count,
                    visibleRowCount: 4,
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
        .frame(height: 148, alignment: .top)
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

/// 磁盘 SMART 折叠详情中的单项键值行，保持与 `BatteryDetailRow` 一致的等宽数字与无障碍语义。
private struct DiskSMARTDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 8) {
            Text(LocalizedStringKey(label))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(value)
                .font(Theme.Font.captionMono)
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .accessibilityElement(children: .combine)
    }
}
