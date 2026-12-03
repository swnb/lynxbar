import AppKit
import SwiftUI

/// 管理独立的原生「报告问题（GitHub Issue）」窗口，避免在弹出面板内编辑时因点击外部失焦导致表单内容丢失。
@MainActor
final class ReportIssueWindowController: NSWindowController {
    private let viewModel: ReportIssueViewModel

    /// 初始化报告问题窗口控制器，注入实时健康状态读取闭包以便每次打开刷新脱敏诊断摘要。
    init(
        settings: Settings = .shared,
        historyStore: MetricHistoryStore = .shared,
        healthSeverityProvider: @escaping @MainActor () -> HealthSeverity = { .healthy }
    ) {
        let vm = ReportIssueViewModel(
            settings: settings,
            historyStore: historyStore,
            healthSeverityProvider: healthSeverityProvider
        )
        self.viewModel = vm

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString("LynxBar — Report an Issue", comment: "")
        window.minSize = NSSize(width: 480, height: 540)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)

        let rootView = ReportIssueView(
            viewModel: vm,
            onClose: { [weak self] in
                self?.close()
            }
        )
        window.contentViewController = NSHostingController(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 刷新最新脱敏诊断信息并将独立窗口前置激活。
    func show() {
        Task { @MainActor [weak self] in
            await self?.viewModel.refreshDiagnostics()
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
