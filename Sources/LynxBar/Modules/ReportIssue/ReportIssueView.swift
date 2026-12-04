import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 报告问题窗口状态管理器，支持注入剪贴板与浏览器打开闭包以实现离线单元测试。
@MainActor
final class ReportIssueViewModel: ObservableObject {
    @Published var draft: ReportIssueDraft
    @Published var isDiagnosticPreviewExpanded = false
    @Published private(set) var feedback: (message: String, isWarning: Bool)?

    private let settings: Settings
    private let historyStore: MetricHistoryStore
    private let diagnosticsCoordinator: AppDiagnosticsCoordinator
    private let healthSeverityProvider: @MainActor () -> HealthSeverity
    private let activeModulesProvider: @MainActor () -> [String]
    private let recentErrorLogsProvider: @Sendable () -> [String]
    private let openURLHandler: @MainActor (URL) -> Bool
    private let copyToClipboardHandler: @MainActor (String) -> Bool
    private let exportDiagnosticsHandler: @MainActor (String) -> Bool
    private var feedbackClearTask: Task<Void, Never>?
    private var diagnosticsRefreshTask: Task<Void, Never>?

    /// 构造报告问题视图模型，自动采集当前脱敏环境信息并推断默认安装方式。
    init(
        settings: Settings = .shared,
        historyStore: MetricHistoryStore = .shared,
        diagnosticsCoordinator: AppDiagnosticsCoordinator = .shared,
        bundlePath: String = Bundle.main.bundlePath,
        healthSeverityProvider: @escaping @MainActor () -> HealthSeverity = { .healthy },
        activeModulesProvider: @escaping @MainActor () -> [String] = { [] },
        recentErrorLogsProvider: @escaping @Sendable () -> [String] = {
            OSLogRecentErrorReader.readRecentErrors()
        },
        openURLHandler: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        copyToClipboardHandler: @escaping @MainActor (String) -> Bool = { ClipboardAction.copyToPasteboard($0) },
        exportDiagnosticsHandler: (@MainActor (String) -> Bool)? = nil
    ) {
        self.settings = settings
        self.historyStore = historyStore
        self.diagnosticsCoordinator = diagnosticsCoordinator
        self.healthSeverityProvider = healthSeverityProvider
        self.activeModulesProvider = activeModulesProvider
        self.recentErrorLogsProvider = recentErrorLogsProvider
        self.openURLHandler = openURLHandler
        self.copyToClipboardHandler = copyToClipboardHandler
        self.exportDiagnosticsHandler = exportDiagnosticsHandler ?? { content in
            Self.saveDiagnosticsBundleToFile(content)
        }
        let memory = diagnosticsCoordinator.currentMemorySnapshot()
        let initialDiagnostics = ReportIssueDiagnosticsSnapshot.capture(
            settings: settings,
            historyBucketCount: nil,
            healthSeverity: healthSeverityProvider(),
            selfMemorySummary: memory.formattedSummary,
            uptimeSummary: memory.formattedUptime,
            activeModules: activeModulesProvider()
        )
        self.draft = ReportIssueDraft(
            installMethod: ReportIssueInstallMethod.inferred(bundlePath: bundlePath),
            diagnostics: initialDiagnostics
        )
    }

    /// 异步刷新最新脱敏运行诊断摘要（含本地历史桶数、自身内存水位、本地异常记录与近期错误日志），并自动取消旧的并发刷新任务。
    func refreshDiagnostics() async {
        diagnosticsRefreshTask?.cancel()
        let logsProvider = recentErrorLogsProvider
        let store = diagnosticsCoordinator.store
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            async let stats = self.historyStore.storageStats()
            async let incidents = store.recentIncidents()
            let errorLogs = await Task.detached(priority: .utility) {
                logsProvider()
            }.value
            let resolvedStats = await stats
            let resolvedIncidents = await incidents
            guard !Task.isCancelled else { return }
            let memory = self.diagnosticsCoordinator.currentMemorySnapshot()
            self.draft.diagnostics = ReportIssueDiagnosticsSnapshot.capture(
                settings: self.settings,
                historyBucketCount: resolvedStats.totalBucketCount,
                healthSeverity: self.healthSeverityProvider(),
                selfMemorySummary: memory.formattedSummary,
                uptimeSummary: memory.formattedUptime,
                activeModules: self.activeModulesProvider(),
                recentIncidents: resolvedIncidents,
                recentErrorLogs: errorLogs
            )
        }
        diagnosticsRefreshTask = task
        await task.value
    }

    /// 导出完整脱敏诊断文本（含本地异常记录、近期错误日志与版本化 JSON 负载）到本地文件。
    @discardableResult
    func exportDiagnostics() -> Bool {
        let bundle = draft.diagnostics.formattedExportBundle()
        if exportDiagnosticsHandler(bundle) {
            showFeedback(NSLocalizedString("Diagnostic report exported", comment: ""), isWarning: false)
            return true
        }
        return false
    }

    /// 使用原生保存面板将脱敏诊断包写入用户选定的 `.txt` 文件。
    private static func saveDiagnosticsBundleToFile(_ content: String) -> Bool {
        let panel = NSSavePanel()
        panel.title = NSLocalizedString("Export Sanitized Diagnostics", comment: "")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "LynxBar-diagnostics-\(formatter.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            Log.app.error("Failed to export diagnostics file: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// 窗口关闭时取消所有后台计时与刷新任务，并清理临时反馈条，避免下次打开残留旧提示。
    func windowDidClose() {
        feedbackClearTask?.cancel()
        feedbackClearTask = nil
        diagnosticsRefreshTask?.cancel()
        diagnosticsRefreshTask = nil
        feedback = nil
    }

    /// 生成完整 Markdown 并复制到系统剪贴板，展示即时结果反馈。
    @discardableResult
    func copyMarkdown() -> Bool {
        let markdown = GitHubIssueURLBuilder.markdown(for: draft)
        if copyToClipboardHandler(markdown) {
            showFeedback(NSLocalizedString("Issue Markdown copied to clipboard", comment: ""), isWarning: false)
            return true
        }
        showFeedback(NSLocalizedString("Could not copy to clipboard", comment: ""), isWarning: true)
        return false
    }

    /// 构造 GitHub Issue Form 预填 URL 并在默认浏览器中打开；若内容超长则先自动将完整 Markdown 写入剪贴板。
    @discardableResult
    func openInGitHub() -> GitHubIssueURLResult {
        let result = GitHubIssueURLBuilder.build(for: draft)
        var copiedForOverflow = false
        if result.truncatedToClipboard {
            copiedForOverflow = copyToClipboardHandler(result.markdown)
        }
        let opened = openURLHandler(result.url)
        if !opened {
            showFeedback(NSLocalizedString("Could not open browser. Use Copy Markdown instead.", comment: ""), isWarning: true)
        } else if result.truncatedToClipboard {
            showFeedback(
                NSLocalizedString(
                    copiedForOverflow
                        ? "Opened GitHub · full report copied to clipboard to paste"
                        : "Opened GitHub · copy full report manually if truncated",
                    comment: ""
                ),
                isWarning: !copiedForOverflow
            )
        } else {
            showFeedback(NSLocalizedString("Opened pre-filled issue form on GitHub", comment: ""), isWarning: false)
        }
        return result
    }

    /// 打开 GitHub 私密安全漏洞报告页面（Security Advisories）。
    func openSecurityAdvisories() {
        _ = openURLHandler(GitHubIssueURLBuilder.securityAdvisoriesURL)
    }

    /// 展示限时状态反馈条并在 4 秒后自动收起。
    private func showFeedback(_ message: String, isWarning: Bool) {
        feedbackClearTask?.cancel()
        feedback = (message, isWarning)
        feedbackClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.feedback = nil
        }
    }
}

/// 原生报告问题独立窗口视图：支持 Bug Report / Feature Request 表单填写、脱敏诊断预览及一键导入 GitHub Issue。
struct ReportIssueView: View {
    @ObservedObject var viewModel: ReportIssueViewModel
    let onClose: () -> Void

    @State private var isPreviewToggleHovered = false
    @FocusState private var isPreviewToggleFocused: Bool
    @State private var isSecurityHovered = false
    @FocusState private var isSecurityFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    privacyReminderCard
                    metadataCard
                    detailsCard
                    diagnosticsCard
                }
                .padding(14)
            }
            .scrollIndicators(.hidden)
            Divider().overlay(Theme.divider)
            footer
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 540, idealHeight: 640)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .onDisappear {
            viewModel.windowDidClose()
        }
    }

    /// 顶部标题栏与 Bug / Feature 双模式分段切换。
    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.selection.opacity(0.14))
                Image(systemName: "exclamationmark.bubble.fill")
                    .font(Theme.Font.callout.weight(.semibold))
                    .foregroundStyle(Theme.selection)
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text("Report an Issue")
                    .font(Theme.Font.title3.weight(.bold))
                Text("Pre-fills the GitHub issue form in your browser · no account token needed")
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            LynxSegmentedPill(
                options: ReportIssueKind.allCases,
                selection: viewModel.draft.kind,
                title: { $0.localizationKey },
                minItemWidth: 82,
                itemHeight: 24,
                onSelect: { viewModel.draft.kind = $0 }
            )
        }
        .padding(.horizontal, 14)
        .frame(height: 54)
    }

    /// 顶部隐私提醒与安全漏洞私密披露入口。
    private var privacyReminderCard: some View {
        V2Card(accentTint: Theme.health) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .font(Theme.Font.caption.weight(.semibold))
                    .foregroundStyle(Theme.health)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Never include OAuth tokens, Keychain data, passwords, or private IPs/paths in public issues.")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        viewModel.openSecurityAdvisories()
                    } label: {
                        HStack(spacing: 3) {
                            Text("Report a security vulnerability privately")
                            Image(systemName: "arrow.up.right")
                                .font(Theme.Font.micro.weight(.semibold))
                        }
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(Theme.selection)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .v2InteractiveSurface()
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isSecurityHovered ? Theme.hoverFill : Color.clear)
                        )
                        .overlay {
                            if isSecurityFocused {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .stroke(Theme.focusRingColor(isSelected: false), lineWidth: 2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .focused($isSecurityFocused)
                    .onHover { isSecurityHovered = $0 }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    /// 标题与分类元数据卡片（严格对应官方 GitHub Issue Form 下拉选项）。
    private var metadataCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Summary")
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(Theme.secondaryInk)
                    TextField(
                        viewModel.draft.kind == .bugReport
                            ? "Short description of the problem"
                            : "Short summary of the proposed feature",
                        text: $viewModel.draft.title
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.Font.caption)
                }

                if viewModel.draft.kind == .bugReport {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Affected area")
                                .font(Theme.Font.micro.weight(.semibold))
                                .foregroundStyle(Theme.secondaryInk)
                            Picker("Affected area", selection: $viewModel.draft.bugArea) {
                                ForEach(ReportIssueBugArea.allCases) { area in
                                    Text(area.rawValue).tag(area)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Installation method")
                                .font(Theme.Font.micro.weight(.semibold))
                                .foregroundStyle(Theme.secondaryInk)
                            Picker("Installation method", selection: $viewModel.draft.installMethod) {
                                ForEach(ReportIssueInstallMethod.allCases) { method in
                                    Text(method.rawValue).tag(method)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Module / Area")
                            .font(Theme.Font.micro.weight(.semibold))
                            .foregroundStyle(Theme.secondaryInk)
                        Picker("Module / Area", selection: $viewModel.draft.featureArea) {
                            ForEach(ReportIssueFeatureArea.allCases) { area in
                                Text(area.rawValue).tag(area)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(10)
            .controlSize(.small)
        }
    }

    /// 正文多行输入区域，根据 Bug / Feature 模式动态切换对应字段。
    private var detailsCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                if viewModel.draft.kind == .bugReport {
                    issueTextArea(
                        title: "Steps to reproduce",
                        placeholder: "1. Open LynxBar from the menu bar\n2. Navigate to …\n3. Observe …",
                        text: $viewModel.draft.stepsToReproduce,
                        minHeight: 74
                    )
                    issueTextArea(
                        title: "Expected vs. actual behavior",
                        placeholder: "What did you expect to happen, and what happened instead?",
                        text: $viewModel.draft.expectedAndActual,
                        minHeight: 74
                    )
                } else {
                    issueTextArea(
                        title: "Problem statement",
                        placeholder: "What problem does this solve or what workflow would it improve?",
                        text: $viewModel.draft.problemStatement,
                        minHeight: 62
                    )
                    issueTextArea(
                        title: "Proposed solution",
                        placeholder: "Describe the desired UX, metric semantics, or provider behavior.",
                        text: $viewModel.draft.proposedSolution,
                        minHeight: 62
                    )
                    issueTextArea(
                        title: "Privacy & system boundary considerations",
                        placeholder: "Opt-in toggle, network calls, permissions, or local-only boundary…",
                        text: $viewModel.draft.privacyConsiderations,
                        minHeight: 46
                    )
                }
            }
            .padding(10)
        }
    }

    /// 脱敏诊断摘要开关与可展开只读预览，保证用户清楚看到附带的每一行信息。
    private var diagnosticsCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Toggle(isOn: $viewModel.draft.includeDiagnostics) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Include sanitized diagnostics")
                                .font(Theme.Font.caption.weight(.semibold))
                            Text("App version, macOS, self memory, recent local incidents & error summary · zero paths, IPs, or tokens")
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.mutedInk)
                                .lineLimit(2)
                        }
                    }
                    .toggleStyle(SwitchToggleStyle(tint: Theme.selection))
                    .controlSize(.small)

                    Spacer(minLength: 4)

                    LynxActionPillButton(
                        title: "Export…",
                        tint: Theme.secondaryInk,
                        action: { _ = viewModel.exportDiagnostics() }
                    )

                    Button {
                        viewModel.isDiagnosticPreviewExpanded.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Text(viewModel.isDiagnosticPreviewExpanded ? "Hide preview" : "Preview")
                            Image(systemName: viewModel.isDiagnosticPreviewExpanded ? "chevron.up" : "chevron.down")
                                .font(Theme.Font.micro.weight(.semibold))
                        }
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .v2InteractiveSurface()
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                .fill(isPreviewToggleHovered ? Theme.hoverFill : Color.clear)
                        )
                        .overlay {
                            if isPreviewToggleFocused {
                                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                    .stroke(Theme.focusRingColor(isSelected: false), lineWidth: 2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .focused($isPreviewToggleFocused)
                    .onHover { isPreviewToggleHovered = $0 }
                    .accessibilityValue(
                        NSLocalizedString(
                            viewModel.isDiagnosticPreviewExpanded ? "Expanded" : "Collapsed",
                            comment: ""
                        )
                    )
                }

                if viewModel.isDiagnosticPreviewExpanded {
                    Text(viewModel.draft.diagnostics.formattedDiagnosticBlock)
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.secondaryInk)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Theme.raised)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Theme.cardHairline, lineWidth: 0.5)
                        }
                }
            }
            .padding(10)
        }
    }

    /// 底部操作栏：状态提示、关闭、复制 Markdown 与在 GitHub 打开预填表单。
    private var footer: some View {
        HStack(spacing: 8) {
            if let feedback = viewModel.feedback {
                HStack(spacing: 5) {
                    Image(systemName: feedback.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(Theme.Font.micro)
                        .foregroundStyle(feedback.isWarning ? Theme.warning : Theme.health)
                        .accessibilityHidden(true)
                    Text(feedback.message)
                        .font(Theme.Font.micro)
                        .foregroundStyle(feedback.isWarning ? Theme.warning : Theme.secondaryInk)
                        .lineLimit(2)
                }
            } else {
                Text(viewModel.draft.diagnostics.compactFooterSummary)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            LynxActionPillButton(
                title: "Close",
                tint: Theme.secondaryInk,
                action: onClose
            )
            .layoutPriority(1)

            LynxActionPillButton(
                title: "Copy Markdown",
                tint: Theme.secondaryInk,
                action: { _ = viewModel.copyMarkdown() }
            )
            .layoutPriority(1)

            LynxActionPillButton(
                title: "Open on GitHub",
                tint: Theme.selection,
                isProminent: true,
                action: { _ = viewModel.openInGitHub() }
            )
            .disabled(!viewModel.draft.canSubmit)
            .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
    }

    /// 带占位提示、无障碍标签与描边边框的多行文本编辑组件。
    private func issueTextArea(
        title: String,
        placeholder: String,
        text: Binding<String>,
        minHeight: CGFloat
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(LocalizedStringKey(title))
                .font(Theme.Font.micro.weight(.semibold))
                .foregroundStyle(Theme.secondaryInk)
            ZStack(alignment: .topLeading) {
                TextEditor(text: text)
                    .font(Theme.Font.caption)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .frame(minHeight: minHeight, maxHeight: minHeight + 48)
                    .background(Theme.raised)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Theme.cardHairline, lineWidth: 0.5)
                    }
                    .accessibilityLabel(Text(LocalizedStringKey(title)))
                if text.wrappedValue.isEmpty {
                    Text(LocalizedStringKey(placeholder))
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.mutedInk)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}
