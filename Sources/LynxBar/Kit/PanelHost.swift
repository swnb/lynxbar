import AppKit

/// 主面板支持的键盘快捷键指令（仅在无内层 Sheet/Modal 且未处于文本编辑焦点时触发）。
enum PanelCommandShortcut: Equatable, Sendable {
    case toggleSettings
    case selectVisibleIndex(Int)
}

/// 无边框、可成为 key 窗口的弹出面板（支持 `Esc` 关闭与 `⌘,` / `⌘1–⌘8` 导航快捷键）。
private final class StatusBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var onCancel: (() -> Void)?
    var onCommandShortcut: ((PanelCommandShortcut) -> Bool)?

    /// 检查当前是否存在活跃的 Modal、子 Sheet 或可见的非阻塞 `NSSavePanel`，存在时禁止主面板截获键盘或关闭事件。
    private var hasBlockingModalOrSheet: Bool {
        NSApp.modalWindow != nil
            || attachedSheet != nil
            || !sheets.isEmpty
            || NSApp.windows.contains(where: { $0 is NSSavePanel && $0.isVisible })
    }

    /// 优先收起打开中的指标解释浮卡；若无指标解释浮卡且面板未挂载子 Sheet、Modal 或保存对话框，则响应 `Esc` 关闭主面板。
    override func cancelOperation(_ sender: Any?) {
        if MetricHelpCoordinator.shared.dismissIfPresented() {
            return
        }
        guard !hasBlockingModalOrSheet else {
            super.cancelOperation(sender)
            return
        }
        onCancel?()
    }

    /// 当 `firstResponder` 停留在面板本身且内层视图未消化 `Esc`（`keyCode == 53`）时兜底触发 `cancelOperation(_:)`，避免系统提示音。
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53, modifiers.isEmpty, !hasBlockingModalOrSheet {
            cancelOperation(nil)
            return
        }
        super.keyDown(with: event)
    }

    /// 处理主面板内 `⌘,` 与 `⌘1–⌘8` 快捷键（兼容大写锁定与数字小键盘）；文本编辑态或子 Sheet 打开时交还系统默认链路。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isKeyWindow,
              !hasBlockingModalOrSheet,
              !(firstResponder is NSTextView) else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers == .command,
              let key = event.charactersIgnoringModifiers else {
            return super.performKeyEquivalent(with: event)
        }
        if key == ",", onCommandShortcut?(.toggleSettings) == true {
            return true
        }
        if let digit = Int(key), (1...8).contains(digit),
           onCommandShortcut?(.selectVisibleIndex(digit)) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 管理某个 `NSStatusItem` 点击后弹出的下拉面板。
///
/// 用 `NSPanel` 手动定位（而非 `NSPopover`），避免 NSPopover 在状态栏 +
/// 多显示器场景下的坐标系问题，确保：
/// - 面板紧贴菜单栏图标正下方、水平居中；
/// - 只出现在图标所在的屏幕（多显示器场景正确）；
/// - 点击面板外部或按 `Esc` 自动关闭。
@MainActor
final class PanelHost: NSObject, MonitoringDemandOwner {
    private weak var statusItem: NSStatusItem?
    private let makeContent: @MainActor (@escaping (PanelDemandContext) -> Void) -> NSViewController
    private let initialContextProvider: @MainActor () -> PanelDemandContext
    private let onCommandShortcut: @MainActor (PanelCommandShortcut) -> Bool
    private var panel: StatusBarPanel?
    private var globalMonitor: Any?
    /// CALayer 的颜色是静态快照，不会随 NSAppearance 自动切换；用它监听
    /// contentView 的 effectiveAppearance，外观变化时手动刷新背景色。
    private var appearanceObservation: NSKeyValueObservation?

    private let cornerRadius: CGFloat = Theme.Radius.panel

    private let demandCoordinator: MonitoringDemandCoordinator
    private var panelTokens: [MonitoringModule: DemandToken] = [:]
    private var currentContext = PanelDemandContext(section: .overview)
    private var pendingOpenContext: PanelDemandContext?

    /// 面板从可见变为关闭时触发一次。Task C.2 用它在历史落盘的 5 分钟节流
    /// 之外补一次低成本 flush；默认 nil，不设置时行为与之前完全一致。
    var onClose: (() -> Void)?

    /// 当前主面板是否处于可见状态（供快捷键与单元测试校验）。
    var isVisible: Bool {
        panel?.isVisible == true
    }

    /// 构造菜单栏弹出面板宿主，按 `PanelDemandContext`（顶层页签 + 磁盘子视角）差量对账采样需求。
    init(
        statusItem: NSStatusItem,
        demandCoordinator: MonitoringDemandCoordinator,
        initialContextProvider: @escaping @MainActor () -> PanelDemandContext = {
            PanelDemandContext(section: .overview)
        },
        onCommandShortcut: @escaping @MainActor (PanelCommandShortcut) -> Bool = { _ in false },
        content: @escaping @MainActor (@escaping (PanelDemandContext) -> Void) -> NSViewController
    ) {
        self.statusItem = statusItem
        self.demandCoordinator = demandCoordinator
        self.initialContextProvider = initialContextProvider
        self.onCommandShortcut = onCommandShortcut
        self.makeContent = content
        super.init()
    }

    func toggle() {
        if panel?.isVisible == true {
            close()
        } else {
            show()
        }
    }

    /// 直接打开或切换主面板至指定 `PanelDemandContext`，精确对账对应 demand 并激活键盘焦点。
    func open(to context: PanelDemandContext) {
        if panel?.isVisible == true {
            updateContext(context)
            if !AppDelegate.isRunningUnderXCTest {
                NSApp.activate(ignoringOtherApps: true)
            }
            panel?.makeKeyAndOrderFront(nil)
        } else {
            pendingOpenContext = context
            show()
        }
    }

    /// 直接打开或切换主面板至指定 `section`（供状态栏右键菜单「设置…」等入口使用），保留当前磁盘子视角或默认 `.storage`。
    func open(to section: DashboardSection) {
        open(to: PanelDemandContext(section: section, diskMode: currentContext.diskMode))
    }

    /// 供测试或宿主显式触发与 `Esc` 同路径的取消关闭逻辑。
    func handleEscapeKey() {
        panel?.cancelOperation(nil)
    }

    /// 供单元测试向当前主面板派发原始 `NSEvent` 键盘快捷键，验证大写锁定、小键盘与 `keyDown` Esc 行为。
    @discardableResult
    func dispatchKeyEquivalentForTesting(_ event: NSEvent) -> Bool {
        panel?.performKeyEquivalent(with: event) ?? false
    }

    /// 供单元测试向当前主面板派发 `keyDown` 事件，验证未绑定焦点的 `Esc` 兜底关闭路径。
    func dispatchKeyDownForTesting(_ event: NSEvent) {
        panel?.keyDown(with: event)
    }

    func close() {
        MetricHelpCoordinator.shared.dismiss()
        let wasVisible = panel != nil
        panel?.orderOut(nil)
        panel = nil
        statusItem?.button?.highlight(false)
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        appearanceObservation = nil
        releasePanelTokens()
        currentContext = PanelDemandContext(section: .overview)
        pendingOpenContext = nil
        if wasVisible {
            onClose?()
        }
    }

    private func show() {
        defer { pendingOpenContext = nil }
        guard let button = statusItem?.button, let buttonWindow = button.window else { return }

        let openingContext = pendingOpenContext ?? initialContextProvider()
        currentContext = openingContext
        reconcilePanelTokens(for: openingContext)
        let viewController = makeContent { [weak self] context in
            self?.updateContext(context)
        }
        let size = measureSize(for: viewController)

        let panel = StatusBarPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.onCancel = { [weak self] in
            self?.close()
        }
        panel.onCommandShortcut = { [weak self] shortcut in
            self?.onCommandShortcut(shortcut) ?? false
        }
        panel.contentViewController = viewController
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false

        if let contentView = panel.contentView {
            contentView.wantsLayer = true
            contentView.layer?.cornerRadius = cornerRadius
            contentView.layer?.cornerCurve = .continuous
            contentView.layer?.masksToBounds = true
            contentView.layer?.borderWidth = 0.5
            applyPanelChrome(to: contentView)
            // observe(_:changeHandler:) 的闭包类型不携带 MainActor 隔离信息，编译器
            // 因此把它当成 nonisolated 上下文；effectiveAppearance 的变化实际总是在
            // 主线程上投递（AppKit 外观切换走主线程 UI 更新），用 assumeIsolated 显式
            // 断言，而不是 nonisolated(unsafe) 那种没有运行时校验的逃生舱。
            appearanceObservation = contentView.observe(\.effectiveAppearance) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    self?.applyPanelChrome(to: view)
                }
            }
        }

        position(panel: panel, button: button, buttonWindow: buttonWindow, size: size)
        self.panel = panel

        if !AppDelegate.isRunningUnderXCTest {
            NSApp.activate(ignoringOtherApps: true)
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 1
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.alphaValue = 0
            panel.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        button.highlight(true)
        installMonitor()
    }

    /// 在 view 自身的有效外观下解析面板背景（降低透明度时回退纯色）与 0.5pt 精密外框边。
    private func applyPanelChrome(to view: NSView) {
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            if Theme.shouldReduceTransparency {
                view.layer?.backgroundColor = Theme.panelBackground.cgColor
            } else {
                view.layer?.backgroundColor = NSColor.clear.cgColor
            }
            view.layer?.borderColor = Theme.nsPanelBorder.cgColor
        }
    }

    /// 测量内容期望尺寸（由 DashboardView 的 frame 固定宽高）。
    private func measureSize(for viewController: NSViewController) -> NSSize {
        let view = viewController.view
        view.layoutSubtreeIfNeeded()
        var size = view.fittingSize
        if size.width < 200 { size.width = 200 }
        if size.height < 200 { size.height = 200 }
        return size
    }

    /// 计算 panel 在屏幕上的位置：顶部居中对齐 button 底边，并约束在当前屏内。
    private func position(panel: NSPanel, button: NSButton, buttonWindow: NSWindow, size: NSSize) {
        // button frame 转到屏幕坐标（左下原点，y 向上为正）。
        let buttonOnScreen = buttonWindow.convertToScreen(button.frame)
        let anchorX = buttonOnScreen.midX
        // button 底边 ≈ 菜单栏下沿。
        let anchorBottomY = buttonOnScreen.minY

        // 用 button 所在的屏幕，确保多显示器下面板不跑到别的屏。
        let screen = buttonWindow.screen ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame

        var originX = anchorX - size.width / 2
        var originY = anchorBottomY - size.height

        // 水平：约束在屏内可见区域。
        originX = max(visible.minX, min(originX, visible.maxX - size.width))
        // 垂直：若超出屏底则上移到可见。
        if originY < visible.minY {
            originY = visible.minY
        }

        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
    }

    private func installMonitor() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard NSApp.modalWindow == nil,
                      !NSApp.windows.contains(where: { $0 is NSSavePanel && $0.isVisible }) else {
                    return
                }
                self?.close()
            }
        }
    }

    /// DashboardView 上报路由上下文切换时的回调。SwiftUI 可能为同一个可见
    /// 上下文反复重建 view 并重复上报（这也是不能用 View 结构体做 owner
    /// 的原因），因此这里对未变化的上下文直接短路，不做无意义的释放再申请。
    ///
    /// 面板已经关闭（`panel == nil`）时也直接忽略，避免任何时序缝隙让已关闭面板重新产生 demand。
    private func updateContext(_ context: PanelDemandContext) {
        guard panel != nil else { return }
        guard context != currentContext else { return }
        MetricHelpCoordinator.shared.dismiss()
        currentContext = context
        reconcilePanelTokens(for: context)
    }

    /// 差量对账面板当前上下文对应的模块 token：先为新增模块申请 token，再释放退出模块，
    /// 保持交集模块（如 `Storage <-> Activity` 切换时的 `.disk`）既有 token 不动，消除 `1 -> 0 -> 1` 假重启。
    private func reconcilePanelTokens(for context: PanelDemandContext) {
        let targetModules = MonitoringDemandBinding.modules(for: context)
        let targetSet = Set(targetModules)
        let existingSet = Set(panelTokens.keys)

        for module in targetModules where !existingSet.contains(module) {
            panelTokens[module] = demandCoordinator.acquire(
                module: module,
                reason: .panel(context.section),
                owner: self
            )
        }

        for module in existingSet.subtracting(targetSet) {
            panelTokens.removeValue(forKey: module)?.cancel()
        }
    }

    /// 释放面板当前持有的全部按需采样 token。
    private func releasePanelTokens() {
        panelTokens.values.forEach { $0.cancel() }
        panelTokens.removeAll()
    }
}
