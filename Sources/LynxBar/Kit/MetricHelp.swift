import AppKit
import SwiftUI

/// Centralized registry of technical metric explanations shown by hover/click `?` floating help cards across detail panels.
enum MetricHelpTopic: String, CaseIterable, Hashable, Sendable, Identifiable {
    // CPU
    case cpuLoadAverage
    case cpuPerformanceCores
    case cpuEfficiencyCores
    case processPIDs
    case thermalState

    // Memory
    case memoryPressure
    case memorySwap
    case memoryCompressed
    case memoryApp
    case memoryWired
    case memoryCached

    // Disk
    case diskPurgeable
    case diskIOPS
    case diskPhysicalDisks
    case diskStorageThresholds
    case diskCapacityVsIO
    case diskSMARTLifespan

    // Network
    case networkThroughput
    case networkExternalTraffic
    case networkVPN
    case networkPublicIP
    case networkPrivateIP
    case networkIPv6
    case networkMAC

    // GPU
    case gpuRenderer
    case gpuTiler
    case gpuMemoryWorkingSet

    // Battery
    case batteryHealthAndCycles
    case batteryLowPowerMode
    case batteryPowerAndSystemLoad

    // AI Quota
    case aiQuotaPace

    /// Stable identifier backed by the topic's raw string name.
    var id: String { rawValue }

    /// Localization key for the help card heading.
    var titleKey: String { "metricHelp.\(rawValue).title" }

    /// Localization key for the plain-language "What it is" explanation.
    var whatItIsKey: String { "metricHelp.\(rawValue).what" }

    /// Localization key for the practical "Why it matters" takeaway.
    var whyItMattersKey: String { "metricHelp.\(rawValue).why" }

    /// Default module accent tint used when callers do not supply a dynamic state tint.
    var defaultTint: Color {
        switch self {
        case .cpuLoadAverage, .cpuPerformanceCores, .cpuEfficiencyCores, .processPIDs:
            return Theme.cpu
        case .thermalState:
            return Theme.warning
        case .memoryPressure, .memorySwap, .memoryCompressed, .memoryApp, .memoryWired, .memoryCached:
            return Theme.memory
        case .diskPurgeable, .diskIOPS, .diskPhysicalDisks, .diskStorageThresholds, .diskCapacityVsIO, .diskSMARTLifespan:
            return Theme.disk
        case .networkThroughput, .networkExternalTraffic, .networkPublicIP, .networkPrivateIP, .networkIPv6, .networkMAC:
            return Theme.networkInput
        case .networkVPN:
            return Theme.networkOutput
        case .gpuRenderer, .gpuTiler, .gpuMemoryWorkingSet:
            return Theme.gpu
        case .batteryHealthAndCycles, .batteryLowPowerMode, .batteryPowerAndSystemLoad:
            return Theme.battery
        case .aiQuotaPace:
            return Theme.aiUsage
        }
    }

    /// Localized title displayed at the top of the help card and in VoiceOver labels.
    var localizedTitle: String {
        NSLocalizedString(titleKey, comment: "")
    }

    /// Localized description of what the metric measures and where macOS reports it from.
    var localizedWhatItIs: String {
        NSLocalizedString(whatItIsKey, comment: "")
    }

    /// Localized guidance on how to interpret the metric during troubleshooting.
    var localizedWhyItMatters: String {
        NSLocalizedString(whyItMattersKey, comment: "")
    }

    /// Combined plain-language hint read by VoiceOver when focusing the `?` badge.
    var accessibilityHintText: String {
        let what = localizedWhatItIs
        let why = localizedWhyItMatters
        let separator = what.hasSuffix("。") ? "" : " "
        return "\(what)\(separator)\(why)"
    }
}

/// Hover dwell, dismissal grace delays, and floating card geometry constants for `MetricHelpBadge`.
enum MetricHelpPopoverTiming {
    static let showDelay: Duration = .milliseconds(160)
    static let triggerExitHideDelay: Duration = .milliseconds(140)
    static let popoverExitHideDelay: Duration = .milliseconds(120)
    static let popoverWidth: CGFloat = 244
    static let anchorVerticalGap: CGFloat = 6
    static let screenEdgeMargin: CGFloat = 8
}

/// Pure deterministic state machine governing single-panel exclusivity, hover dwell/grace,
/// click-to-pin / hover-suppression, and scroll dismissal for metric help cards.
struct MetricHelpPopoverState: Equatable, Sendable {
    /// Lifecycle phase of the currently active metric help interaction.
    enum Phase: Equatable, Sendable {
        case closed
        case hoverSuppressed
        case hoverOpen
        case pinned
    }

    /// Asynchronous transition that the coordinator must schedule (or cancel when `.none`).
    enum PendingTransition: Equatable, Sendable {
        case none
        case show(UUID)
        case hide(UUID, Duration)
    }

    private(set) var activeID: UUID?
    private(set) var topic: MetricHelpTopic?
    private(set) var phase: Phase = .closed
    private(set) var isTriggerHovered = false
    private(set) var isPopoverHovered = false
    private var lastExitWasPopover = false

    /// Whether the floating help card should currently be visible on screen.
    var isPresented: Bool {
        phase == .hoverOpen || phase == .pinned
    }

    /// The delayed transition required by the current state, derived directly so timers cannot drift from state.
    var pendingTransition: PendingTransition {
        guard let activeID else { return .none }
        switch phase {
        case .closed:
            return isTriggerHovered ? .show(activeID) : .none
        case .hoverOpen:
            guard !isTriggerHovered, !isPopoverHovered else { return .none }
            let delay = lastExitWasPopover
                ? MetricHelpPopoverTiming.popoverExitHideDelay
                : MetricHelpPopoverTiming.triggerExitHideDelay
            return .hide(activeID, delay)
        case .hoverSuppressed, .pinned:
            return .none
        }
    }

    /// Handles pointer hover enter/exit on trigger badge `id`.
    mutating func triggerHoverChanged(id: UUID, topic: MetricHelpTopic, hovering: Bool) {
        if hovering {
            if activeID == id {
                self.topic = topic
                isTriggerHovered = true
                lastExitWasPopover = false
            } else {
                // Single-popover exclusivity: hovering a different badge replaces any prior active badge cleanly.
                activeID = id
                self.topic = topic
                phase = .closed
                isTriggerHovered = true
                isPopoverHovered = false
                lastExitWasPopover = false
            }
        } else {
            // Ignore stale hover-exit callbacks from an older badge that is no longer active.
            guard activeID == id else { return }
            isTriggerHovered = false
            lastExitWasPopover = false
            switch phase {
            case .hoverSuppressed, .closed:
                dismiss()
            case .hoverOpen, .pinned:
                break
            }
        }
    }

    /// Handles pointer hover enter/exit on the floating help card surface.
    mutating func popoverHoverChanged(hovering: Bool) {
        guard activeID != nil else { return }
        isPopoverHovered = hovering
        if hovering {
            lastExitWasPopover = false
        } else {
            lastExitWasPopover = true
        }
    }

    /// Handles click or keyboard activation on trigger badge `id`.
    /// Clicking an already-open trigger closes immediately and suppresses hover re-open until pointer exit.
    mutating func triggerClicked(id: UUID, topic: MetricHelpTopic) {
        if activeID == id, isPresented {
            phase = .hoverSuppressed
            isPopoverHovered = false
            lastExitWasPopover = false
        } else {
            if activeID != id {
                isTriggerHovered = false
            }
            activeID = id
            self.topic = topic
            phase = .pinned
            isPopoverHovered = false
            lastExitWasPopover = false
        }
    }

    /// Applies the currently scheduled delayed transition once its sleep interval elapses.
    mutating func commitPendingTransition() {
        switch pendingTransition {
        case .none:
            break
        case let .show(id):
            guard activeID == id, phase == .closed, isTriggerHovered else { return }
            phase = .hoverOpen
        case let .hide(id, _):
            guard activeID == id, phase == .hoverOpen, !isTriggerHovered, !isPopoverHovered else { return }
            dismiss()
        }
    }

    /// Dismisses hover-open or pending-hover help when a scroll gesture moves the trigger beneath the pointer.
    /// Pinned help cards remain open because the user explicitly clicked to keep them visible.
    mutating func scrollOccurred() {
        guard phase != .pinned else { return }
        dismiss()
    }

    /// Clears active state when the currently active trigger view leaves the hierarchy.
    mutating func badgeDisappeared(id: UUID) {
        guard activeID == id else { return }
        dismiss()
    }

    /// Unconditionally resets the state machine to `.closed` and clears all hover flags.
    mutating func dismiss() {
        activeID = nil
        topic = nil
        phase = .closed
        isTriggerHovered = false
        isPopoverHovered = false
        lastExitWasPopover = false
    }
}

/// Borderless non-activating floating panel that renders metric help cards above `StatusBarPanel`
/// without stealing `isKeyWindow` or blocking `⌘,` / `⌘1–⌘8` keyboard shortcuts.
private final class NonActivatingHelpPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Transparent hit-test-transparent `NSView` used to read a badge's live screen-space anchor rect and host window.
private final class PassthroughAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Weakly tracks the AppKit anchor view behind a `MetricHelpBadge` so the coordinator can position
/// the floating panel and test click-away coordinates on demand with zero layout impact.
@MainActor
final class MetricHelpAnchorBox {
    weak var view: NSView?

    /// Hosting `NSWindow` containing the badge, if attached to a window hierarchy.
    var anchorWindow: NSWindow? { view?.window }

    /// Exact screen-space frame of the badge in AppKit bottom-left screen coordinates.
    var screenRect: NSRect? {
        guard let view, let window = view.window else { return nil }
        let rectInWindow = view.convert(view.bounds, to: nil)
        return window.convertToScreen(rectInWindow)
    }
}

/// Zero-overhead `NSViewRepresentable` bridging a `MetricHelpBadge` to its `MetricHelpAnchorBox`.
private struct MetricHelpAnchorReader: NSViewRepresentable {
    let box: MetricHelpAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughAnchorView(frame: .zero)
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

/// Coordinates the single shared non-key floating metric help panel across the entire application.
/// Enforces single-panel exclusivity, appearance/locale mirroring, above-first placement, and Esc/scroll/click-away dismissal.
@MainActor
final class MetricHelpCoordinator: ObservableObject {
    /// App-wide singleton coordinator shared by `MetricHelpBadge` instances and `PanelHost`.
    static let shared = MetricHelpCoordinator()

    /// Snapshot of visual context captured from the active `MetricHelpBadge`.
    private struct PresentationContext {
        let topic: MetricHelpTopic
        let tint: Color
        let anchor: MetricHelpAnchorBox
        let locale: Locale
        let dynamicTypeSize: DynamicTypeSize
    }

    /// Identity of the help card currently mounted inside `panel` so hover handoffs never rebuild the hosting view.
    private struct DisplayedPresentationKey: Equatable {
        let badgeID: UUID
        let topic: MetricHelpTopic
    }

    /// Currently presented badge identifier, observed by badges to render active highlight and focus ring styling.
    @Published private(set) var presentedBadgeID: UUID?

    private(set) var state = MetricHelpPopoverState()
    private var activeContext: PresentationContext?
    private var displayedKey: DisplayedPresentationKey?
    private var panel: NonActivatingHelpPanel?
    private var transitionTask: Task<Void, Never>?
    private var scrollMonitor: Any?
    private var clickMonitor: Any?

    init() {}

    /// Pure geometry helper computing the floating panel origin in AppKit bottom-left screen coordinates.
    /// Defaults to placing the card ABOVE the trigger anchor so stacked metric rows below remain uncovered,
    /// flipping BELOW only when top headroom is insufficient, and clamping horizontally/vertically inside `visibleFrame`.
    nonisolated static func panelOrigin(
        forAnchor anchor: NSRect,
        panelSize: NSSize,
        visibleFrame: NSRect
    ) -> NSPoint {
        let margin = MetricHelpPopoverTiming.screenEdgeMargin
        let gap = MetricHelpPopoverTiming.anchorVerticalGap

        let idealX = anchor.midX - panelSize.width / 2
        let minX = visibleFrame.minX + margin
        let maxX = visibleFrame.maxX - panelSize.width - margin
        let clampedX = maxX < minX ? visibleFrame.minX : min(max(idealX, minX), maxX)

        let aboveY = anchor.maxY + gap
        let fitsAbove = aboveY + panelSize.height <= visibleFrame.maxY - margin
        let rawY = fitsAbove ? aboveY : anchor.minY - panelSize.height - gap

        let minY = visibleFrame.minY + margin
        let maxY = visibleFrame.maxY - panelSize.height - margin
        let clampedY = maxY < minY ? visibleFrame.minY : min(max(rawY, minY), maxY)

        return NSPoint(x: clampedX, y: clampedY)
    }

    /// Processes hover enter/exit events from a `MetricHelpBadge` trigger.
    func triggerHoverChanged(
        id: UUID,
        topic: MetricHelpTopic,
        tint: Color,
        hovering: Bool,
        anchor: MetricHelpAnchorBox,
        locale: Locale,
        dynamicTypeSize: DynamicTypeSize
    ) {
        if hovering {
            activeContext = PresentationContext(
                topic: topic,
                tint: tint,
                anchor: anchor,
                locale: locale,
                dynamicTypeSize: dynamicTypeSize
            )
        }
        state.triggerHoverChanged(id: id, topic: topic, hovering: hovering)
        syncPresentationAndTimer()
    }

    /// Processes click/keyboard activation from a `MetricHelpBadge` trigger.
    func triggerClicked(
        id: UUID,
        topic: MetricHelpTopic,
        tint: Color,
        anchor: MetricHelpAnchorBox,
        locale: Locale,
        dynamicTypeSize: DynamicTypeSize
    ) {
        activeContext = PresentationContext(
            topic: topic,
            tint: tint,
            anchor: anchor,
            locale: locale,
            dynamicTypeSize: dynamicTypeSize
        )
        state.triggerClicked(id: id, topic: topic)
        syncPresentationAndTimer()
    }

    /// Processes hover enter/exit events from the floating help card itself.
    func popoverHoverChanged(hovering: Bool) {
        state.popoverHoverChanged(hovering: hovering)
        syncPresentationAndTimer()
    }

    /// Cleans up active presentation when a trigger badge disappears (e.g. tab switch or section collapse).
    func badgeDisappeared(id: UUID) {
        state.badgeDisappeared(id: id)
        syncPresentationAndTimer()
    }

    /// Dismisses hover-open or pending-hover help when a scroll gesture occurs.
    func scrollOccurred() {
        state.scrollOccurred()
        syncPresentationAndTimer()
    }

    /// Dismisses the currently open floating help card if presented.
    /// Returns `true` when an open help card was dismissed (allowing `StatusBarPanel` `Esc` to close only the help card first).
    @discardableResult
    func dismissIfPresented() -> Bool {
        let wasPresented = state.isPresented || panel?.isVisible == true
        guard wasPresented else { return false }
        dismiss()
        return true
    }

    /// Unconditionally cancels pending timers, removes local event monitors, and closes the floating help panel.
    func dismiss() {
        cancelTransitionTask()
        state.dismiss()
        activeContext = nil
        presentedBadgeID = nil
        hidePanel()
    }

    /// Synchronizes the visible floating panel, published active badge ID, and pending timer task with `state`.
    private func syncPresentationAndTimer() {
        let nextPresentedID = state.isPresented ? state.activeID : nil
        if presentedBadgeID != nextPresentedID {
            presentedBadgeID = nextPresentedID
        }

        if state.isPresented, let activeID = state.activeID, let context = activeContext {
            let targetKey = DisplayedPresentationKey(badgeID: activeID, topic: context.topic)
            if displayedKey != targetKey || panel?.isVisible != true {
                presentPanel(with: context, key: targetKey)
            }
        } else {
            hidePanel()
            if state.activeID == nil {
                activeContext = nil
            }
        }

        schedulePendingTransition()
    }

    /// Schedules or cancels the delayed show/hide task derived from `state.pendingTransition`.
    private func schedulePendingTransition() {
        cancelTransitionTask()
        let transition = state.pendingTransition
        guard transition != .none else { return }

        let delay: Duration
        switch transition {
        case .none:
            return
        case .show:
            delay = MetricHelpPopoverTiming.showDelay
        case let .hide(_, hideDelay):
            delay = hideDelay
        }

        transitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            guard self.state.pendingTransition == transition else { return }
            self.state.commitPendingTransition()
            self.syncPresentationAndTimer()
        }
    }

    /// Cancels any queued show/hide delay task.
    private func cancelTransitionTask() {
        transitionTask?.cancel()
        transitionTask = nil
    }

    /// Lazily constructs, themes, sizes, positions, and orders front the non-key floating help panel.
    private func presentPanel(with context: PresentationContext, key: DisplayedPresentationKey) {
        guard let anchorWindow = context.anchor.anchorWindow,
              let anchorRect = context.anchor.screenRect else {
            return
        }

        let panel = ensurePanel()
        panel.level = NSWindow.Level(
            rawValue: max(anchorWindow.level.rawValue + 1, NSWindow.Level.popUpMenu.rawValue)
        )
        panel.appearance = anchorWindow.appearance ?? anchorWindow.effectiveAppearance

        let cardView = MetricHelpPopoverCard(topic: context.topic, tint: context.tint)
            .environment(\.locale, context.locale)
            .environment(\.dynamicTypeSize, context.dynamicTypeSize)
            .onHover { [weak self] hovering in
                self?.popoverHoverChanged(hovering: hovering)
            }

        let hostingView = NSHostingView(rootView: cardView)
        hostingView.appearance = panel.appearance
        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        let panelSize = NSSize(
            width: max(MetricHelpPopoverTiming.popoverWidth, ceil(fittingSize.width)),
            height: max(44, ceil(fittingSize.height))
        )

        let visibleFrame = (anchorWindow.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = Self.panelOrigin(
            forAnchor: anchorRect,
            panelSize: panelSize,
            visibleFrame: visibleFrame
        )

        panel.contentView = hostingView
        panel.setFrame(NSRect(origin: origin, size: panelSize), display: true)
        panel.orderFront(nil)
        panel.invalidateShadow()
        displayedKey = key
        installMonitorsIfNeeded()
    }

    /// Hides the floating help panel and tears down local event monitors immediately.
    private func hidePanel() {
        removeMonitors()
        displayedKey = nil
        panel?.orderOut(nil)
    }

    /// Returns the single reusable `NonActivatingHelpPanel`, creating it on first presentation.
    private func ensurePanel() -> NonActivatingHelpPanel {
        if let panel { return panel }
        let created = NonActivatingHelpPanel(
            contentRect: NSRect(x: 0, y: 0, width: MetricHelpPopoverTiming.popoverWidth, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.hasShadow = true
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.ignoresMouseEvents = false
        self.panel = created
        return created
    }

    /// Installs local scroll-wheel and click-away monitors while the floating help panel is visible.
    private func installMonitorsIfNeeded() {
        if scrollMonitor == nil {
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.scrollOccurred()
                }
                return event
            }
        }
        if clickMonitor == nil {
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleLocalMouseDown()
                }
                return event
            }
        }
    }

    /// Dismisses an open floating help card when a local click lands outside both the floating card and its trigger badge.
    private func handleLocalMouseDown() {
        guard state.isPresented else { return }
        let pointer = NSEvent.mouseLocation
        if let panel, panel.isVisible, panel.frame.contains(pointer) {
            return
        }
        if let anchorRect = activeContext?.anchor.screenRect, anchorRect.contains(pointer) {
            return
        }
        dismiss()
    }

    /// Removes active local event monitors when the floating help panel is hidden.
    private func removeMonitors() {
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }
}

/// Compact `?` help badge that reveals a structured "What it is" + "Why it matters" floating help card on hover or click.
struct MetricHelpBadge: View {
    let topic: MetricHelpTopic
    var tint: Color? = nil

    @ScaledMetric(relativeTo: .caption2) private var badgeSize: CGFloat = 15
    @ObservedObject private var coordinator = MetricHelpCoordinator.shared
    @State private var badgeID = UUID()
    @State private var anchorBox = MetricHelpAnchorBox()
    @State private var isTriggerHovered = false
    @FocusState private var isFocused: Bool
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Resolved accent color preferring caller override and falling back to `topic.defaultTint`.
    private var resolvedTint: Color {
        tint ?? topic.defaultTint
    }

    /// Whether this badge is currently hovered or backing the active floating help card.
    private var isActive: Bool {
        isTriggerHovered || coordinator.presentedBadgeID == badgeID
    }

    /// VoiceOver label formatted as `"About <title>"` (or localized equivalent), always matching the help card heading.
    var accessibilityLabelText: String {
        String(format: NSLocalizedString("About %@", comment: ""), topic.localizedTitle)
    }

    var body: some View {
        Button {
            coordinator.triggerClicked(
                id: badgeID,
                topic: topic,
                tint: resolvedTint,
                anchor: anchorBox,
                locale: locale,
                dynamicTypeSize: dynamicTypeSize
            )
        } label: {
            ZStack {
                Circle()
                    .fill(isActive ? Theme.hoverFill : Color.clear)
                Image(systemName: "questionmark.circle")
                    .font(Theme.Font.micro)
                    .foregroundStyle(isActive ? resolvedTint : Theme.mutedInk)
            }
            .frame(width: badgeSize, height: badgeSize)
            .v2InteractiveSurface()
            .background {
                MetricHelpAnchorReader(box: anchorBox)
            }
            .overlay {
                if isFocused {
                    Circle()
                        .strokeBorder(Theme.focusRingColor(isSelected: isActive), lineWidth: 1.5)
                }
            }
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { hovering in
            isTriggerHovered = hovering
            coordinator.triggerHoverChanged(
                id: badgeID,
                topic: topic,
                tint: resolvedTint,
                hovering: hovering,
                anchor: anchorBox,
                locale: locale,
                dynamicTypeSize: dynamicTypeSize
            )
        }
        .onDisappear {
            isTriggerHovered = false
            coordinator.badgeDisappeared(id: badgeID)
        }
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint(topic.accessibilityHintText)
    }
}

/// Structured floating help card presenting a topic's title, plain-language definition, and practical significance
/// with native Light/Dark card chrome matching `V2Card`.
private struct MetricHelpPopoverCard: View {
    let topic: MetricHelpTopic
    let tint: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            Text(LocalizedStringKey(topic.titleKey))
                .font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 2) {
                Text("What it is")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                Text(LocalizedStringKey(topic.whatItIsKey))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().overlay(Theme.divider)

            VStack(alignment: .leading, spacing: 2) {
                Text("Why it matters")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(tint)
                Text(LocalizedStringKey(topic.whyItMattersKey))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(width: MetricHelpPopoverTiming.popoverWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            ZStack {
                shape.fill(Color(nsColor: Theme.panelBackground))
                shape.fill(Theme.cardFill)
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: [Theme.cardTopHighlight, .clear, .clear],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.75
            )
        }
        .overlay {
            shape.strokeBorder(Theme.cardHairline, lineWidth: 0.5)
        }
    }
}
