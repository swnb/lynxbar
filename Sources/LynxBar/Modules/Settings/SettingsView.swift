import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 复用正式 `MenuBarStatusFormatter` 生成确定性的菜单栏实时预览，不触发额外后台采样或网络请求。
enum SettingsMenuBarPreview {
    /// 按当前菜单栏显示模式、槽位顺序及 AI 隐私/口径偏好构造拟真预览呈现。
    static func presentation(
        mode: MenuBarDisplayMode,
        slots: [MenuBarStatusSlot],
        aiQuotaDisplayStyle: AIQuotaDisplayStyle,
        anyAIUsageEnabled: Bool,
        locale: Locale = .current
    ) -> MenuBarStatusPresentation {
        let anchor = Date(timeIntervalSince1970: 1_760_900_000)
        var readings: [MenuBarStatusSlot: MenuBarMetricReading] = [
            .cpu: .numeric(0.24, observedAt: anchor, staleAfter: 60),
            .memory: .numeric(0.62, observedAt: anchor, staleAfter: 60),
            .disk: .numeric(0.68, observedAt: anchor, staleAfter: 3_600),
            .network: .numeric(1_200_000, secondary: 84_000, observedAt: anchor, staleAfter: 60),
            .gpu: .numeric(0.18, observedAt: anchor, staleAfter: 60),
            .thermal: .observedState("nominal", observationActive: true),
            .internalBattery: .battery(0.84, chargeState: .discharging, observedAt: anchor, staleAfter: 60),
            .accessoryBattery: .battery(0.90, chargeState: .discharging, observedAt: anchor, staleAfter: 60),
        ]
        if anyAIUsageEnabled {
            readings[.aiUsage] = .aiQuota(
                usedRatio: 0.22,
                resetsAt: anchor.addingTimeInterval(3 * 3_600),
                displayStyle: aiQuotaDisplayStyle,
                observedAt: anchor,
                staleAfter: 900,
                providerID: .claude
            )
        } else {
            readings[.aiUsage] = .unavailable
        }

        let snapshot = MenuBarStatusSnapshot(health: .healthy, readings: readings)
        return MenuBarStatusFormatter.format(
            mode: mode,
            slots: slots,
            snapshot: snapshot,
            locale: locale,
            now: anchor,
            aiQuotaDisplayStyle: aiQuotaDisplayStyle
        )
    }
}

/// 历史导出文件名与统计文案纯格式化辅助，便于离线单测。
enum SettingsHistoryPresentation {
    /// 使用公历 + 本地时区生成稳定的日期戳默认 JSON 导出文件名（如 `lynxbar-history-20261203.json`），避免非公历系统日历年份漂移。
    static func defaultExportFilename(
        at date: Date = Date(),
        calendar: Calendar? = nil
    ) -> String {
        let resolvedCalendar: Calendar
        if let calendar {
            resolvedCalendar = calendar
        } else {
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = .current
            resolvedCalendar = gregorian
        }
        let comps = resolvedCalendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 2026
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return String(format: "lynxbar-history-%04d%02d%02d.json", year, month, day)
    }

    /// 格式化本地历史归档的磁盘体积与桶计数摘要。
    static func storageSummary(for stats: MetricHistoryStorageStats?) -> String {
        guard let stats else {
            return NSLocalizedString("Checking local history…", comment: "")
        }
        let buckets = stats.totalBucketCount
        if let fileSize = stats.fileSizeBytes {
            let bucketLabel = buckets == 1
                ? NSLocalizedString("1 bucket", comment: "")
                : String(format: NSLocalizedString("%lld buckets", comment: ""), Int64(buckets))
            return String(
                format: NSLocalizedString("history-v3.plist · %@ · %@", comment: ""),
                Formatters.bytes(fileSize),
                bucketLabel
            )
        }
        if buckets > 0 {
            let bucketLabel = buckets == 1
                ? NSLocalizedString("1 bucket", comment: "")
                : String(format: NSLocalizedString("%lld buckets", comment: ""), Int64(buckets))
            return String(
                format: NSLocalizedString("In memory · %@", comment: ""),
                bucketLabel
            )
        }
        return NSLocalizedString("No saved history yet", comment: "")
    }
}

/// Preferences panel configuring menu bar presentation, sampling intervals, visible tabs, history governance, privacy, and appearance.
struct SettingsView: View {
    @ObservedObject private var settings: Settings
    private let historyStore: MetricHistoryStore
    private let onOpenAbout: () -> Void
    private let onOpenReportIssue: () -> Void
    private let onQuit: () -> Void
    private let onHistoryCleared: () -> Void

    @State private var historyStats: MetricHistoryStorageStats?
    @State private var isExportingHistory = false
    @State private var isClearingHistory = false
    @State private var historyFeedback: (message: String, isError: Bool)?
    @State private var showClearHistoryConfirmation = false
    @State private var showResetDefaultsConfirmation = false
    @State private var resetFeedbackVisible = false
    @State private var isRevealHistoryHovered = false
    @FocusState private var isRevealHistoryFocused: Bool

    /// 构造设置视图，支持测试注入隔离的 `Settings` 与 `MetricHistoryStore`。
    init(
        settings: Settings = .shared,
        historyStore: MetricHistoryStore = .shared,
        onOpenAbout: @escaping () -> Void = {},
        onOpenReportIssue: @escaping () -> Void = {},
        onQuit: @escaping () -> Void = {},
        onHistoryCleared: @escaping () -> Void = {}
    ) {
        self.settings = settings
        self.historyStore = historyStore
        self.onOpenAbout = onOpenAbout
        self.onOpenReportIssue = onOpenReportIssue
        self.onQuit = onQuit
        self.onHistoryCleared = onHistoryCleared
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("Settings")
                    .font(Theme.Font.title2.weight(.bold))
                    .frame(minHeight: 22)

                SettingsGroup(title: "Menu bar") {
                    menuBarLivePreviewStrip

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "menubar.rectangle",
                        color: Theme.selection,
                        title: "Display mode",
                        detail: "Choose the amount of detail in the menu bar"
                    ) {
                        Picker(
                            "Menu bar display mode",
                            selection: $settings.menuBarDisplayMode
                        ) {
                            ForEach(MenuBarDisplayMode.allCases) { mode in
                                Text(LocalizedStringKey(mode.localizationKey)).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }

                    if settings.menuBarDisplayMode != .minimal {
                        Divider().overlay(Theme.divider)
                        ForEach(
                            Array(settings.menuBarSlots.prefix(
                                settings.menuBarDisplayMode.maximumSlotCount
                            )).indices,
                            id: \.self
                        ) { index in
                            SettingsValueRow(
                                systemName: "rectangle.split.3x1",
                                color: Theme.selection,
                                title: String(
                                    format: NSLocalizedString(
                                        "Metric slot %lld",
                                        comment: ""
                                    ),
                                    index + 1
                                ),
                                detail: "Choose a metric to show without opening LynxBar"
                            ) {
                                Picker(
                                    "Menu bar metric",
                                    selection: menuBarSlotBinding(index)
                                ) {
                                    ForEach(MenuBarStatusSlot.allCases) { slot in
                                        Text(LocalizedStringKey(slot.localizationKey)).tag(slot)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 116)
                            }
                            if index + 1 < min(
                                settings.menuBarSlots.count,
                                settings.menuBarDisplayMode.maximumSlotCount
                            ) {
                                Divider().overlay(Theme.divider)
                            }
                        }
                        if settings.menuBarSlots.count
                            < settings.menuBarDisplayMode.maximumSlotCount {
                            Button {
                                let choices = MenuBarStatusSlot.recommended
                                    + MenuBarStatusSlot.allCases
                                guard let slot = choices.first(where: {
                                    !settings.menuBarSlots.contains($0)
                                }) else { return }
                                settings.setMenuBarSlot(slot, at: settings.menuBarSlots.count)
                            } label: {
                                Label("Add metric slot", systemImage: "plus.circle")
                                    .font(Theme.Font.caption.weight(.medium))
                                    .foregroundStyle(Theme.selection)
                                    .padding(.vertical, 4)
                                    .v2InteractiveSurface()
                            }
                            .buttonStyle(.plain)
                        }
                        if settings.menuBarSlots
                            .prefix(settings.menuBarDisplayMode.maximumSlotCount)
                            .contains(.aiUsage),
                           !settings.anyAIUsageEnabled {
                            Text("All AI quota providers are off in Privacy. The menu bar slot displays AI — without making network requests.")
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.mutedInk)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 2)
                        }
                    }
                }

                SettingsGroup(title: "Monitoring") {
                    SettingsValueRow(
                        systemName: "clock",
                        color: Theme.selection,
                        title: "Live update interval",
                        detail: "Live modules and processes"
                    ) {
                        Picker("Live update interval", selection: $settings.updateInterval) {
                            ForEach(Settings.intervals, id: \.self) { interval in
                                Text(
                                    String(
                                        format: NSLocalizedString("%lld seconds", comment: ""),
                                        Int(interval)
                                    )
                                )
                                .tag(interval)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "clock.arrow.circlepath",
                        color: Theme.cpu,
                        title: "CPU top apps history",
                        detail: "Local aggregates while panel is closed"
                    ) {
                        Picker(
                            "CPU top apps attribution interval",
                            selection: $settings.cpuAttributionInterval
                        ) {
                            ForEach(Settings.cpuAttributionIntervals) { interval in
                                Text(LocalizedStringKey(interval.shortLabelKey))
                                    .tag(interval)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "sparkles",
                        color: Theme.aiUsage,
                        title: "AI quota refresh",
                        detail: "Background updates for enabled providers"
                    ) {
                        Picker(
                            "AI quota refresh interval",
                            selection: $settings.aiUsageRefreshInterval
                        ) {
                            ForEach(Settings.aiUsageRefreshIntervals) { interval in
                                Text(LocalizedStringKey(interval.onOpenShortLabelKey))
                                    .tag(interval)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "externaldrive",
                        color: Theme.disk,
                        title: "Disk capacity",
                        detail: "Adjustable low-frequency sampling"
                    ) {
                        Picker(
                            "Disk capacity interval",
                            selection: $settings.diskCapacityCadence
                        ) {
                            ForEach(DiskCapacityCadence.allCases) { cadence in
                                Text(LocalizedStringKey(cadence.shortLabel))
                                    .tag(cadence)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "waveform.path.ecg",
                        color: Theme.disk,
                        title: "Disk activity history",
                        detail: "Physical disk I/O totals while closed"
                    ) {
                        Picker(
                            "Disk activity history interval",
                            selection: $settings.diskActivityBackgroundInterval
                        ) {
                            ForEach(Settings.diskActivityBackgroundIntervals) { interval in
                                Text(LocalizedStringKey(interval.shortLabelKey))
                                    .tag(interval)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "network",
                        color: Theme.networkInput,
                        title: "Public IP refresh",
                        detail: settings.showPublicIP
                            ? "Slow-frequency lookup when enabled"
                            : "Enable Show public IP in Privacy"
                    ) {
                        Picker(
                            "Public IP refresh interval",
                            selection: $settings.publicIPRefreshInterval
                        ) {
                            ForEach(Settings.publicIPRefreshIntervals) { interval in
                                Text(LocalizedStringKey(interval.onOpenShortLabelKey))
                                    .tag(interval)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }
                    .disabled(!settings.showPublicIP)
                    .opacity(settings.showPublicIP ? 1 : 0.5)

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "battery.75percent",
                        color: Theme.battery,
                        title: "Battery background",
                        detail: "Low-frequency updates while panel is closed"
                    ) {
                        Picker(
                            "Battery background refresh interval",
                            selection: $settings.batteryBackgroundRefreshInterval
                        ) {
                            ForEach(Settings.hardwareBackgroundRefreshIntervals) { interval in
                                Text(LocalizedStringKey(interval.shortLabelKey))
                                    .tag(interval)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "square.stack.3d.up",
                        color: Theme.gpu,
                        title: "GPU background",
                        detail: "Low-frequency updates while panel is closed"
                    ) {
                        Picker(
                            "GPU background refresh interval",
                            selection: $settings.gpuBackgroundRefreshInterval
                        ) {
                            ForEach(Settings.hardwareBackgroundRefreshIntervals) { interval in
                                Text(LocalizedStringKey(interval.shortLabelKey))
                                    .tag(interval)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }
                }

                SettingsGroup(title: "Visible destinations") {
                    DestinationToggle(
                        title: "CPU",
                        systemName: "cpu",
                        color: Theme.cpu,
                        isOn: $settings.cpuEnabled
                    )
                    Divider().overlay(Theme.divider)
                    DestinationToggle(
                        title: "Memory",
                        systemName: "memorychip",
                        color: Theme.memory,
                        isOn: $settings.memoryEnabled
                    )
                    Divider().overlay(Theme.divider)
                    DestinationToggle(
                        title: "Disk",
                        systemName: "externaldrive",
                        color: Theme.disk,
                        isOn: $settings.diskEnabled
                    )
                    Divider().overlay(Theme.divider)
                    DestinationToggle(
                        title: "Network",
                        systemName: "network",
                        color: Theme.networkInput,
                        isOn: $settings.networkEnabled
                    )
                    Divider().overlay(Theme.divider)
                    DestinationToggle(
                        title: "GPU",
                        systemName: "square.stack.3d.up",
                        color: Theme.gpu,
                        isOn: $settings.gpuEnabled
                    )
                    Divider().overlay(Theme.divider)
                    DestinationToggle(
                        title: "Battery",
                        systemName: "battery.75percent",
                        color: Theme.battery,
                        isOn: $settings.batteryEnabled
                    )
                    Divider().overlay(Theme.divider)
                    DestinationToggle(
                        title: "AI Quota",
                        systemName: "sparkles",
                        color: Theme.aiUsage,
                        isOn: $settings.aiUsageSectionVisible
                    )
                    Text("Overview health remains available")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .padding(.top, 2)
                }

                SettingsGroup(title: "History") {
                    SettingsValueRow(
                        systemName: "calendar.badge.clock",
                        color: Theme.selection,
                        title: "History",
                        detail: "Bounded local aggregates · no cloud sync"
                    ) {
                        Text("Up to 1 week")
                            .font(Theme.Font.caption.weight(.medium))
                            .foregroundStyle(Theme.secondaryInk)
                    }

                    Divider().overlay(Theme.divider)

                    HStack(spacing: 6) {
                        Text(SettingsHistoryPresentation.storageSummary(for: historyStats))
                            .font(Theme.Font.microMono)
                            .foregroundStyle(Theme.secondaryInk)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if let fileURL = historyStats?.fileURL,
                           historyStats?.fileSizeBytes != nil {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                            } label: {
                                Image(systemName: "folder")
                                    .font(Theme.Font.micro.weight(.semibold))
                                    .foregroundStyle(isRevealHistoryHovered ? Theme.ink : Theme.secondaryInk)
                                    .frame(width: 22, height: 22)
                                    .v2InteractiveSurface()
                                    .background(
                                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                            .fill(isRevealHistoryHovered ? Theme.hoverFill : Color.clear)
                                    )
                                    .overlay {
                                        if isRevealHistoryFocused {
                                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                                .stroke(Theme.focusRingColor(isSelected: false), lineWidth: 2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .focused($isRevealHistoryFocused)
                            .onHover { isRevealHistoryHovered = $0 }
                            .help(NSLocalizedString("Reveal in Finder", comment: ""))
                            .accessibilityLabel("Reveal history archive in Finder")
                        }
                    }
                    .padding(.vertical, 2)

                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        LynxActionPillButton(
                            title: isExportingHistory ? "Exporting…" : "Export JSON…",
                            tint: Theme.selection,
                            action: exportHistoryJSON
                        )
                        .disabled(isExportingHistory || isClearingHistory)

                        LynxActionPillButton(
                            title: isClearingHistory ? "Clearing…" : "Clear History…",
                            tint: Theme.critical,
                            action: { showClearHistoryConfirmation = true }
                        )
                        .disabled(
                            isClearingHistory
                                || isExportingHistory
                                || ((historyStats?.totalBucketCount ?? 0) == 0 && historyStats?.fileSizeBytes == nil)
                        )
                    }
                    .padding(.vertical, 2)

                    if let feedback = historyFeedback {
                        HStack(spacing: 5) {
                            Image(systemName: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .font(Theme.Font.micro)
                                .foregroundStyle(feedback.isError ? Theme.warning : Theme.health)
                                .accessibilityHidden(true)
                            Text(feedback.message)
                                .font(Theme.Font.micro)
                                .foregroundStyle(feedback.isError ? Theme.warning : Theme.secondaryInk)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 2)
                    }
                }

                SettingsGroup(title: "Accessory battery") {
                    Toggle(isOn: $settings.standardBLEBatteryEnabled) {
                        SettingsLabel(
                            systemName: "antenna.radiowaves.left.and.right",
                            color: Theme.battery,
                            title: "Standard Bluetooth battery service",
                            detail: "Scan connected and nearby 180F BLE accessories"
                        )
                    }
                    .toggleStyle(SwitchToggleStyle(tint: Theme.selection))

                    Divider().overlay(Theme.divider)

                    Toggle(isOn: $settings.pairedAppleDeviceBatteryEnabled) {
                        SettingsLabel(
                            systemName: "iphone",
                            color: Theme.battery,
                            title: "iPhone & iPad battery (USB / Wi-Fi)",
                            detail: "Read trusted devices via USB or Finder Wi-Fi sync"
                        )
                    }
                    .toggleStyle(SwitchToggleStyle(tint: Theme.selection))

                    Text("Connected macOS Bluetooth headphones, AirPods, Magic peripherals, and controllers are detected automatically while battery views are active. Standard BLE scanning and trusted iPhone/iPad discovery are optional.")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }

                SettingsGroup(title: "Privacy") {
                    Toggle(isOn: $settings.showPublicIP) {
                        SettingsLabel(
                            systemName: "hand.raised",
                            color: Theme.health,
                            title: "Show public IP",
                            detail: "Off by default · HTTPS lookup on your schedule"
                        )
                    }
                    .toggleStyle(SwitchToggleStyle(tint: Theme.selection))
                    Text("No outbound network requests by default. When enabled, LynxBar queries ipify, ifconfig.me, or icanhazip over HTTPS on your chosen schedule and caches the last successful IP locally.")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider().overlay(Theme.divider)

                    Toggle(isOn: $settings.claudeUsageEnabled) {
                        SettingsLabel(
                            systemName: AIUsageProviderID.claude.symbolName,
                            color: Theme.aiProviderAccent(for: .claude),
                            title: "Claude subscription quota",
                            detail: "Off by default · read-only local OAuth"
                        )
                    }
                    .toggleStyle(SwitchToggleStyle(tint: Theme.selection))
                    Text("Reads local Claude Code OAuth credentials read-only (Keychain or ~/.claude/.credentials.json) and queries api.anthropic.com on your configured schedule while enabled. Never reads browser cookies or stores passwords.")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider().overlay(Theme.divider)

                    Toggle(isOn: $settings.codexUsageEnabled) {
                        SettingsLabel(
                            systemName: AIUsageProviderID.codex.symbolName,
                            color: Theme.aiProviderAccent(for: .codex),
                            title: "OpenAI Codex subscription quota",
                            detail: "Off by default · read-only local OAuth"
                        )
                    }
                    .toggleStyle(SwitchToggleStyle(tint: Theme.selection))
                    Text("Reads local Codex CLI OAuth credentials read-only ($CODEX_HOME/auth.json or ~/.codex/auth.json) and queries chatgpt.com on your configured schedule while enabled. Never reads browser cookies or refreshes tokens.")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider().overlay(Theme.divider)

                    Toggle(isOn: $settings.antigravityUsageEnabled) {
                        SettingsLabel(
                            systemName: AIUsageProviderID.antigravity.symbolName,
                            color: Theme.aiProviderAccent(for: .antigravity),
                            title: "Antigravity subscription quota",
                            detail: "Off by default · local app / agy CLI via CodexBarCore"
                        )
                    }
                    .toggleStyle(SwitchToggleStyle(tint: Theme.selection))
                    Text("Queries your local Antigravity app, IDE, or agy CLI session via CodexBarCore on your configured schedule while enabled. Never reads browser cookies or stores passwords.")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "percent",
                        color: Theme.aiUsage,
                        title: "Quota display",
                        detail: "Remaining or used percentage"
                    ) {
                        Picker(
                            "Quota display",
                            selection: $settings.aiQuotaDisplayStyle
                        ) {
                            ForEach(AIQuotaDisplayStyle.allCases) { style in
                                Text(LocalizedStringKey(style.localizationKey)).tag(style)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }
                }

                SettingsGroup(title: "Processes") {
                    Stepper(value: $settings.processTopN, in: 5...20, step: 5) {
                        SettingsLabel(
                            systemName: "list.number",
                            color: Theme.selection,
                            title: "Rows collected",
                            detail: String(
                                format: NSLocalizedString("%lld rows", comment: ""),
                                settings.processTopN
                            )
                        )
                    }
                }

                SettingsGroup(title: "General") {
                    SettingsValueRow(
                        systemName: "circle.lefthalf.filled",
                        color: Theme.selection,
                        title: "Appearance",
                        detail: "Match macOS or choose light or dark"
                    ) {
                        Picker(
                            "Appearance",
                            selection: $settings.appearanceMode
                        ) {
                            ForEach(AppAppearanceMode.allCases) { mode in
                                Text(LocalizedStringKey(mode.localizationKey)).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)
                    }

                    Divider().overlay(Theme.divider)

                    Toggle(
                        isOn: Binding(
                            get: { settings.launchAtLogin },
                            set: { enabled in
                                settings.launchAtLogin = enabled
                                LaunchAtLogin.set(enabled)
                            }
                        )
                    ) {
                        SettingsLabel(
                            systemName: "gearshape",
                            color: Theme.secondaryInk,
                            title: "Launch at login",
                            detail: "Start LynxBar after signing in"
                        )
                    }
                    .toggleStyle(SwitchToggleStyle(tint: Theme.selection))

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "arrow.counterclockwise",
                        color: Theme.secondaryInk,
                        title: "Preferences",
                        detail: resetFeedbackVisible
                            ? "Preferences restored to defaults"
                            : "Restore default intervals, slots, and toggles"
                    ) {
                        LynxActionPillButton(
                            title: "Reset Defaults…",
                            tint: Theme.secondaryInk,
                            action: { showResetDefaultsConfirmation = true }
                        )
                    }
                }

                SettingsGroup(title: "Application") {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(Theme.Font.callout.weight(.semibold))
                            .foregroundStyle(Theme.secondaryInk)
                            .frame(width: 19)
                            .accessibilityHidden(true)
                        Text(AppInfo.versionString)
                            .font(Theme.Font.caption.weight(.medium))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        LynxActionPillButton(
                            title: "About LynxBar",
                            tint: Theme.selection,
                            action: onOpenAbout
                        )
                        LynxActionPillButton(
                            title: "Quit LynxBar",
                            tint: Theme.critical,
                            action: onQuit
                        )
                    }
                    .frame(minHeight: 30)

                    Divider().overlay(Theme.divider)

                    SettingsValueRow(
                        systemName: "exclamationmark.bubble",
                        color: Theme.selection,
                        title: "Feedback",
                        detail: "Report a bug or request a feature on GitHub"
                    ) {
                        LynxActionPillButton(
                            title: "Report Issue…",
                            tint: Theme.selection,
                            action: onOpenReportIssue
                        )
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .task {
            while !Task.isCancelled {
                await reloadHistoryStats()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .alert(
            "Clear local history?",
            isPresented: $showClearHistoryConfirmation
        ) {
            Button("Clear History", role: .destructive) {
                clearLocalHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes up to 1 week of saved trend and CPU app history from this Mac. Your preferences will not be changed.")
        }
        .alert(
            "Reset preferences to defaults?",
            isPresented: $showResetDefaultsConfirmation
        ) {
            Button("Reset Defaults", role: .destructive) {
                settings.resetToDefaults()
                resetFeedbackVisible = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Restores menu bar slots, sampling intervals, privacy switches, and appearance to defaults. Saved local history is kept.")
        }
    }

    /// 模拟 macOS 菜单栏外观的实时预览条，直接复用 `MenuBarStatusFormatter` 展示当前模式与槽位效果。
    private var menuBarLivePreviewStrip: some View {
        let preview = SettingsMenuBarPreview.presentation(
            mode: settings.menuBarDisplayMode,
            slots: settings.menuBarSlots,
            aiQuotaDisplayStyle: settings.aiQuotaDisplayStyle,
            anyAIUsageEnabled: settings.anyAIUsageEnabled
        )
        return HStack(spacing: 8) {
            Text("Preview")
                .font(Theme.Font.micro.weight(.semibold))
                .foregroundStyle(Theme.mutedInk)
            Spacer(minLength: 4)
            Text(preview.title)
                .font(Theme.Font.microMono.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Theme.dockSurface)
                .clipShape(Capsule(style: .circular))
                .overlay {
                    Capsule(style: .circular)
                        .strokeBorder(Theme.cardHairline, lineWidth: 0.5)
                }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(NSLocalizedString("Menu bar preview", comment: ""))
        .accessibilityValue(preview.accessibilityLabel)
    }

    /// 异步读取本地历史存储的磁盘大小与桶计数。
    private func reloadHistoryStats() async {
        historyStats = await historyStore.storageStats()
    }

    /// 清空全部内存与磁盘历史归档，并通知宿主刷新各监控页曲线状态。
    private func clearLocalHistory() {
        guard !isClearingHistory else { return }
        isClearingHistory = true
        historyFeedback = nil
        Task { @MainActor in
            do {
                try await historyStore.clearAll()
                onHistoryCleared()
                await reloadHistoryStats()
                historyFeedback = (NSLocalizedString("Local history cleared", comment: ""), false)
            } catch {
                historyFeedback = (error.localizedDescription, true)
            }
            isClearingHistory = false
        }
    }

    /// 导出纯净 JSON 历史快照：先以非阻塞方式弹出高于状态栏层级的原生 `NSSavePanel`，用户确认目标路径后再序列化并原子写盘。
    private func exportHistoryJSON() {
        guard !isExportingHistory else { return }
        isExportingHistory = true
        historyFeedback = nil
        Task { @MainActor in
            defer { isExportingHistory = false }
            do {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.canCreateDirectories = true
                panel.nameFieldStringValue = SettingsHistoryPresentation.defaultExportFilename()
                panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
                NSApp.activate(ignoringOtherApps: true)
                let response = await panel.begin()
                guard response == .OK, let destinationURL = panel.url else {
                    return
                }
                let data = try await historyStore.exportJSONData()
                try await Task.detached(priority: .userInitiated) {
                    try data.write(to: destinationURL, options: .atomic)
                }.value
                historyFeedback = (
                    String(
                        format: NSLocalizedString("Exported %@", comment: ""),
                        destinationURL.lastPathComponent
                    ),
                    false
                )
            } catch {
                historyFeedback = (error.localizedDescription, true)
            }
        }
    }

    /// Returns a `Binding` for the menu bar slot picker at `index`, defaulting safely to `.cpu`.
    private func menuBarSlotBinding(_ index: Int) -> Binding<MenuBarStatusSlot> {
        Binding(
            get: {
                settings.menuBarSlots.indices.contains(index)
                    ? settings.menuBarSlots[index]
                    : .cpu
            },
            set: { settings.setMenuBarSlot($0, at: index) }
        )
    }
}

private extension MenuBarDisplayMode {
    /// Maps each display mode to its localization key in `Localizable.strings`.
    var localizationKey: String {
        switch self {
        case .minimal: return "Minimal"
        case .focus: return "Focus"
        case .compact: return "Compact"
        }
    }
}

private extension AppAppearanceMode {
    /// Maps each appearance mode case to its localization key in `Localizable.strings`.
    var localizationKey: String {
        switch self {
        case .system: return "System"
        case .dark: return "Dark"
        case .light: return "Light"
        }
    }
}

private extension MenuBarStatusSlot {
    /// Maps each menu bar metric slot to its localization key in `Localizable.strings`.
    var localizationKey: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "Memory"
        case .disk: return "Disk usage"
        case .network: return "Network ↓/↑"
        case .gpu: return "GPU"
        case .thermal: return "System thermal state"
        case .internalBattery: return "Internal battery"
        case .accessoryBattery: return "Accessory battery"
        case .aiUsage: return "AI Quota"
        }
    }
}

private extension AIQuotaDisplayStyle {
    /// Maps each quota display style to distinct localization keys avoiding Battery/Disk collisions.
    var localizationKey: String {
        switch self {
        case .remaining: return "Remaining quota"
        case .used: return "Used quota"
        }
    }
}

/// Titled card container grouping related settings rows.
private struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(title))
                .font(Theme.Font.micro.weight(.semibold))
                .foregroundStyle(Theme.mutedInk)
                .padding(.leading, 3)
            V2Card {
                VStack(alignment: .leading, spacing: 2) {
                    content()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .controlSize(.small)
            }
        }
    }
}

/// Settings row pairing an icon, title, and subtitle with a trailing control.
private struct SettingsValueRow<Trailing: View>: View {
    let systemName: String
    let color: Color
    let title: String
    let detail: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 9) {
            SettingsLabel(
                systemName: systemName,
                color: color,
                title: title,
                detail: detail
            )
            Spacer()
            trailing()
        }
        .frame(minHeight: 28)
    }
}

/// Reusable icon, title, and single-line subtitle block used inside settings rows and toggles.
private struct SettingsLabel: View {
    let systemName: String
    let color: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: systemName)
                .font(Theme.Font.callout.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 19)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(LocalizedStringKey(title))
                    .font(Theme.Font.caption.weight(.medium))
                Text(LocalizedStringKey(detail))
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Toggle row controlling whether a dashboard section appears in the bottom navigation bar.
private struct DestinationToggle: View {
    let title: String
    let systemName: String
    let color: Color
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 9) {
                Image(systemName: systemName)
                    .font(Theme.Font.callout.weight(.semibold))
                    .foregroundStyle(color)
                    .frame(width: 19)
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(title))
                    .font(Theme.Font.caption.weight(.medium))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(SwitchToggleStyle(tint: Theme.selection))
        .controlSize(.small)
        .frame(minHeight: 24)
    }
}
