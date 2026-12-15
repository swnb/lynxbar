import AppKit
import SwiftUI

/// 应用级归因图标视图：优先使用 `.app` 路径缓存图标，其次使用活跃进程身份图标，最后按类别回退 SF Symbol。
struct AppAttributionIconView: View {
    let kind: AppAttributionKind
    let bundlePath: String?
    let sampleProcess: DisplayProcess?
    var size: CGFloat = 20

    var body: some View {
        Group {
            if let icon = resolvedIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
            } else {
                Image(systemName: fallbackSymbolName)
                    .resizable()
                    .scaledToFit()
                    .padding(3)
                    .foregroundStyle(Theme.secondaryInk)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// 按路径缓存 -> 活跃进程身份 -> 系统符号的顺序解析应用图标。
    private var resolvedIcon: NSImage? {
        if let bundlePath, let icon = ProcessIconCache.shared.icon(forBundlePath: bundlePath) {
            return icon
        }
        if let sampleProcess {
            if let identity = sampleProcess.identity {
                return ProcessIconCache.shared.icon(for: identity)
            }
            return ProcessIconCache.shared.icon(forPID: sampleProcess.pid)
        }
        return nil
    }

    /// 无法找到应用图标时按实体类别返回语义清晰的 SF Symbol。
    private var fallbackSymbolName: String {
        switch kind {
        case .application: return "app.fill"
        case .commandLine: return "terminal"
        case .systemDaemon: return "gearshape.2"
        }
    }
}

/// 近期大头应用详情弹窗：展示窗口累计 CPU 消耗、占比、观测覆盖说明、在线子进程工作目录与启动参数及会话内近期工程目录，
/// 并支持内联复制及就地应用级/子进程级「退出 / 强制终止」。
struct CPUAppAttributionSheet: View {
    let entry: RecentAppCPUEntry
    let range: HistoryRange
    let observedDuration: TimeInterval
    let remediationContextProvider: @MainActor () -> ProcessRemediationContext
    var resolveActionProcess: @MainActor ([DisplayProcess]) -> DisplayProcess? = { $0.first }
    var processContextInspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext? = {
        ProcessExecutionContextInspector.inspect(pid: $0, expectedIdentity: $1)
    }

    @Environment(\.processRemediationCoordinator) private var coordinator

    var body: some View {
        CPUAppAttributionContentView(
            entry: entry,
            range: range,
            observedDuration: observedDuration,
            resolveActionProcess: resolveActionProcess,
            processContextInspector: processContextInspector,
            coordinator: coordinator ?? RemediationCoordinator()
        )
    }
}

/// CPU 应用归因详情内部内容视图，持有与宿主共享 `RemediationCoordinator` 的就地进程控制状态机。
private struct CPUAppAttributionContentView: View {
    let entry: RecentAppCPUEntry
    let range: HistoryRange
    let observedDuration: TimeInterval
    let resolveActionProcess: @MainActor ([DisplayProcess]) -> DisplayProcess?
    let processContextInspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var actionController: DirectProcessActionController
    @State private var primaryTarget: DirectProcessTarget?
    @State private var rowTargets: [Int32: DirectProcessTarget] = [:]

    @MainActor
    init(
        entry: RecentAppCPUEntry,
        range: HistoryRange,
        observedDuration: TimeInterval,
        resolveActionProcess: @escaping @MainActor ([DisplayProcess]) -> DisplayProcess?,
        processContextInspector: @escaping @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?,
        coordinator: RemediationCoordinator
    ) {
        self.entry = entry
        self.range = range
        self.observedDuration = observedDuration
        self.resolveActionProcess = resolveActionProcess
        self.processContextInspector = processContextInspector
        _actionController = StateObject(
            wrappedValue: DirectProcessActionController(coordinator: coordinator)
        )
    }

    private var processResolutionKey: [Int32] {
        entry.activeProcesses.prefix(32).map(\.pid)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    summaryCard
                    activeProcessesCard
                    if !entry.recentWorkingDirectories.isEmpty {
                        RecentWorkingDirectoriesCard(
                            activities: entry.recentWorkingDirectories,
                            tint: Theme.cpu
                        )
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 480, height: 480)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .task(id: processResolutionKey) {
            resolveTargets()
        }
        .directProcessConfirmationDialog(controller: actionController)
    }

    /// 顶部应用名称（带内联复制）、分类与运行状态摘要栏。
    private var header: some View {
        HStack(spacing: 10) {
            AppAttributionIconView(
                kind: entry.key.kind,
                bundlePath: entry.bundlePath,
                sampleProcess: entry.primaryActionProcess ?? entry.activeProcesses.first,
                size: 28
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(entry.displayName)
                        .font(Theme.Font.title3.weight(.semibold))
                        .lineLimit(1)
                    InlineCopyIconButton(
                        value: entry.displayName,
                        helpKey: "Copy Name",
                        accessibilityLabelKey: "Copy Name"
                    )
                }
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(kindLabelKey))
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Text("·")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                    Text(LocalizedStringKey(entry.isRunningNow ? "Running" : "Exited"))
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(entry.isRunningNow ? Theme.health : Theme.mutedInk)
                }
            }
            Spacer(minLength: 6)
            ActivityMonitorIconButton()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// 窗口累计 CPU 时间、平均整机占比、总消耗占比、峰值及带内联复制/定位的身份路径卡片。
    private var summaryCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 10) {
                Text(
                    String(
                        format: NSLocalizedString("CPU consumption (%@)", comment: ""),
                        range.rawValue
                    )
                )
                .font(Theme.Font.subheadline.weight(.semibold))

                HStack(spacing: 8) {
                    metricColumn("Window avg", Formatters.percent(entry.windowAverageRatio))
                    metricColumn("CPU time", Formatters.cpuTime(entry.cpuSeconds))
                    metricColumn("CPU share", Formatters.percent(entry.shareOfTotalCPU))
                    metricColumn("Peak", Formatters.percent(entry.peakRatio))
                }

                Text(
                    String(
                        format: NSLocalizedString(
                            "Observed %@ of %@ window · up to %lld process(es)",
                            comment: ""
                        ),
                        Formatters.compactDuration(observedDuration),
                        range.rawValue,
                        Int64(entry.maxProcessCount)
                    )
                )
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.secondaryInk)

                HStack(spacing: 4) {
                    Text(identityDisplayText)
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    InlineCopyIconButton(
                        value: identityDisplayText,
                        helpKey: "Copy Identifier",
                        accessibilityLabelKey: "Copy Identifier"
                    )
                    if identityDisplayText.hasPrefix("/") {
                        InlineRevealIconButton(path: identityDisplayText)
                    }
                }
            }
            .padding(12)
        }
    }

    /// 在线活跃进程明细与就地「退出 / 强制终止」操作，或已退出应用的只读说明。
    private var activeProcessesCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                if entry.isRunningNow {
                    HStack(spacing: 8) {
                        Text(
                            String(
                                format: NSLocalizedString("Active processes (%lld)", comment: ""),
                                Int64(entry.activeProcesses.count)
                            )
                        )
                        .font(Theme.Font.subheadline.weight(.semibold))
                        Spacer(minLength: 4)
                        DirectProcessActionButtons(
                            target: primaryTarget,
                            controller: actionController
                        )
                    }

                    DirectProcessIneligibilityNote(
                        target: primaryTarget,
                        controller: actionController
                    )

                    DirectProcessStatusBanner(controller: actionController)

                    ActiveProcessExecutionListView(
                        processes: entry.activeProcesses,
                        appKind: entry.key.kind,
                        emphasis: .cpuFirst,
                        rowTargets: rowTargets,
                        actionController: actionController,
                        inspector: processContextInspector
                    )
                } else {
                    Text("Application has exited")
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Text("This application is no longer running. Figures above reflect its recorded CPU consumption during the selected observation window.")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.secondaryInk)
                }
            }
            .padding(12)
        }
    }

    /// 一次性按需解析主应用与前 32 个活跃子进程的精确 `DirectProcessTarget`。
    private func resolveTargets() {
        guard entry.isRunningNow else {
            primaryTarget = nil
            rowTargets = [:]
            return
        }
        var resolved: [Int32: DirectProcessTarget] = [:]
        for process in entry.activeProcesses.prefix(32) {
            if let target = DirectProcessTarget.from(process) {
                resolved[process.pid] = target
            }
        }
        rowTargets = resolved

        let preferred = resolveActionProcess(entry.activeProcesses)
            ?? entry.primaryActionProcess
            ?? entry.activeProcesses.first
        if let preferred {
            primaryTarget = resolved[preferred.pid] ?? DirectProcessTarget.from(preferred)
        } else {
            primaryTarget = nil
        }
    }

    /// 渲染单个统计指标列（标签 + 圆体等宽读数）。
    private func metricColumn(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(title))
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
            Text(value)
                .font(Theme.Font.subheadlineRounded.weight(.semibold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 返回实体类别对应的本地化文案键。
    private var kindLabelKey: String {
        switch entry.key.kind {
        case .application: return "Application"
        case .commandLine: return "Command-line tool"
        case .systemDaemon: return "System process"
        }
    }

    /// 展示并供复制与访达定位的 `.app` 包路径、命令行真实可执行路径或稳定归因标识。
    private var identityDisplayText: String {
        entry.key.displayIdentifier(bundlePath: entry.bundlePath)
    }
}

/// CPU「实时 -> 按应用」聚合条目详情弹窗：展示当前应用总 CPU/内存占用与全部并发子进程的工作目录、启动参数及就地终止操作。
struct LiveAppCPUDetailSheet: View {
    let entry: LiveAppCPUEntry
    let remediationContextProvider: @MainActor () -> ProcessRemediationContext
    var resolveActionProcess: @MainActor ([DisplayProcess]) -> DisplayProcess? = { $0.first }
    var processContextInspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext? = {
        ProcessExecutionContextInspector.inspect(pid: $0, expectedIdentity: $1)
    }

    @Environment(\.processRemediationCoordinator) private var coordinator

    var body: some View {
        LiveAppCPUDetailContentView(
            entry: entry,
            resolveActionProcess: resolveActionProcess,
            processContextInspector: processContextInspector,
            coordinator: coordinator ?? RemediationCoordinator()
        )
    }
}

/// 实时 CPU 应用聚合详情内部内容视图，持有与宿主共享 `RemediationCoordinator` 的就地进程控制状态机。
private struct LiveAppCPUDetailContentView: View {
    let entry: LiveAppCPUEntry
    let resolveActionProcess: @MainActor ([DisplayProcess]) -> DisplayProcess?
    let processContextInspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var actionController: DirectProcessActionController
    @State private var primaryTarget: DirectProcessTarget?
    @State private var rowTargets: [Int32: DirectProcessTarget] = [:]

    @MainActor
    init(
        entry: LiveAppCPUEntry,
        resolveActionProcess: @escaping @MainActor ([DisplayProcess]) -> DisplayProcess?,
        processContextInspector: @escaping @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?,
        coordinator: RemediationCoordinator
    ) {
        self.entry = entry
        self.resolveActionProcess = resolveActionProcess
        self.processContextInspector = processContextInspector
        _actionController = StateObject(
            wrappedValue: DirectProcessActionController(coordinator: coordinator)
        )
    }

    private var processResolutionKey: [Int32] {
        entry.processes.prefix(32).map(\.pid)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    summaryCard
                    activeProcessesCard
                }
                .padding(16)
            }
        }
        .frame(width: 480, height: 470)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .task(id: processResolutionKey) {
            resolveTargets()
        }
        .directProcessConfirmationDialog(controller: actionController)
    }

    /// 顶部应用图标、名称（带内联复制）、分类与「实时」状态摘要栏。
    private var header: some View {
        HStack(spacing: 10) {
            AppAttributionIconView(
                kind: entry.key.kind,
                bundlePath: entry.bundlePath,
                sampleProcess: entry.primaryActionProcess ?? entry.processes.first,
                size: 28
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(entry.displayName)
                        .font(Theme.Font.title3.weight(.semibold))
                        .lineLimit(1)
                    InlineCopyIconButton(
                        value: entry.displayName,
                        helpKey: "Copy Name",
                        accessibilityLabelKey: "Copy Name"
                    )
                }
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(kindLabelKey))
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Text("·")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                    Text("Live now")
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(Theme.health)
                }
            }
            Spacer(minLength: 6)
            ActivityMonitorIconButton()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// 应用级瞬时总 CPU 占比、常驻总内存、活跃并发子进程数与带复制/访达定位的路径标识卡。
    private var summaryCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 10) {
                Text("Live CPU footprint")
                    .font(Theme.Font.subheadline.weight(.semibold))

                HStack(spacing: 8) {
                    metricColumn(
                        "CPU",
                        entry.cpuUsage.map(Formatters.percent) ?? NSLocalizedString("—", comment: "")
                    )
                    metricColumn("Resident", Formatters.bytes(entry.memoryBytes))
                    metricColumn("Processes", "\(entry.processCount)")
                }

                if let cpu = entry.cpuUsage {
                    LynxProgressBar(value: cpu, tint: Theme.cpu, height: 4)
                }

                HStack(spacing: 4) {
                    Text(identityDisplayText)
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    InlineCopyIconButton(
                        value: identityDisplayText,
                        helpKey: "Copy Identifier",
                        accessibilityLabelKey: "Copy Identifier"
                    )
                    if identityDisplayText.hasPrefix("/") {
                        InlineRevealIconButton(path: identityDisplayText)
                    }
                }
            }
            .padding(12)
        }
    }

    /// 活跃并发子进程列表卡：展示各子进程工作目录、启动参数及应用级/子进程级「退出 / 强制终止」操作。
    private var activeProcessesCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(
                        String(
                            format: NSLocalizedString("Active processes (%lld)", comment: ""),
                            Int64(entry.processes.count)
                        )
                    )
                    .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    DirectProcessActionButtons(
                        target: primaryTarget,
                        controller: actionController
                    )
                }

                DirectProcessIneligibilityNote(
                    target: primaryTarget,
                    controller: actionController
                )

                DirectProcessStatusBanner(controller: actionController)

                ActiveProcessExecutionListView(
                    processes: entry.processes,
                    appKind: entry.key.kind,
                    emphasis: .cpuFirst,
                    rowTargets: rowTargets,
                    actionController: actionController,
                    inspector: processContextInspector
                )
            }
            .padding(12)
        }
    }

    /// 一次性按需解析主应用与前 32 个活跃子进程的精确 `DirectProcessTarget`。
    private func resolveTargets() {
        var resolved: [Int32: DirectProcessTarget] = [:]
        for process in entry.processes.prefix(32) {
            if let target = DirectProcessTarget.from(process) {
                resolved[process.pid] = target
            }
        }
        rowTargets = resolved

        let preferred = resolveActionProcess(entry.processes)
            ?? entry.primaryActionProcess
            ?? entry.processes.first
        if let preferred {
            primaryTarget = resolved[preferred.pid] ?? DirectProcessTarget.from(preferred)
        } else {
            primaryTarget = nil
        }
    }

    /// 渲染单个统计指标列（标签 + 圆体等宽读数）。
    private func metricColumn(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(title))
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
            Text(value)
                .font(Theme.Font.subheadlineRounded.weight(.semibold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 返回实体类别对应的本地化文案键。
    private var kindLabelKey: String {
        switch entry.key.kind {
        case .application: return "Application"
        case .commandLine: return "Command-line tool"
        case .systemDaemon: return "System process"
        }
    }

    /// 展示并供复制与访达定位的 `.app` 包路径、命令行真实可执行路径或稳定归因标识。
    private var identityDisplayText: String {
        entry.key.displayIdentifier(bundlePath: entry.bundlePath)
    }
}
