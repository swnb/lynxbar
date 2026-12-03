import AppKit
import SwiftUI

/// 展示 LynxBar 应用图标、版本、开源隐私声明与诊断复制/GitHub/问题反馈快捷入口的关于窗口。
struct AboutView: View {
    let onReportIssue: () -> Void
    private let copyToClipboard: @MainActor (String) -> Bool
    private let openURL: @MainActor (URL) -> Bool

    @State private var copiedDiagnostics = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    /// 构造关于窗口视图，支持测试注入剪贴板与外部链接打开回调。
    init(
        onReportIssue: @escaping () -> Void = {},
        copyToClipboard: @escaping @MainActor (String) -> Bool = { ClipboardAction.copyToPasteboard($0) },
        openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        self.onReportIssue = onReportIssue
        self.copyToClipboard = copyToClipboard
        self.openURL = openURL
    }

    /// 供「复制信息」按钮使用的单行脱敏版本与系统架构摘要。
    static var diagnosticsSummaryLine: String {
        "LynxBar \(AppInfo.machineVersionString) · \(ReportIssueDiagnosticsSnapshot.osSummary())"
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 72, height: 72)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text("LynxBar")
                    .font(Theme.Font.title.bold())
                Text(AppInfo.versionString)
                    .font(Theme.Font.caption.weight(.medium))
                    .foregroundStyle(Theme.secondaryInk)
                Text("macOS menu bar system monitor")
                    .font(Theme.Font.callout)
                    .foregroundStyle(Theme.secondaryInk)
                    .multilineTextAlignment(.center)
                Text("MIT License · Local-first · Zero telemetry")
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.mutedInk)
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
            }

            Divider()
                .overlay(Theme.divider)
                .padding(.vertical, 2)

            HStack(spacing: 8) {
                LynxActionPillButton(
                    title: copiedDiagnostics ? "Copied" : "Copy Info",
                    tint: copiedDiagnostics ? Theme.health : Theme.secondaryInk,
                    action: copyDiagnosticsInfo
                )
                LynxActionPillButton(
                    title: "GitHub",
                    tint: Theme.secondaryInk,
                    action: { _ = openURL(GitHubIssueURLBuilder.repositoryURL) }
                )
                LynxActionPillButton(
                    title: "Report Issue…",
                    tint: Theme.selection,
                    isProminent: true,
                    action: onReportIssue
                )
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 24)
        .frame(width: 344)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
            copiedDiagnostics = false
        }
    }

    /// 复制单行脱敏版本与系统架构摘要并展示 1.5 秒已复制状态。
    private func copyDiagnosticsInfo() {
        guard copyToClipboard(Self.diagnosticsSummaryLine) else { return }
        copyFeedbackTask?.cancel()
        copiedDiagnostics = true
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_500))
            guard !Task.isCancelled else { return }
            copiedDiagnostics = false
        }
    }
}

/// 管理独立的「关于 LynxBar」原生窗口。
@MainActor
final class AboutWindowController: NSWindowController {
    /// 初始化关于窗口控制器，可选传入打开「报告问题」窗口的回调。
    init(onReportIssue: @escaping () -> Void = {}) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 344, height: 248),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString("About LynxBar", comment: "")
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        super.init(window: window)

        let controller = NSHostingController(
            rootView: AboutView(
                onReportIssue: { [weak self] in
                    self?.close()
                    onReportIssue()
                }
            )
        )
        window.contentViewController = controller
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 激活应用并将关于窗口置于最前。
    func show() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
