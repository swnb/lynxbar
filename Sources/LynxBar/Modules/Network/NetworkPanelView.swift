import SwiftUI

struct NetworkPanelView: View {
    @ObservedObject var viewModel: NetworkViewModel
    var remediationContextProvider: @MainActor () -> ProcessRemediationContext = { .inspectionOnly }
    @ObservedObject private var settings = Settings.shared
    @State private var interfacesExpanded = false
    @State private var selectedProcess: NetworkProcessProvider.Usage?

    private var primary: NetworkProvider.Interface? {
        viewModel.snapshot.primaryInterface
    }

    private var activeVPNInterfaces: [NetworkProvider.Interface] {
        viewModel.snapshot.activeVPNInterfaces
    }

    /// 基于主接口真实类别生成标题（例如 `"Wi-Fi · en0"`、`"Ethernet · en5"`、`"USB · en7"`），避免硬编码 Wi-Fi。
    private var primaryInterfaceTitle: String {
        guard let primary else {
            return NSLocalizedString("No primary interface", comment: "")
        }
        let kindLabel = NSLocalizedString(primary.kind.labelKey, comment: "")
        return "\(kindLabel) · \(primary.name)"
    }

    private var advancedInterfaces: [NetworkProvider.Interface] {
        viewModel.snapshot.interfaces.filter { $0.name != primary?.name }
    }

    /// 将当前时间窗内的下行与上行峰值格式化为紧凑单行提示，无有效样本时返回 `nil`。
    private var throughputPeakSummary: String? {
        let peaks = NetworkViewModel.peakRates(
            down: viewModel.downHistoryResult,
            up: viewModel.upHistoryResult
        )
        guard peaks.download != nil || peaks.upload != nil else { return nil }
        let downText = peaks.download.map(Formatters.rate) ?? "—"
        let upText = peaks.upload.map(Formatters.rate) ?? "—"
        return String(
            format: NSLocalizedString("Peak ↓ %@ · ↑ %@", comment: ""),
            downText,
            upText
        )
    }

    /// 供进程榜展示的已排序列表；正常模式直接复用 `NetworkViewModel` 在全量活跃进程上先排后截断的结果。
    private var sortedProcessTraffic: [NetworkProcessProvider.Usage] {
#if DEBUG
        if let fixtureUsages = NetworkInsightsVisualQAFixture.networkUsages {
            return NetworkProcessProvider.sorted(fixtureUsages, by: viewModel.processSortMode)
        }
#endif
        return viewModel.processTraffic
    }

    /// 活跃 VPN 徽章的 VoiceOver 标签，列出当前在线的隧道接口名。
    private var vpnBadgeAccessibilityLabel: String {
        let names = activeVPNInterfaces.map(\.name).joined(separator: ", ")
        return String(format: NSLocalizedString("VPN active (%@)", comment: ""), names)
    }

    /// 活跃 VPN 徽章悬停提示，补充隧道流量与物理主接口口径可能不同的说明。
    private var vpnBadgeHelpText: String {
        "\(vpnBadgeAccessibilityLabel)\n\(NSLocalizedString("VPN tunnel traffic may differ from physical primary-interface totals", comment: ""))"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 4) {
                HStack {
                    Label("Network", systemImage: "network")
                        .font(Theme.Font.title2.weight(.bold))
                        .foregroundStyle(Theme.networkInput)
                    Spacer()
                    RangePicker(
                        ranges: NetworkViewModel.allowedRanges,
                        selection: viewModel.selectedRange,
                        select: viewModel.selectRange
                    )
                }
                .frame(height: 28)

                HStack(spacing: 8) {
                    V2Card {
                        RateHero(
                            label: "Download",
                            value: Formatters.rate(viewModel.snapshot.downloadBytesPerSecond),
                            systemName: "arrow.down",
                            color: Theme.networkInput
                        )
                    }
                    V2Card {
                        RateHero(
                            label: "Upload",
                            value: Formatters.rate(viewModel.snapshot.uploadBytesPerSecond),
                            systemName: "arrow.up",
                            color: Theme.networkOutput
                        )
                    }
                }

                V2Card {
                    VStack(
                        alignment: .leading,
                        spacing: V2LayoutPolicy.chartHeaderToPlot
                    ) {
                        IconSectionHeader(
                            systemName: "waveform.path.ecg",
                            title: "Throughput",
                            tint: Theme.networkInput,
                            accessibilityLabel: "Network throughput",
                            helpTopic: .networkThroughput
                        ) {
                            NetworkSeriesLegend()
                        }
                        if let peakSummary = throughputPeakSummary {
                            Text(peakSummary)
                                .font(Theme.Font.microMono)
                                .foregroundStyle(Theme.mutedInk)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        NetworkThroughputChart(
                            down: viewModel.downHistoryResult,
                            up: viewModel.upHistoryResult
                        )
                    }
                    .padding(10)
                    .frame(height: throughputPeakSummary == nil ? 145 : 156)
                }

                V2Card {
                    NetworkProcessTrafficCard(
                        usages: sortedProcessTraffic,
                        availability: displayedAttributionAvailability,
                        sortMode: viewModel.processSortMode,
                        onSelectSortMode: { viewModel.selectProcessSortMode($0) },
                        onSelectUsage: { selectedProcess = $0 }
                    )
                }

                V2Card {
                    SelectedRangeTrafficCard(
                        totals: displayedTransferTotals,
                        primarySymbolName: primary?.kind.symbolName ?? "network"
                    )
                }

                V2Card {
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Image(systemName: primary?.kind.symbolName ?? "wifi.slash")
                                .font(Theme.Font.title2.weight(.semibold))
                                .foregroundStyle(primary == nil ? Theme.warning : Theme.networkInput)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(primaryInterfaceTitle)
                                    .font(Theme.Font.callout.weight(.semibold))
                                Text(primary == nil ? "Unavailable" : "Connected")
                                    .font(Theme.Font.micro.weight(.medium))
                                    .foregroundStyle(primary == nil ? Theme.warning : Theme.health)
                            }
                            Spacer()
                            if !activeVPNInterfaces.isEmpty {
                                HStack(spacing: 4) {
                                    Label("VPN", systemImage: "lock.shield")
                                        .font(Theme.Font.micro.weight(.semibold))
                                        .foregroundStyle(Theme.networkOutput)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Theme.networkOutput.opacity(0.12))
                                        .clipShape(Capsule(style: .circular))
                                        .overlay {
                                            Capsule(style: .circular)
                                                .strokeBorder(Theme.networkOutput.opacity(0.24), lineWidth: 0.5)
                                        }
                                        .help(vpnBadgeHelpText)
                                        .accessibilityLabel(vpnBadgeAccessibilityLabel)
                                    MetricHelpBadge(topic: .networkVPN, tint: Theme.networkOutput)
                                }
                            }
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 34)

                        Divider().overlay(Theme.divider)
                        VStack(spacing: 0) {
                            HStack(spacing: 4) {
                                CopyableValueRow(
                                    label: "Public IP",
                                    value: settings.showPublicIP ? viewModel.snapshot.publicIP : nil,
                                    detail: publicIPDetail,
                                    minHeight: 27,
                                    helpTopic: .networkPublicIP
                                )
                                if settings.showPublicIP {
                                    CompactRefreshButton(
                                        isRefreshing: viewModel.isRefreshingPublicIP,
                                        hasError: false,
                                        tint: Theme.networkInput,
                                        accessibilityLabel: NSLocalizedString("Refresh public IP", comment: ""),
                                        helpText: publicIPRefreshHelp,
                                        action: { viewModel.refreshPublicIPNow() }
                                    )
                                }
                            }
                            Divider().overlay(Theme.divider)
                            CopyableValueRow(
                                label: "Private IP",
                                value: primary?.ipv4,
                                minHeight: 27,
                                helpTopic: .networkPrivateIP
                            )
                            if let ipv6 = primary?.ipv6 {
                                Divider().overlay(Theme.divider)
                                CopyableValueRow(
                                    label: "IPv6",
                                    value: ipv6,
                                    minHeight: 27,
                                    helpTopic: .networkIPv6
                                )
                            }
                            Divider().overlay(Theme.divider)
                            CopyableValueRow(
                                label: "MAC",
                                value: primary?.macAddress,
                                minHeight: 27,
                                helpTopic: .networkMAC
                            )
                        }
                        .padding(.horizontal, 11)
                    }
                }

                V2Card {
                    DisclosureRow(
                        title: "Interfaces",
                        subtitle: String(
                            format: NSLocalizedString("%lld interfaces", comment: ""),
                            viewModel.snapshot.interfaces.count
                        ),
                        systemName: "network",
                        tint: Theme.networkInput,
                        accessibilityLabel: "Advanced interfaces",
                        isExpanded: $interfacesExpanded
                    ) {
                        if advancedInterfaces.isEmpty {
                            Text("No additional interfaces")
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.mutedInk)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(advancedInterfaces, id: \.name) { interface in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(interface.name)
                                                .font(Theme.Font.subheadline.weight(.medium))
                                            Text(interface.ipv4 ?? interface.ipv6 ?? "No address")
                                                .font(Theme.Font.microMono)
                                                .foregroundStyle(Theme.mutedInk)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text(interface.isUp && interface.isRunning ? "Active" : "Inactive")
                                            .font(Theme.Font.micro)
                                            .foregroundStyle(Theme.secondaryInk)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(minHeight: 34, alignment: .top)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .sheet(item: $selectedProcess) { usage in
            let liveUsage = resolvedSheetUsage(for: usage)
            NetworkProcessDetailSheet(
                usage: liveUsage,
                sessionStartedAt: viewModel.processAttributionSessionStartedAt,
                remediationContextProvider: remediationContextProvider
            )
        }
    }

    /// 为打开中的详情弹窗解析最新会话读数：避免进程转为空闲或退出时倒退回点击瞬间的旧速率。
    private func resolvedSheetUsage(
        for selected: NetworkProcessProvider.Usage
    ) -> NetworkProcessProvider.Usage {
#if DEBUG
        if let fixtureUsages = NetworkInsightsVisualQAFixture.networkUsages,
           let matched = fixtureUsages.first(where: {
               $0.pid == selected.pid && $0.rawProcessName == selected.rawProcessName
           }) {
            return matched
        }
#endif
        if let live = viewModel.liveSessionUsage(for: selected) {
            return live
        }
        // 进程已不在本会话追踪表中（已退出或归因重置）时，将实时速率归零而非回退展示过期的瞬时速率。
        return NetworkProcessProvider.Usage(
            pid: selected.pid,
            name: selected.name,
            rawProcessName: selected.rawProcessName,
            downloadBytesPerSecond: 0,
            uploadBytesPerSecond: 0,
            sessionDownloadBytes: selected.sessionDownloadBytes,
            sessionUploadBytes: selected.sessionUploadBytes
        )
    }

    private var publicIPDetail: String? {
        if !settings.showPublicIP { return "Disabled in Settings" }
        if viewModel.snapshot.publicIPIsCached { return "Cached · refreshing" }
        return nil
    }

    /// Tooltip describing Public IP manual refresh and its configured scheduled interval.
    private var publicIPRefreshHelp: String {
        if viewModel.isRefreshingPublicIP {
            return NSLocalizedString("Refreshing public IP…", comment: "")
        }
        return String(
            format: NSLocalizedString("Refresh now · %@", comment: ""),
            NSLocalizedString(settings.publicIPRefreshInterval.scheduleLabelKey, comment: "")
        )
    }

    private var displayedAttributionAvailability: NetworkProcessAttributionAvailability {
#if DEBUG
        if let availability = NetworkInsightsVisualQAFixture.attributionAvailability {
            return availability
        }
#endif
        return viewModel.processAttributionAvailability
    }

    private var displayedTransferTotals: NetworkRangeTransferTotals {
#if DEBUG
        if let totals = NetworkInsightsVisualQAFixture.transferTotals {
            return NetworkRangeTransferTotals(
                range: viewModel.selectedRange,
                downloadBytes: totals.downloadBytes,
                uploadBytes: totals.uploadBytes,
                downloadCoveredDuration: totals.downloadCoveredDuration,
                uploadCoveredDuration: totals.uploadCoveredDuration,
                status: totals.status
            )
        }
#endif
        return viewModel.selectedTransferTotals
    }
}

private struct NetworkProcessTrafficCard: View {
    let usages: [NetworkProcessProvider.Usage]
    let availability: NetworkProcessAttributionAvailability
    let sortMode: NetworkProcessSortMode
    let onSelectSortMode: (NetworkProcessSortMode) -> Void
    let onSelectUsage: (NetworkProcessProvider.Usage) -> Void

    var body: some View {
        VStack(spacing: 0) {
            IconSectionHeader(
                systemName: "list.number",
                title: "Processes",
                tint: Theme.networkInput,
                accessibilityLabel: "Top network processes"
            ) {
                HStack(spacing: 6) {
                    RankingOverflowHint(
                        rowCount: usages.count,
                        visibleRowCount: 3
                    )
                    LynxSegmentedPill(
                        options: NetworkProcessSortMode.allCases,
                        selection: sortMode,
                        title: { $0.rawValue },
                        minItemWidth: 32,
                        itemHeight: 20,
                        onSelect: onSelectSortMode
                    )
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)

            HStack(spacing: 6) {
                Text("Process")
                HStack(spacing: 3) {
                    Label("External traffic", systemImage: "arrow.up.right")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                    MetricHelpBadge(topic: .networkExternalTraffic, tint: Theme.networkInput)
                }
                Spacer(minLength: 4)
                Text("Download")
                    .foregroundStyle(sortMode == .download ? Theme.networkInput : Theme.mutedInk)
                    .fontWeight(sortMode == .download ? .semibold : .regular)
                    .frame(width: 65, alignment: .trailing)
                Text("Upload")
                    .foregroundStyle(sortMode == .upload ? Theme.networkOutput : Theme.mutedInk)
                    .fontWeight(sortMode == .upload ? .semibold : .regular)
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
                    visibleRowCount: 3,
                    rowHeight: 25
                ) {
                    ForEach(usages) { usage in
                        NetworkProcessTrafficRow(
                            usage: usage,
                            onSelect: { onSelectUsage(usage) }
                        )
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
        .frame(height: 121, alignment: .top)
    }

    private var emptyStateText: LocalizedStringKey {
        switch availability {
        case .collecting:
            return "Collecting process traffic…"
        case .ready:
            return "No active external process traffic"
        case .unavailable:
            return "Process traffic unavailable"
        }
    }
}

private struct SelectedRangeTrafficCard: View {
    let totals: NetworkRangeTransferTotals
    let primarySymbolName: String

    var body: some View {
        V2InsetCardContent {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text(
                        String(
                            format: NSLocalizedString("Traffic in %@", comment: ""),
                            totals.range.rawValue
                        )
                    )
                    .font(Theme.Font.callout.weight(.semibold))
                    Text(coverageText)
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(coverageColor)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Label("Primary interface", systemImage: primarySymbolName)
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(Theme.mutedInk)
                        .help(
                            NSLocalizedString(
                                "Selected totals use the primary interface only",
                                comment: ""
                            )
                        )
                }
                HStack {
                    TrafficTotal(
                        label: "Downloaded",
                        value: formatted(totals.downloadBytes),
                        systemName: "arrow.down",
                        color: Theme.networkInput
                    )
                    Divider().overlay(Theme.divider)
                    TrafficTotal(
                        label: "Uploaded",
                        value: formatted(totals.uploadBytes),
                        systemName: "arrow.up",
                        color: Theme.networkOutput
                    )
                }
            }
        }
        .frame(minHeight: 67)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            String(
                format: NSLocalizedString(
                    "%@ traffic, downloaded %@, uploaded %@, %@",
                    comment: ""
                ),
                totals.range.rawValue,
                formatted(totals.downloadBytes),
                formatted(totals.uploadBytes),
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
            return NSLocalizedString("Recorded selected range", comment: "")
        case .partial:
            return String(
                format: NSLocalizedString("Recorded ↓ %@ · ↑ %@", comment: ""),
                Formatters.compactDuration(totals.downloadCoveredDuration),
                Formatters.compactDuration(totals.uploadCoveredDuration)
            )
        case .collecting:
            return NSLocalizedString("Collecting selected range…", comment: "")
        case .unavailable:
            return NSLocalizedString("Primary interface unavailable", comment: "")
        }
    }

    private var coverageColor: Color {
        switch totals.status {
        case .complete:
            return Theme.health
        case .partial, .collecting:
            return Theme.mutedInk
        case .unavailable:
            return Theme.warning
        }
    }
}

private struct NetworkProcessTrafficRow: View {
    let usage: NetworkProcessProvider.Usage
    let onSelect: () -> Void
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                ApplicationProcessIconView(pid: usage.pid, size: 16)
                Text(usage.name)
                    .font(Theme.Font.caption.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Spacer(minLength: 3)
                Text(Formatters.rate(usage.downloadBytesPerSecond))
                    .foregroundStyle(Theme.networkInput)
                    .frame(width: 65, alignment: .trailing)
                Text(Formatters.rate(usage.uploadBytesPerSecond))
                    .foregroundStyle(Theme.networkOutput)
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
        .help(NSLocalizedString("Opens process network details", comment: ""))
        .accessibilityLabel(
            String(
                format: NSLocalizedString("%@, download %@, upload %@", comment: ""),
                usage.name,
                Formatters.rate(usage.downloadBytesPerSecond),
                Formatters.rate(usage.uploadBytesPerSecond)
            )
        )
        .accessibilityHint(NSLocalizedString("Opens process network details", comment: ""))
    }
}

private struct RateHero: View {
    let label: String
    let value: String
    let systemName: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: systemName)
                    .font(Theme.Font.callout.weight(.bold))
                    .foregroundStyle(color)
                Text(LocalizedStringKey(label))
                    .font(Theme.Font.caption.weight(.medium))
                    .foregroundStyle(Theme.secondaryInk)
            }
            Text(value)
                .font(Theme.Font.statValue.weight(.bold))
                .foregroundStyle(color)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 52)
    }
}

private struct TrafficTotal: View {
    let label: String
    let value: String
    let systemName: String
    let color: Color

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: systemName)
                .font(Theme.Font.callout.weight(.bold))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 1) {
                Text(LocalizedStringKey(label))
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.secondaryInk)
                Text(value)
                    .font(Theme.Font.bodyRounded.weight(.semibold))
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
