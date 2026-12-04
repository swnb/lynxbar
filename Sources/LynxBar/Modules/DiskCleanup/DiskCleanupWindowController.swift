import AppKit
import SwiftUI

@MainActor
final class DiskCleanupWindowController: NSWindowController,
    NSWindowDelegate {
    private let viewModel: DiskCleanupStudioViewModel

    init(viewModel: DiskCleanupStudioViewModel) {
        self.viewModel = viewModel
        let hostingController = NSHostingController(
            rootView: DiskCleanupView(viewModel: viewModel)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
            styleMask: [
                .titled,
                .closable,
                .miniaturizable,
                .resizable,
            ],
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString(
            "LynxBar — Free Up Space Safely",
            comment: ""
        )
        window.contentViewController = hostingController
        // Re-lock initial content size after assigning NSHostingController so first layout never collapses.
        window.setContentSize(NSSize(width: 760, height: 520))
        window.minSize = NSSize(width: 680, height: 460)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Presents the Disk Cleanup window centered and brought to front.
    func present() {
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Cancels in-flight scans or cleanup execution, dismisses Quick Look, and releases cached scan trees when the window closes.
    func windowWillClose(_ notification: Notification) {
        DiskCleanupQuickLookCoordinator.shared.dismissIfVisible()
        viewModel.releaseCachedDataOnWindowClose()
    }
}
