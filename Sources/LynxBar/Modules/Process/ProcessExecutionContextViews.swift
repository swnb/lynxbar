import SwiftUI

/// 绑定 `(pid, startTime)` 的进程按需检查触发键：仅当可见进程身份集合变化时才重新读取内核执行上下文。
struct ProcessInspectionKey: Hashable, Sendable {
    let pid: Int32
    let startTime: UInt64?
}

/// 活跃子进程列表的指标强调顺序：CPU 详情优先展示 CPU 占比，内存详情优先加粗展示物理常驻内存。
enum ProcessMetricEmphasis: Sendable {
    case cpuFirst
    case memoryFirst
}

/// 共享的活跃子进程明细与执行上下文列表：按需在后台读取可见子进程的工作目录与启动参数，并提供行内复制、访达定位、参数展开及超过默认行数时的展开开关。
struct ActiveProcessExecutionListView: View {
    let processes: [DisplayProcess]
    let appKind: AppAttributionKind
    let emphasis: ProcessMetricEmphasis
    let rowTargets: [Int32: DirectProcessTarget]
    @ObservedObject var actionController: DirectProcessActionController
    var defaultVisibleLimit: Int = 8
    var inspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext? = {
        ProcessExecutionContextInspector.inspect(pid: $0, expectedIdentity: $1)
    }

    @State private var showAll = false
    @State private var contextsByPID: [Int32: ProcessExecutionContext] = [:]
    @State private var expandedArgumentPIDs: Set<Int32> = []
    @State private var isToggleHovered = false

    /// 当前应渲染的子进程切片（默认前 `defaultVisibleLimit` 项，展开后显示全部）。
    private var visibleProcesses: [DisplayProcess] {
        let clampedLimit = max(1, defaultVisibleLimit)
        return showAll ? processes : Array(processes.prefix(clampedLimit))
    }

    /// 驱动 `.task(id:)` 按需后台读取执行上下文的稳定身份键数组。
    private var visibleInspectionKeys: [ProcessInspectionKey] {
        visibleProcesses.map { ProcessInspectionKey(pid: $0.pid, startTime: $0.identity?.startTime) }
    }

    var body: some View {
        VStack(spacing: 0) {
            let visible = visibleProcesses
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, process in
                processRow(for: process)
                if index < visible.count - 1 {
                    Divider().overlay(Theme.divider)
                }
            }

            if processes.count > max(1, defaultVisibleLimit) {
                Divider().overlay(Theme.divider)
                showAllToggleButton
            }
        }
        .task(id: visibleInspectionKeys) {
            await loadVisibleExecutionContexts()
        }
    }

    /// 渲染单个活跃子进程的主指标行以及按需加载的工作目录、命令行参数辅助行。
    private func processRow(for process: DisplayProcess) -> some View {
        let context = contextsByPID[process.pid]
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(process.name)
                    .font(Theme.Font.caption.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Text("PID \(String(process.pid))")
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                Spacer(minLength: 4)
                metricColumns(for: process)
                DirectProcessRowActions(
                    pid: process.pid,
                    target: rowTargets[process.pid],
                    controller: actionController
                )
            }

            if let rawCwd = context?.rawWorkingDirectory(for: appKind),
               let displayCwd = context?.displayWorkingDirectory(for: appKind) {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(displayCwd)
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    InlineCopyIconButton(
                        value: rawCwd,
                        helpKey: "Copy path",
                        accessibilityLabelKey: "Copy path"
                    )
                    if rawCwd.hasPrefix("/") {
                        InlineRevealIconButton(path: rawCwd)
                    }
                }
                .padding(.leading, 2)
            }

            if let command = context?.command {
                commandSubRow(for: process.pid, command: command)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
    }

    /// 按 `emphasis` 顺序渲染单行的 CPU 与常驻内存数值列。
    @ViewBuilder
    private func metricColumns(for process: DisplayProcess) -> some View {
        switch emphasis {
        case .cpuFirst:
            Text(ProcessRowFormatter.cpuText(for: process))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.secondaryInk)
                .monospacedDigit()
            Text(Formatters.bytes(process.memoryBytes))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.mutedInk)
                .monospacedDigit()
                .frame(width: 58, alignment: .trailing)
        case .memoryFirst:
            Text(Formatters.bytes(process.memoryBytes))
                .font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
            Text(ProcessRowFormatter.cpuText(for: process))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.mutedInk)
                .monospacedDigit()
                .frame(width: 46, alignment: .trailing)
        }
    }

    /// 渲染单个子进程的命令行参数摘要或（命令行工具无参数时）显式 `"No arguments"` 提示，并附带一键复制完整转义命令按钮。
    @ViewBuilder
    private func commandSubRow(for pid: Int32, command: ProcessCommandArguments) -> some View {
        if let summary = command.argumentsSummary() {
            let isExpanded = expandedArgumentPIDs.contains(pid)
            let canExpand = summary.count > 88 || command.isTruncated
            HStack(alignment: .top, spacing: 4) {
                Image(systemName: "terminal")
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.mutedInk)
                    .frame(width: 12)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                Text(summary)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(isExpanded ? 12 : 2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if canExpand {
                    ArgumentExpandToggleButton(isExpanded: isExpanded) {
                        toggleExpandedArguments(for: pid)
                    }
                }
                if !command.shellEscapedCommand.isEmpty {
                    InlineCopyIconButton(
                        value: command.shellEscapedCommand,
                        helpKey: "Copy full command",
                        accessibilityLabelKey: "Copy full command"
                    )
                }
            }
            .padding(.leading, 2)
        } else if appKind == .commandLine {
            HStack(spacing: 4) {
                Image(systemName: "terminal")
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.mutedInk)
                    .frame(width: 12)
                    .accessibilityHidden(true)
                Text("No arguments")
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.mutedInk)
                Spacer(minLength: 4)
                if !command.shellEscapedCommand.isEmpty {
                    InlineCopyIconButton(
                        value: command.shellEscapedCommand,
                        helpKey: "Copy full command",
                        accessibilityLabelKey: "Copy full command"
                    )
                }
            }
            .padding(.leading, 2)
        }
    }

    /// 当应用拥有超过 `defaultVisibleLimit` 个并发子进程时，提供底部展开/收起全部子进程按钮。
    private var showAllToggleButton: some View {
        let labelText = showAll
            ? NSLocalizedString("Show fewer", comment: "")
            : String(
                format: NSLocalizedString("Show all %lld processes", comment: ""),
                Int64(processes.count)
            )
        return Button {
            showAll.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: showAll ? "chevron.up" : "chevron.down")
                    .font(Theme.Font.micro.weight(.semibold))
                    .accessibilityHidden(true)
                Text(labelText)
                    .font(Theme.Font.caption.weight(.medium))
            }
            .foregroundStyle(Theme.selection)
            .frame(maxWidth: .infinity, minHeight: 26)
            .v2InteractiveSurface()
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .fill(isToggleHovered ? Theme.hoverFill : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { isToggleHovered = $0 }
        .padding(.top, 4)
    }

    /// 切换指定 PID 的长参数展开/收起状态。
    private func toggleExpandedArguments(for pid: Int32) {
        if expandedArgumentPIDs.contains(pid) {
            expandedArgumentPIDs.remove(pid)
        } else {
            expandedArgumentPIDs.insert(pid)
        }
    }

    /// 在脱离主线程的后台任务中按需读取当前可见子进程的执行上下文，完成后统一回写至 `@MainActor` 状态。
    @MainActor
    private func loadVisibleExecutionContexts() async {
        let targets: [(pid: Int32, identity: ProcessProvider.ProcessIdentity?)] = visibleProcesses.map {
            ($0.pid, $0.identity)
        }
        let inspectFn = inspector
        let loaded = await Task.detached {
            var resolved: [Int32: ProcessExecutionContext] = [:]
            resolved.reserveCapacity(targets.count)
            for target in targets where target.pid > 0 {
                if let context = inspectFn(target.pid, target.identity) {
                    resolved[target.pid] = context
                }
            }
            return resolved
        }.value
        guard !Task.isCancelled else { return }
        contextsByPID = loaded
    }
}

/// 命令行工具在本次运行会话内的近期活跃工程目录卡片：即使短生命周期进程已退出，也能定位其曾运行过的工程路径。
struct RecentWorkingDirectoriesCard: View {
    let activities: [RecentWorkingDirectoryActivity]
    var tint: Color = Theme.cpu

    var body: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                IconSectionHeader(
                    systemName: "folder.badge.clock",
                    title: "Recent working directories",
                    tint: tint
                ) {
                    Text("Observed in this session")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                }

                VStack(spacing: 0) {
                    ForEach(Array(activities.enumerated()), id: \.element.id) { index, activity in
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.mutedInk)
                                .frame(width: 12)
                                .accessibilityHidden(true)
                            Text(activity.displayPath())
                                .font(Theme.Font.captionMono)
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            if activity.maxConcurrentProcesses > 1 {
                                Text("×\(activity.maxConcurrentProcesses)")
                                    .font(Theme.Font.microMono)
                                    .foregroundStyle(Theme.mutedInk)
                            }
                            Spacer(minLength: 4)
                            Text(Formatters.cpuTime(activity.cpuSeconds))
                                .font(Theme.Font.microMono)
                                .foregroundStyle(Theme.secondaryInk)
                                .monospacedDigit()
                            InlineCopyIconButton(
                                value: activity.path,
                                helpKey: "Copy path",
                                accessibilityLabelKey: "Copy path"
                            )
                            if activity.path.hasPrefix("/") {
                                InlineRevealIconButton(path: activity.path)
                            }
                        }
                        .padding(.vertical, 5)
                        .padding(.horizontal, 2)

                        if index < activities.count - 1 {
                            Divider().overlay(Theme.divider)
                        }
                    }
                }
            }
            .padding(12)
        }
    }
}

/// 单进程详情页共享的执行上下文卡片：按需组合展示工作目录、启动命令与参数以及可执行文件绝对路径。
struct SingleProcessExecutionContextCard: View {
    let context: ProcessExecutionContext?
    var fallbackExecutablePath: String? = nil
    var appKind: AppAttributionKind? = nil
    var showWorkingDirectory: Bool = true
    var showExecutablePath: Bool = false
    var tint: Color = Theme.cpu

    @State private var isArgumentsExpanded = false

    /// 解析当前应展示的工作目录原始路径与 `~` 折叠路径。
    private var resolvedWorkingDirectory: (raw: String, display: String)? {
        guard showWorkingDirectory,
              let raw = context?.rawWorkingDirectory(for: appKind),
              let display = context?.displayWorkingDirectory(for: appKind) else {
            return nil
        }
        return (raw, display)
    }

    /// 解析当前应展示的命令参数信息。
    private var resolvedCommand: ProcessCommandArguments? {
        context?.command
    }

    /// 解析当前应展示的可执行文件路径（优先使用已通过调用方核验的路径，回退至 `KERN_PROCARGS2` 中的 `executablePath`）。
    private var resolvedExecutablePath: String? {
        guard showExecutablePath else { return nil }
        if let fallbackExecutablePath, !fallbackExecutablePath.isEmpty {
            return fallbackExecutablePath
        }
        if let execPath = context?.command?.executablePath, !execPath.isEmpty {
            return execPath
        }
        return nil
    }

    /// 指示卡片内是否至少有一项可展示的执行上下文内容。
    private var hasVisibleContent: Bool {
        resolvedWorkingDirectory != nil || resolvedCommand != nil || resolvedExecutablePath != nil
    }

    var body: some View {
        if hasVisibleContent {
            V2Card {
                VStack(alignment: .leading, spacing: 10) {
                    if let cwd = resolvedWorkingDirectory {
                        workingDirectorySection(raw: cwd.raw, display: cwd.display)
                    }

                    if resolvedWorkingDirectory != nil
                        && (resolvedCommand != nil || resolvedExecutablePath != nil) {
                        Divider().overlay(Theme.divider)
                    }

                    if let command = resolvedCommand {
                        commandSection(command)
                    }

                    if resolvedCommand != nil && resolvedExecutablePath != nil {
                        Divider().overlay(Theme.divider)
                    }

                    if let execPath = resolvedExecutablePath {
                        executablePathSection(execPath)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        }
    }

    /// 渲染单进程工作目录区块（附复制路径与访达定位图标）。
    private func workingDirectorySection(raw: String, display: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            IconSectionHeader(
                systemName: "folder",
                title: "Working directory",
                tint: tint
            ) {
                HStack(spacing: 4) {
                    InlineCopyIconButton(
                        value: raw,
                        helpKey: "Copy path",
                        accessibilityLabelKey: "Copy path"
                    )
                    if raw.hasPrefix("/") {
                        InlineRevealIconButton(path: raw)
                    }
                }
            }
            Text(display)
                .font(Theme.Font.captionMono)
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    /// 渲染单进程启动命令与参数区块（支持展开长参数与一键复制 POSIX Shell 转义后的完整命令）。
    private func commandSection(_ command: ProcessCommandArguments) -> some View {
        let summary = command.argumentsSummary()
        let displayCommandText = summary ?? command.shellEscapedCommand
        let canExpand = displayCommandText.count > 96 || command.isTruncated

        return VStack(alignment: .leading, spacing: 4) {
            IconSectionHeader(
                systemName: "terminal",
                title: "Command & arguments",
                tint: tint
            ) {
                HStack(spacing: 4) {
                    if summary == nil {
                        Text("No arguments")
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.mutedInk)
                    }
                    if canExpand {
                        ArgumentExpandToggleButton(isExpanded: isArgumentsExpanded) {
                            isArgumentsExpanded.toggle()
                        }
                    }
                    if !command.shellEscapedCommand.isEmpty {
                        InlineCopyIconButton(
                            value: command.shellEscapedCommand,
                            helpKey: "Copy full command",
                            accessibilityLabelKey: "Copy full command"
                        )
                    }
                }
            }
            if !displayCommandText.isEmpty {
                Text(displayCommandText)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(isArgumentsExpanded ? 14 : 3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 渲染单进程可执行文件绝对路径区块（附复制路径与访达定位图标）。
    private func executablePathSection(_ path: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            IconSectionHeader(
                systemName: "shippingbox",
                title: "Executable path",
                tint: tint
            ) {
                HStack(spacing: 4) {
                    InlineCopyIconButton(
                        value: path,
                        helpKey: "Copy path",
                        accessibilityLabelKey: "Copy path"
                    )
                    if path.hasPrefix("/") {
                        InlineRevealIconButton(path: path)
                    }
                }
            }
            Text(path)
                .font(Theme.Font.microMono)
                .foregroundStyle(Theme.secondaryInk)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 紧凑的 `20×20` 命令行参数展开/收起图标按钮，具备完整点击热区、Hover 高亮与无障碍标签。
private struct ArgumentExpandToggleButton: View {
    let isExpanded: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var labelKey: String {
        isExpanded ? "Collapse arguments" : "Expand arguments"
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                .font(Theme.Font.micro.weight(.semibold))
                .foregroundStyle(isHovered ? Theme.ink : Theme.mutedInk)
                .frame(width: 20, height: 20)
                .v2InteractiveSurface()
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .fill(isHovered ? Theme.hoverFill : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(NSLocalizedString(labelKey, comment: ""))
        .accessibilityLabel(LocalizedStringKey(labelKey))
    }
}
