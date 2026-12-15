import SwiftUI

private struct ProcessRemediationCoordinatorKey: EnvironmentKey {
    static let defaultValue: RemediationCoordinator? = nil
}

extension EnvironmentValues {
    /// 正式应用由长生命周期宿主注入已接入 demand bridge 的 coordinator。
    /// Preview/test 不注入时会话只使用普通状态机，不创建第二套全局采样 owner。
    var processRemediationCoordinator: RemediationCoordinator? {
        get { self[ProcessRemediationCoordinatorKey.self] }
        set { self[ProcessRemediationCoordinatorKey.self] = newValue }
    }
}

/// 环境包装层推迟创建 StateObject，直到能取得正式应用注入的 coordinator。
struct ProcessRemediationSheet: View {
    let process: DisplayProcess
    let contextProvider: @MainActor () -> ProcessRemediationContext
    var contextInspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext? = {
        ProcessExecutionContextInspector.inspect(pid: $0, expectedIdentity: $1)
    }
    @Environment(\.processRemediationCoordinator) private var coordinator

    var body: some View {
        ProcessRemediationView(
            process: process,
            contextProvider: contextProvider,
            contextInspector: contextInspector,
            coordinator: coordinator ?? RemediationCoordinator()
        )
    }
}

/// 单进程详情与控制弹窗：按需展示工作目录与启动命令参数、支持内联复制名称/PID/路径/完整命令，并对当前用户非受保护进程直接提供「退出 / 强制终止」。
private struct ProcessRemediationView: View {
    let contextInspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?
    @StateObject private var viewModel: ProcessRemediationViewModel
    @StateObject private var actionController: DirectProcessActionController
    @State private var directTarget: DirectProcessTarget?
    @State private var executionContext: ProcessExecutionContext?
    @Environment(\.dismiss) private var dismiss

    @MainActor
    init(
        process: DisplayProcess,
        contextProvider: @escaping @MainActor () -> ProcessRemediationContext,
        contextInspector: @escaping @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?,
        coordinator: RemediationCoordinator
    ) {
        self.contextInspector = contextInspector
        _viewModel = StateObject(
            wrappedValue: ProcessRemediationViewModel(
                process: process,
                initialContext: contextProvider(),
                contextProvider: contextProvider,
                coordinator: coordinator
            )
        )
        _actionController = StateObject(
            wrappedValue: DirectProcessActionController(coordinator: coordinator)
        )
    }

    private var inspectionKey: ProcessInspectionKey {
        ProcessInspectionKey(
            pid: viewModel.process.pid,
            startTime: viewModel.process.identity?.startTime
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    evidenceCard
                    SingleProcessExecutionContextCard(
                        context: executionContext,
                        appKind: directTarget?.isGUIApplication == true ? .application : .commandLine,
                        showWorkingDirectory: true,
                        showExecutablePath: false,
                        tint: Theme.cpu
                    )
                    actionCard
                }
                .padding(16)
            }
        }
        .frame(width: 480, height: 440)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .task(id: inspectionKey) {
            let resolvedTarget = DirectProcessTarget.from(viewModel.process)
            directTarget = resolvedTarget
            let pid = viewModel.process.pid
            let expectedIdentity = viewModel.process.identity ?? resolvedTarget.map {
                ProcessProvider.ProcessIdentity(
                    pid: $0.identity.pid,
                    startTime: $0.identity.startTime.seconds
                )
            }
            let inspectFn = contextInspector
            let loaded = await Task.detached {
                pid > 0 ? inspectFn(pid, expectedIdentity) : nil
            }.value
            guard !Task.isCancelled else { return }
            executionContext = loaded
        }
        .onDisappear {
            viewModel.sheetClosed()
        }
        .directProcessConfirmationDialog(controller: actionController)
    }

    /// 顶部进程图标、名称（带内联复制）、PID（带内联复制）、活动监视器快捷图标与关闭按钮。
    private var header: some View {
        HStack(spacing: 10) {
            ProcessIconView(process: viewModel.process, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(viewModel.process.name)
                        .font(Theme.Font.title3.weight(.semibold))
                        .lineLimit(1)
                    InlineCopyIconButton(
                        value: viewModel.process.name,
                        helpKey: "Copy Name",
                        accessibilityLabelKey: "Copy Name"
                    )
                }
                HStack(spacing: 4) {
                    Text("PID \(String(viewModel.process.pid))")
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.secondaryInk)
                    InlineCopyIconButton(
                        value: String(viewModel.process.pid),
                        helpKey: "Copy PID",
                        accessibilityLabelKey: "Copy PID"
                    )
                }
            }
            Spacer(minLength: 6)
            ActivityMonitorIconButton()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// CPU/内存/PID 证据卡片与内核身份摘要。
    private var evidenceCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                Text("Evidence")
                    .font(Theme.Font.subheadline.weight(.semibold))
                HStack {
                    metric("CPU", ProcessRowFormatter.cpuText(for: viewModel.process))
                    metric("Memory", Formatters.bytes(viewModel.process.memoryBytes))
                    metric("PID", String(viewModel.process.pid))
                }
                Text(evidenceExplanation)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.secondaryInk)
                HStack(spacing: 4) {
                    Text(identityExplanation)
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    if let path = directTarget?.executablePath, path.hasPrefix("/") {
                        InlineCopyIconButton(
                            value: path,
                            helpKey: "Copy path",
                            accessibilityLabelKey: "Copy path"
                        )
                        InlineRevealIconButton(path: path)
                    }
                }
                Text(
                    String(
                        format: NSLocalizedString("Memory pressure %@ · swap %@", comment: ""),
                        memoryPressureLabel,
                        Formatters.bytes(viewModel.initialContext.swapUsedBytes)
                    )
                )
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.secondaryInk)
            }
            .padding(12)
        }
    }

    /// 进程控制操作卡：直接开放「退出」与「强制终止」（系统高压时附加推荐提示，受保护/自身进程给出明确原因）。
    private var actionCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Process actions")
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    DirectProcessActionButtons(
                        target: directTarget,
                        controller: actionController
                    )
                }

                if let target = directTarget, actionController.isTerminated(target) {
                    EmptyView()
                } else if viewModel.canOfferNormalQuit {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.warning)
                            .accessibilityHidden(true)
                        Text("Repeated contribution under active system pressure · quitting is recommended.")
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.warning)
                    }
                } else if actionController.eligibility(for: directTarget).isEligible {
                    Text(
                        LocalizedStringKey(
                            directTarget?.isGUIApplication == true
                                ? "Quit asks the application to close cleanly. Force Quit terminates it immediately."
                                : "Quit sends SIGTERM to this process. Force Quit sends SIGKILL immediately."
                        )
                    )
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.secondaryInk)
                } else {
                    DirectProcessIneligibilityNote(
                        target: directTarget,
                        controller: actionController
                    )
                }

                DirectProcessStatusBanner(controller: actionController)
            }
            .padding(12)
        }
    }

    private var memoryPressureLabel: String {
        switch viewModel.initialContext.memoryPressure {
        case .unknown: return NSLocalizedString("Unknown", comment: "")
        case .normal: return NSLocalizedString("Normal", comment: "")
        case .warning: return NSLocalizedString("Warning", comment: "")
        case .critical: return NSLocalizedString("Critical", comment: "")
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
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

    private var evidenceExplanation: String {
        guard let c = viewModel.process.contribution else {
            return NSLocalizedString("Current live snapshot of this process.", comment: "")
        }
        return String(
            format: NSLocalizedString(
                "Ranking observation set: %lld process(es) · repeated CPU leader %lld · repeated memory leader %lld",
                comment: ""
            ),
            c.processCount,
            c.repeatedLeadingCPUCount,
            c.repeatedLeadingMemoryCount
        )
    }

    private var identityExplanation: String {
        if let path = directTarget?.executablePath, !path.isEmpty {
            return path
        }
        if let p = directTarget?.identity ?? viewModel.process.actionTarget?.process {
            return "PID \(p.pid) · UID \(p.ownerUID) · parent \(p.parentPID)"
        }
        return NSLocalizedString("The application identity is incomplete.", comment: "")
    }
}
