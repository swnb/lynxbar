import SwiftUI

/// 统一的就地进程控制状态机，供内存、CPU、网络、磁盘与单进程 5 个详情弹窗共享。
///
/// 所有退出与强制终止操作均经过二次确认框、`RemediationCoordinator` 许可、内核 `(pid, startTime, uid)` 复验
/// 以及退出后真实性轮询，确保易用性与防误杀安全边界同时成立。
@MainActor
final class DirectProcessActionController: ObservableObject {
    struct PendingRequest: Equatable {
        let target: DirectProcessTarget
        let kind: ProcessActionKind
    }

    struct StatusMessage: Equatable {
        let text: String
        let isWarning: Bool
        let escalationTarget: DirectProcessTarget?
    }

    @Published private(set) var pendingRequest: PendingRequest?
    @Published private(set) var executingTargetID: String?
    @Published private(set) var terminatedTargetIDs: Set<String> = []
    @Published private(set) var statusMessage: StatusMessage?

    private let executor: any ProcessActionExecuting
    private let coordinator: RemediationCoordinator
    private let eligibilityPolicy: ProcessActionEligibilityPolicy
    private let now: @Sendable () -> Date

    init(
        executor: any ProcessActionExecuting = ProcessActionProvider(),
        coordinator: RemediationCoordinator = RemediationCoordinator(),
        eligibilityPolicy: ProcessActionEligibilityPolicy = ProcessActionEligibilityPolicy(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.executor = executor
        self.coordinator = coordinator
        self.eligibilityPolicy = eligibilityPolicy
        self.now = now
    }

    /// 评估指定目标是否允许就地执行退出/强制终止。
    func eligibility(for target: DirectProcessTarget?) -> ProcessActionEligibility {
        guard let target else { return .ineligible(.identityIncomplete) }
        return eligibilityPolicy.evaluateDirect(target)
    }

    /// 返回该目标实例是否已在当前弹窗会话内确认退出。
    func isTerminated(_ target: DirectProcessTarget) -> Bool {
        terminatedTargetIDs.contains(target.id)
    }

    /// 打开二次确认对话框，仅在目标通过硬安全边界且无同实例在途执行时生效。
    func request(_ kind: ProcessActionKind, for target: DirectProcessTarget) {
        guard executingTargetID == nil,
              !isTerminated(target),
              eligibility(for: target).isEligible else {
            return
        }
        statusMessage = nil
        pendingRequest = PendingRequest(target: target, kind: kind)
    }

    /// 取消尚未确认的终止请求。
    func cancelPending() {
        pendingRequest = nil
    }

    /// 弹窗关闭时清理未确认对话态（不打断已确认并正在验证退出结果的执行任务）。
    func sheetClosed() {
        pendingRequest = nil
    }

    /// 确认并执行挂起的退出或强制终止请求，经 `RemediationCoordinator` 管控验证周期并更新原地结果反馈。
    func confirmPending() {
        guard let request = pendingRequest, executingTargetID == nil else { return }
        pendingRequest = nil
        executingTargetID = request.target.id
        statusMessage = nil

        let target = request.target
        let kind = request.kind
        let risk: RemediationRisk = kind == .forceQuit ? .force : .disruptive
        let timestamp = now()
        let evidenceVersion = UUID()
        let selectionID = UUID()

        Task { [self] in
            let prepared = await coordinator.prepare(
                kind: .processTermination,
                evidenceVersion: evidenceVersion,
                selectionID: selectionID,
                risk: risk,
                now: timestamp,
                lifetime: 30
            )
            let permit: RemediationExecutionPermit
            do {
                permit = try await coordinator.confirm(
                    preparedID: prepared.id,
                    evidenceVersion: evidenceVersion,
                    selectionID: selectionID,
                    risk: risk,
                    now: now()
                )
                try await coordinator.beginVerification(permit)
            } catch {
                executingTargetID = nil
                statusMessage = StatusMessage(
                    text: error.localizedDescription,
                    isWarning: true,
                    escalationTarget: nil
                )
                return
            }

            let result = await executor.requestDirectTermination(target, kind: kind)
            let completion: RemediationCompletion = result.outcome == .exited ? .succeeded : .failed
            try? await coordinator.finish(permit, completion: completion)

            executingTargetID = nil
            applyResult(result, target: target)
        }
    }

    /// 将执行结果映射为简洁明确的原地状态反馈；普通退出超时或被拒时提供一键升级强制终止入口。
    private func applyResult(_ result: ProcessActionResult, target: DirectProcessTarget) {
        switch result.outcome {
        case .exited:
            terminatedTargetIDs.insert(target.id)
            let key = target.isGUIApplication
                ? "Application exited."
                : "Process terminated."
            statusMessage = StatusMessage(
                text: NSLocalizedString(key, comment: ""),
                isWarning: false,
                escalationTarget: nil
            )
        case .refused:
            let canEscalate = result.kind == .normalQuit
            statusMessage = StatusMessage(
                text: NSLocalizedString(
                    canEscalate
                        ? "Normal quit was refused. You can Force Quit this process."
                        : "The system refused to terminate this process.",
                    comment: ""
                ),
                isWarning: true,
                escalationTarget: canEscalate ? target : nil
            )
        case .timedOut:
            let canEscalate = result.kind == .normalQuit
            statusMessage = StatusMessage(
                text: NSLocalizedString(
                    canEscalate
                        ? "Did not exit within 3 seconds. You can Force Quit it now."
                        : "Process still appears running after Force Quit.",
                    comment: ""
                ),
                isWarning: true,
                escalationTarget: canEscalate ? target : nil
            )
        case .stale:
            statusMessage = StatusMessage(
                text: NSLocalizedString("The process identity changed; no action was sent.", comment: ""),
                isWarning: true,
                escalationTarget: nil
            )
        case .unknown:
            statusMessage = StatusMessage(
                text: NSLocalizedString("Process identity could not be read. Exit is unverified.", comment: ""),
                isWarning: true,
                escalationTarget: nil
            )
        case let .ineligible(reason):
            statusMessage = StatusMessage(
                text: NSLocalizedString(reason.directSheetExplanationKey, comment: ""),
                isWarning: true,
                escalationTarget: nil
            )
        case .forceNotAuthorized:
            statusMessage = StatusMessage(
                text: NSLocalizedString("Force Quit could not be authorized.", comment: ""),
                isWarning: true,
                escalationTarget: nil
            )
        }
    }
}

/// 紧凑的应用/进程级「退出 + 强制终止」操作按钮组，用于详情页卡片头部或底栏。
struct DirectProcessActionButtons: View {
    let target: DirectProcessTarget?
    @ObservedObject var controller: DirectProcessActionController
    var compactReason: Bool = true

    var body: some View {
        let eligibility = controller.eligibility(for: target)
        if let target, controller.isTerminated(target) {
            Label("Exited", systemImage: "checkmark.circle.fill")
                .font(Theme.Font.micro.weight(.semibold))
                .foregroundStyle(Theme.health)
        } else if let target, controller.executingTargetID == target.id {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Stopping…")
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.secondaryInk)
            }
        } else if let target, eligibility.isEligible {
            HStack(spacing: 6) {
                LynxActionPillButton(
                    title: "Quit",
                    tint: Theme.warning,
                    action: { controller.request(.normalQuit, for: target) }
                )
                .disabled(controller.executingTargetID != nil)

                LynxActionPillButton(
                    title: "Force Quit",
                    tint: Theme.critical,
                    isProminent: true,
                    action: { controller.request(.forceQuit, for: target) }
                )
                .disabled(controller.executingTargetID != nil)
            }
        } else if case let .ineligible(reason) = eligibility, !compactReason {
            Text(LocalizedStringKey(reason.directSheetExplanationKey))
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
        }
    }
}

/// 在目标不可就地终止时渲染的一行低调说明（例如自身进程指引顶栏菜单，系统核心进程标明只读）。
struct DirectProcessIneligibilityNote: View {
    let target: DirectProcessTarget?
    @ObservedObject var controller: DirectProcessActionController

    var body: some View {
        if case let .ineligible(reason) = controller.eligibility(for: target) {
            Text(LocalizedStringKey(reason.directSheetExplanationKey))
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
        }
    }
}

/// 活跃子进程列表单行右侧的紧凑操作图标：复制 PID +（可安全终止时）优雅退出与强制终止小按钮。
struct DirectProcessRowActions: View {
    let pid: Int32
    let target: DirectProcessTarget?
    @ObservedObject var controller: DirectProcessActionController

    @State private var isQuitHovered = false
    @State private var isForceHovered = false

    var body: some View {
        HStack(spacing: 2) {
            InlineCopyIconButton(
                value: String(pid),
                helpKey: "Copy PID",
                accessibilityLabelKey: "Copy PID"
            )

            if let target, controller.isTerminated(target) {
                Image(systemName: "checkmark.circle.fill")
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.health)
                    .frame(width: 20, height: 20)
                    .help(NSLocalizedString("Exited", comment: ""))
            } else if let target, controller.executingTargetID == target.id {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 20, height: 20)
            } else if let target, controller.eligibility(for: target).isEligible {
                Button {
                    controller.request(.normalQuit, for: target)
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(isQuitHovered ? Theme.warning : Theme.mutedInk)
                        .frame(width: 20, height: 20)
                        .v2InteractiveSurface()
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                .fill(isQuitHovered ? Theme.warning.opacity(0.14) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .disabled(controller.executingTargetID != nil)
                .onHover { isQuitHovered = $0 }
                .help(NSLocalizedString("Quit process", comment: ""))
                .accessibilityLabel(LocalizedStringKey("Quit process"))

                Button {
                    controller.request(.forceQuit, for: target)
                } label: {
                    Image(systemName: "bolt.circle")
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(isForceHovered ? Theme.critical : Theme.mutedInk)
                        .frame(width: 20, height: 20)
                        .v2InteractiveSurface()
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                .fill(isForceHovered ? Theme.critical.opacity(0.14) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .disabled(controller.executingTargetID != nil)
                .onHover { isForceHovered = $0 }
                .help(NSLocalizedString("Force Quit process", comment: ""))
                .accessibilityLabel(LocalizedStringKey("Force Quit process"))
            }
        }
    }
}

/// 紧凑的执行状态回显条（成功退出、错误提示，以及普通退出失败后的一键升级强制终止按钮）。
struct DirectProcessStatusBanner: View {
    @ObservedObject var controller: DirectProcessActionController

    var body: some View {
        if let status = controller.statusMessage {
            HStack(spacing: 8) {
                Image(systemName: status.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(Theme.Font.micro)
                    .foregroundStyle(status.isWarning ? Theme.warning : Theme.health)
                    .accessibilityHidden(true)
                Text(status.text)
                    .font(Theme.Font.micro)
                    .foregroundStyle(status.isWarning ? Theme.warning : Theme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let escalation = status.escalationTarget,
                   !controller.isTerminated(escalation) {
                    LynxActionPillButton(
                        title: "Force Quit",
                        tint: Theme.critical,
                        isProminent: true,
                        action: { controller.request(.forceQuit, for: escalation) }
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .fill((status.isWarning ? Theme.warning : Theme.health).opacity(0.10))
            )
        }
    }
}

/// 为任意详情弹窗挂载统一的退出 / 强制终止二次确认框。
struct DirectProcessConfirmationModifier: ViewModifier {
    @ObservedObject var controller: DirectProcessActionController

    private var isPresented: Binding<Bool> {
        Binding(
            get: { controller.pendingRequest != nil },
            set: { if !$0 { controller.cancelPending() } }
        )
    }

    private var dialogTitle: String {
        guard let req = controller.pendingRequest else { return "" }
        let formatKey = req.kind == .forceQuit
            ? "Force Quit %@ (PID %@)?"
            : "Quit %@ (PID %@)?"
        return String(
            format: NSLocalizedString(formatKey, comment: ""),
            req.target.displayName,
            String(req.target.identity.pid)
        )
    }

    private var dialogMessage: String {
        guard let req = controller.pendingRequest else { return "" }
        if req.kind == .forceQuit {
            return NSLocalizedString(
                "Force Quit terminates this exact process immediately and may discard unsaved data.",
                comment: ""
            )
        }
        return NSLocalizedString(
            req.target.isGUIApplication
                ? "LynxBar will ask the application to quit cleanly and verify this exact process exits."
                : "LynxBar will send SIGTERM to this exact process instance and verify it exits.",
            comment: ""
        )
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(dialogTitle, isPresented: isPresented, titleVisibility: .visible) {
                if controller.pendingRequest?.kind == .forceQuit {
                    Button("Force Quit", role: .destructive) {
                        controller.confirmPending()
                    }
                } else {
                    Button("Quit") {
                        controller.confirmPending()
                    }
                }
                Button("Cancel", role: .cancel) {
                    controller.cancelPending()
                }
            } message: {
                Text(dialogMessage)
            }
            .onDisappear {
                controller.sheetClosed()
            }
    }
}

extension View {
    /// 挂载统一的就地退出 / 强制终止确认对话框与关闭清理。
    func directProcessConfirmationDialog(
        controller: DirectProcessActionController
    ) -> some View {
        modifier(DirectProcessConfirmationModifier(controller: controller))
    }
}

extension ProcessActionIneligibilityReason {
    /// 面向就地详情弹窗的简洁中文/英文不可终止原因说明。
    var directSheetExplanationKey: String {
        switch self {
        case .selfProcess:
            return "Use the top-bar menu to quit LynxBar."
        case .rootOwned:
            return "Root-owned process · inspection only."
        case .otherUser:
            return "Owned by another user · inspection only."
        case .commandLineOnly:
            return "Command-line process · inspection only."
        case .identityIncomplete:
            return "Process identity unavailable · inspection only."
        case .protectedSystemRole:
            return "Protected macOS system process · inspection only."
        case .applicationTerminated:
            return "This process has already exited."
        case .applicationIdentityChanged:
            return "Process identity changed."
        }
    }
}
