import AppKit
import SwiftUI

/// 管理独立的原生「报告问题（GitHub Issue）」窗口，避免在弹出面板内编辑时因点击外部失焦导致表单内容丢失。
@MainActor
final class ReportIssueWindowController: NSWindowController, NSWindowDelegate {
    private static let initialSize = NSSize(width: 540, height: 640)
    private let viewModel: ReportIssueViewModel
    private var showRefreshTask: Task<Void, Never>?

    /// 初始化报告问题窗口控制器，先挂载 SwiftUI 内容再显式定尺寸并居中，防止 `NSHostingController` 缩成最小尺寸。
    init(
        settings: Settings = .shared,
        historyStore: MetricHistoryStore = .shared,
        diagnosticsCoordinator: AppDiagnosticsCoordinator = .shared,
        healthSeverityProvider: @escaping @MainActor () -> HealthSeverity = { .healthy },
        activeModulesProvider: @escaping @MainActor () -> [String] = { [] }
    ) {
        let vm = ReportIssueViewModel(
            settings: settings,
            historyStore: historyStore,
            diagnosticsCoordinator: diagnosticsCoordinator,
            healthSeverityProvider: healthSeverityProvider,
            activeModulesProvider: activeModulesProvider
        )
        self.viewModel = vm

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString("LynxBar — Report an Issue", comment: "")
        window.minSize = NSSize(width: 480, height: 540)
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self

        let rootView = ReportIssueView(
            viewModel: vm,
            onClose: { [weak self] in
                self?.close()
            }
        )
        window.contentViewController = NSHostingController(rootView: rootView)
        window.setContentSize(Self.initialSize)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 刷新最新脱敏诊断信息并将独立窗口前置激活。
    func show() {
        showRefreshTask?.cancel()
        showRefreshTask = Task { @MainActor [weak self] in
            await self?.viewModel.refreshDiagnostics()
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// 窗口关闭时取消在途刷新并清空临时提示条，避免下次重新打开窗口残留过期状态。
    func windowWillClose(_ notification: Notification) {
        showRefreshTask?.cancel()
        showRefreshTask = nil
        viewModel.windowDidClose()
    }
}
