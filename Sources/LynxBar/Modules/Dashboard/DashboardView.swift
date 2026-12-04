import AppKit
import Foundation
import SwiftUI

/// Navigation destinations available in the LynxBar popover dashboard.
enum DashboardSection: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case cpu = "CPU"
    case memory = "Memory"
    case disk = "Disk"
    case network = "Network"
    case gpu = "GPU"
    case battery = "Battery"
    case aiUsage = "AI"
    case settings = "Settings"

    /// Stable `Identifiable` identifier matching `self`.
    var id: Self { self }

    /// SF Symbol icon name representing each dashboard destination.
    var systemName: String {
        switch self {
        case .overview: return "waveform.path.ecg"
        case .cpu: return "cpu"
        case .memory: return "memorychip"
        case .disk: return "externaldrive"
        case .network: return "network"
        case .gpu: return "square.stack.3d.up"
        case .battery: return "battery.75percent"
        case .aiUsage: return "sparkles"
        case .settings: return "gearshape"
        }
    }

    /// Descriptive VoiceOver label for each navigation destination.
    var accessibilityTitle: String {
        switch self {
        case .aiUsage: return "AI Quota"
        default: return rawValue
        }
    }

    /// 返回当前偏好设置下底部导航栏可见目的地有序列表，供 `DashboardView`、`AppDelegate` 快捷键与会话恢复共用。
    @MainActor
    static func visibleSections(for settings: Settings) -> [DashboardSection] {
        var sections: [DashboardSection] = [.overview]
        if settings.cpuEnabled { sections.append(.cpu) }
        if settings.memoryEnabled { sections.append(.memory) }
        if settings.diskEnabled { sections.append(.disk) }
        if settings.networkEnabled { sections.append(.network) }
        if settings.gpuEnabled { sections.append(.gpu) }
        if settings.batteryEnabled { sections.append(.battery) }
        if settings.aiUsageSectionVisible { sections.append(.aiUsage) }
        return sections
    }
}

/// V2 稳定根布局：品牌头和底部目的地固定，只有详情内容在需要时滚动。
struct DashboardView: View {
    @ObservedObject var cpu: CPUViewModel
    @ObservedObject var memory: MemoryViewModel
    @ObservedObject var disk: DiskViewModel
    @ObservedObject var network: NetworkViewModel
    @ObservedObject var gpu: GPUViewModel
    @ObservedObject var battery: BatteryViewModel
    @ObservedObject var process: ProcessViewModel
    @ObservedObject var thermal: ThermalViewModel
    @ObservedObject var accessoryPower: AccessoryPowerViewModel
    @ObservedObject var aiUsage: AIUsageViewModel
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var diagnostics = AppDiagnosticsCoordinator.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var sessionState: DashboardSessionState
    private let onContextChange: (PanelDemandContext) -> Void
    private let openDiskCleanup: (DiskCleanupMode) -> Void
    private let openAbout: () -> Void
    private let openReportIssue: () -> Void
    private let quitApp: () -> Void

    /// Creates the root `DashboardView` with module view models, session state, initial tab selection, and app action callbacks.
    init(
        cpu: CPUViewModel,
        memory: MemoryViewModel,
        disk: DiskViewModel,
        network: NetworkViewModel,
        gpu: GPUViewModel,
        battery: BatteryViewModel,
        process: ProcessViewModel,
        thermal: ThermalViewModel? = nil,
        accessoryPower: AccessoryPowerViewModel? = nil,
        aiUsage: AIUsageViewModel? = nil,
        sessionState: DashboardSessionState? = nil,
        initialSelection: DashboardSection = .overview,
        onContextChange: @escaping (PanelDemandContext) -> Void = { _ in },
        openDiskCleanup: @escaping (DiskCleanupMode) -> Void = { _ in },
        openAbout: @escaping () -> Void = {},
        openReportIssue: @escaping () -> Void = {},
        quitApp: @escaping () -> Void = {}
    ) {
        self.cpu = cpu
        self.memory = memory
        self.disk = disk
        self.network = network
        self.gpu = gpu
        self.battery = battery
        self.process = process
        self.thermal = thermal ?? ThermalViewModel(settings: .shared)
        self.accessoryPower = accessoryPower ?? AccessoryPowerViewModel(settings: .shared)
        self.aiUsage = aiUsage ?? AIUsageViewModel(settings: .shared)
        self.onContextChange = onContextChange
        self.openDiskCleanup = openDiskCleanup
        self.openAbout = openAbout
        self.openReportIssue = openReportIssue
        self.quitApp = quitApp
        _sessionState = StateObject(
            wrappedValue: sessionState ?? DashboardSessionState(initialSelection: initialSelection)
        )
    }

    private var selection: DashboardSection {
        sessionState.selectedSection
    }

    private var selectionBinding: Binding<DashboardSection> {
        Binding(
            get: { sessionState.selectedSection },
            set: { sessionState.select($0) }
        )
    }

    var body: some View {
        let currentHealth = systemHealthSummary
        VStack(spacing: 0) {
            DashboardHeader(
                healthSeverity: currentHealth.severity,
                isSettingsSelected: selection == .settings,
                hasDiagnosticNotice: diagnostics.unacknowledgedIncident != nil,
                onToggleSettings: {
                    sessionState.toggleSettings(visibleSections: visibleSections)
                },
                onOpenAbout: openAbout,
                onOpenReportIssue: openReportIssue,
                onQuit: quitApp
            )

            if Self.isSectionHiddenFromDock(selection: selection, visibleSections: visibleSections) {
                HiddenSectionReturnBar(onReturnOverview: { sessionState.select(.overview) })
            }

            Group {
                switch selection {
                case .overview:
                    OverviewView(
                        selection: selectionBinding,
                        cpu: cpu,
                        memory: memory,
                        disk: disk,
                        network: network,
                        process: process,
                        aiUsage: aiUsage,
                        thermalState: thermal.snapshot.publicState,
                        batterySnapshot: battery.snapshot,
                        hasObservedBatteryPowerState: battery.isSampling || battery.hasObservedPowerState,
                        sessionState: sessionState
                    )
                case .cpu:
                    CPUPanelView(
                        viewModel: cpu,
                        processViewModel: process,
                        remediationContextProvider: processContext,
                        thermalSnapshot: thermal.snapshot,
                        onOpenSettings: { sessionState.select(.settings) },
                        sessionState: sessionState
                    )
                case .memory:
                    MemoryPanelView(
                        viewModel: memory,
                        processViewModel: process,
                        remediationContextProvider: processContext,
                        sessionState: sessionState
                    )
                case .disk:
                    DiskPanelView(
                        viewModel: disk,
                        openCleanup: openDiskCleanup,
                        sessionState: sessionState,
                        onOpenSettings: { sessionState.select(.settings) }
                    )
                case .network:
                    NetworkPanelView(
                        viewModel: network,
                        remediationContextProvider: processContext
                    )
                case .gpu:
                    GPUPanelView(viewModel: gpu, thermalSnapshot: thermal.snapshot)
                case .battery:
                    BatteryPanelView(
                        viewModel: battery,
                        accessoryPower: accessoryPower,
                        processViewModel: process,
                        onOpenCPU: { sessionState.select(.cpu) },
                        onOpenSettings: { sessionState.select(.settings) }
                    )
                case .aiUsage:
                    AIUsagePanelView(viewModel: aiUsage, selection: selectionBinding)
                case .settings:
                    SettingsView(
                        onOpenAbout: openAbout,
                        onOpenReportIssue: openReportIssue,
                        onQuit: quitApp,
                        onHistoryCleared: handleHistoryCleared
                    )
                }
            }
            .id(selection)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .transition(.opacity)

            BottomNavigation(
                selection: selectionBinding,
                sections: visibleSections,
                isBatteryCharging: isBatteryChargingLive
            )
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selection)
        .onChange(of: sessionState.selectedSection) { _, newSection in
            onContextChange(
                PanelDemandContext(section: newSection, diskMode: sessionState.diskPanelMode)
            )
        }
        .onChange(of: sessionState.diskPanelMode) { _, newDiskMode in
            onContextChange(
                PanelDemandContext(section: sessionState.selectedSection, diskMode: newDiskMode)
            )
        }
        .frame(width: 420, height: 600)
        .background(VisualEffectBackdrop())
        .foregroundStyle(Theme.ink)
    }

    /// 只采集当前上下文，不发动作；sheet 每次准备/复测均重新读取该闭包。
    private func processContext() -> ProcessRemediationContext {
        ProcessRemediationContext.current(
            cpuHistory: cpu.recentHistory.points,
            memoryPressure: memory.pressure,
            swapUsedBytes: memory.snapshot.swapUsed
        )
    }

    /// 用户在 Settings 清空本地历史后，立即同步清空全部监控模块的曲线、Overview 60 秒趋势与归因缓存，并使清空前的在途查询失效。
    private func handleHistoryCleared() {
        cpu.clearHistoryState()
        memory.clearHistoryState()
        disk.clearHistoryState()
        network.clearHistoryState()
        gpu.clearHistoryState()
        battery.clearHistoryState()
        process.clearHistoryState()
    }

    /// 基于与 Overview、菜单栏完全同源的实时信号计算系统整体健康严重度，驱动顶部 Header 真实状态徽章。
    private var systemHealthSummary: SystemHealthSummary {
        SystemHealthEvaluator.evaluate(SystemHealthInput.live(
            cpu: cpu,
            memory: memory,
            disk: disk,
            network: network,
            thermal: thermal,
            battery: battery,
            aiUsage: aiUsage,
            settings: settings
        ))
    }

    /// 当电池采样活跃或已收到系统零轮询电源状态观测，且内置电池正在充电时返回 `true`。
    private var isBatteryChargingLive: Bool {
        (battery.isSampling || battery.hasObservedPowerState)
            && battery.snapshot.availability == .available
            && battery.snapshot.chargeState == .charging
    }

    /// 判断当前详情页是否已从底部导航栏隐藏（`Overview` 与顶部齿轮 `Settings` 除外），用于显示顶部返回 `Overview` 导航条。
    static func isSectionHiddenFromDock(
        selection: DashboardSection,
        visibleSections: [DashboardSection]
    ) -> Bool {
        selection != .overview
            && selection != .settings
            && !visibleSections.contains(selection)
    }

    /// Returns the ordered list of destinations currently enabled for the bottom navigation bar.
    private var visibleSections: [DashboardSection] {
        DashboardSection.visibleSections(for: settings)
    }
}

/// 当用户从 `Overview` 或异常横幅跳入已被底部导航隐藏的详情页时，提供一键返回 `Overview` 的紧凑面包屑条。
private struct HiddenSectionReturnBar: View {
    let onReturnOverview: () -> Void
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onReturnOverview) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(Theme.Font.micro.weight(.semibold))
                    Text("Overview")
                        .font(Theme.Font.caption.weight(.semibold))
                }
                .foregroundStyle(Theme.selection)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .v2InteractiveSurface()
                .background(isHovered ? Theme.selectionSoft : Color.clear)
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
            .accessibilityLabel(NSLocalizedString("Back to Overview", comment: ""))

            Spacer(minLength: 6)

            Text("Hidden in bottom bar")
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(Theme.surface.opacity(0.6))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.cardHairline).frame(height: 0.5)
        }
    }
}

/// 顶部品牌头状态徽章解析结果，供视图与单元测试共享同一份健康语义映射。
struct DashboardHeaderBadgePresentation: Equatable {
    let labelKey: String
    let accessibilityStatusKey: String
}

/// Fixed 42pt brand header displaying the LynxBar icon, host name, live health status badge, Settings button, and app actions menu.
struct DashboardHeader: View {
    var healthSeverity: HealthSeverity = .healthy
    var isSettingsSelected: Bool = false
    var hasDiagnosticNotice: Bool = false
    var onToggleSettings: () -> Void = {}
    var onOpenAbout: () -> Void = {}
    var onOpenReportIssue: () -> Void = {}
    var onQuit: () -> Void = {}

    @FocusState private var isSettingsFocused: Bool
    @State private var isSettingsHovered = false
    @State private var isMoreHovered = false

    /// 将 `SystemHealthEvaluator` 的真实严重度映射为顶部胶囊标签与 VoiceOver 状态键（纯函数，便于单测）。
    static func badgePresentation(for severity: HealthSeverity) -> DashboardHeaderBadgePresentation {
        switch severity {
        case .collecting:
            return DashboardHeaderBadgePresentation(labelKey: "Collecting", accessibilityStatusKey: "collecting")
        case .healthy:
            return DashboardHeaderBadgePresentation(labelKey: "Live", accessibilityStatusKey: "live")
        case .attention:
            return DashboardHeaderBadgePresentation(labelKey: "Attention", accessibilityStatusKey: "attention")
        case .critical:
            return DashboardHeaderBadgePresentation(labelKey: "Critical", accessibilityStatusKey: "critical")
        }
    }

    /// 对应当前健康严重度的语义色。
    private var badgeTint: Color {
        switch healthSeverity {
        case .collecting: return Theme.secondaryInk
        case .healthy: return Theme.health
        case .attention: return Theme.warning
        case .critical: return Theme.critical
        }
    }

    /// Localized Mac host name shown in the center of the header.
    private var deviceName: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    var body: some View {
        let badge = Self.badgePresentation(for: healthSeverity)
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(badgeTint.opacity(0.14))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(badgeTint.opacity(0.24), lineWidth: 0.5)
                    }
                headerIcon
            }
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)

            Text("LynxBar")
                .font(Theme.Font.title3.weight(.bold))

            Spacer(minLength: 6)

            Text(deviceName)
                .font(Theme.Font.caption.weight(.medium))
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(badgeTint.opacity(0.28))
                        .frame(width: 11, height: 11)
                    Circle()
                        .fill(badgeTint)
                        .frame(width: 6, height: 6)
                }
                .accessibilityHidden(true)
                Text(LocalizedStringKey(badge.labelKey))
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(badgeTint)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(badgeTint.opacity(0.11))
            .clipShape(Capsule(style: .circular))
            .overlay {
                Capsule(style: .circular)
                    .strokeBorder(badgeTint.opacity(0.22), lineWidth: 0.5)
            }

            HStack(spacing: 2) {
                settingsButton
                moreMenuButton
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.cardHairline).frame(height: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            String(
                format: NSLocalizedString("LynxBar on %@, %@", comment: ""),
                deviceName,
                NSLocalizedString(badge.accessibilityStatusKey, comment: "")
            )
        )
    }

    /// Top-right Settings toggle button preserving an 8-destination `BottomNavigation` bar.
    private var settingsButton: some View {
        Button(action: onToggleSettings) {
            Image(systemName: isSettingsSelected ? "gearshape.fill" : "gearshape")
                .font(Theme.Font.callout.weight(.semibold))
                .foregroundStyle(isSettingsSelected ? Theme.selection : Theme.secondaryInk)
                .frame(width: 28, height: 28)
                .v2InteractiveSurface()
                .background(
                    isSettingsSelected
                        ? Theme.selectionSoft
                        : (isSettingsHovered ? Theme.hoverFill : Color.clear)
                )
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay {
                    if isSettingsSelected {
                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            .strokeBorder(Theme.selection.opacity(0.28), lineWidth: 0.5)
                    }
                }
                .overlay {
                    if isSettingsFocused {
                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            .stroke(Theme.focusRingColor(isSelected: isSettingsSelected), lineWidth: 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .focused($isSettingsFocused)
        .onHover { isSettingsHovered = $0 }
        .help(NSLocalizedString("Settings", comment: ""))
        .accessibilityLabel(NSLocalizedString("Settings", comment: ""))
        .accessibilityAddTraits(isSettingsSelected ? .isSelected : [])
    }

    /// Top-right overflow menu exposing About, Report Issue (with abnormal-exit badge when present), and Quit LynxBar.
    private var moreMenuButton: some View {
        Menu {
            Button {
                onOpenAbout()
            } label: {
                Label("About LynxBar", systemImage: "info.circle")
            }

            Button {
                onOpenReportIssue()
            } label: {
                Label(
                    hasDiagnosticNotice ? "Report Issue… (Recent Crash Detected)" : "Report Issue…",
                    systemImage: hasDiagnosticNotice ? "exclamationmark.triangle" : "exclamationmark.bubble"
                )
            }

            Divider()

            Button(role: .destructive) {
                onQuit()
            } label: {
                Label("Quit LynxBar", systemImage: "power")
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "ellipsis.circle")
                    .font(Theme.Font.callout.weight(.semibold))
                    .foregroundStyle(isMoreHovered ? Theme.ink : Theme.secondaryInk)
                    .frame(width: 28, height: 28)
                    .v2InteractiveSurface()
                    .background(isMoreHovered ? Theme.hoverFill : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                if hasDiagnosticNotice {
                    Circle()
                        .fill(Theme.warning)
                        .frame(width: 6, height: 6)
                        .padding(.top, 5)
                        .padding(.trailing, 4)
                        .accessibilityHidden(true)
                }
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isMoreHovered = $0 }
        .help(NSLocalizedString("More actions", comment: ""))
        .accessibilityLabel(NSLocalizedString("More actions", comment: ""))
    }

    /// Renders the custom `MenuBarIcon` template asset when available, falling back to an SF Symbol.
    @ViewBuilder
    private var headerIcon: some View {
        if let custom = NSImage(named: NSImage.Name("MenuBarIcon")),
           !custom.representations.isEmpty {
            Image(nsImage: custom)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)
                .foregroundStyle(badgeTint)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "waveform.path.ecg")
                .font(Theme.Font.callout.weight(.bold))
                .foregroundStyle(badgeTint)
                .accessibilityHidden(true)
        }
    }
}

/// Fixed 62pt bottom navigation strip hosting up to 8 visible module destinations.
private struct BottomNavigation: View {
    @Binding var selection: DashboardSection
    let sections: [DashboardSection]
    let isBatteryCharging: Bool
    @Namespace private var tabNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(sections) { section in
                BottomDestinationButton(
                    section: section,
                    isSelected: selection == section,
                    isBatteryCharging: isBatteryCharging,
                    namespace: tabNamespace,
                    action: {
                        if reduceMotion {
                            selection = section
                        } else {
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                                selection = section
                            }
                        }
                    }
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(height: 62)
        .background(Theme.dockSurface)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.cardHairline).frame(height: 0.5)
        }
    }
}

/// Single destination tab button inside `BottomNavigation` with hover, focus, and VoiceOver states.
private struct BottomDestinationButton: View {
    let section: DashboardSection
    let isSelected: Bool
    let isBatteryCharging: Bool
    let namespace: Namespace.ID
    let action: () -> Void
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    /// Returns the active SF Symbol for this tab, switching the Battery tab to `"battery.100percent.bolt"` during live charging.
    private var iconName: String {
        if section == .battery, isBatteryCharging {
            return "battery.100percent.bolt"
        }
        return section.systemName
    }

    /// Returns the localized VoiceOver label, appending charging status for the Battery tab when live charging is active.
    private var tabAccessibilityLabel: String {
        let base = NSLocalizedString(section.accessibilityTitle, comment: "")
        if section == .battery, isBatteryCharging {
            return "\(base), \(NSLocalizedString("Charging", comment: ""))"
        }
        return base
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(Theme.Font.body.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        !isSelected && section == .battery && isBatteryCharging
                            ? Theme.health
                            : (isSelected ? Theme.selection : (isHovered ? Theme.ink : Theme.secondaryInk))
                    )
                    .frame(height: 18)
                Text(LocalizedStringKey(section.rawValue))
                    .font(Theme.Font.micro.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? Theme.selection : (isHovered ? Theme.ink : Theme.secondaryInk))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .v2InteractiveSurface()
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Theme.selectionSoft)
                        .overlay {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(Theme.selection.opacity(0.26), lineWidth: 0.5)
                        }
                        .matchedGeometryEffect(id: "bottomTabSelection", in: namespace)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Theme.hoverFill)
                }
            }
            .overlay(alignment: .top) {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(Theme.selection)
                        .frame(width: 14, height: 2)
                        .padding(.top, 2)
                        .matchedGeometryEffect(id: "bottomTabIndicator", in: namespace)
                }
            }
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Theme.focusRingColor(isSelected: isSelected), lineWidth: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .accessibilityLabel(tabAccessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
