import SwiftUI

/// Centralized registry of technical metric explanations shown by hover/click `?` popovers across detail panels.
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

    /// Localization key for the popover heading.
    var titleKey: String { "metricHelp.\(rawValue).title" }

    /// Localization key for the plain-language "What it is" explanation.
    var whatItIsKey: String { "metricHelp.\(rawValue).what" }

    /// Localization key for the practical "Why it matters" takeaway.
    var whyItMattersKey: String { "metricHelp.\(rawValue).why" }

    /// Localized title displayed at the top of the help popover and in VoiceOver labels.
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

/// Hover dwell and dismissal grace delays for `MetricHelpBadge` popovers.
private enum MetricHelpPopoverTiming {
    static let showDelay: Duration = .milliseconds(160)
    static let triggerExitHideDelay: Duration = .milliseconds(140)
    static let popoverExitHideDelay: Duration = .milliseconds(120)
    static let popoverWidth: CGFloat = 244
}

/// Compact `?` help badge that reveals a structured "What it is" + "Why it matters" popover on hover or click.
struct MetricHelpBadge: View {
    let topic: MetricHelpTopic
    var tint: Color = Theme.secondaryInk
    var accessibilityTitleOverride: String? = nil

    @State private var isTriggerHovered = false
    @State private var isPopoverHovered = false
    @State private var isPinnedByClick = false
    @State private var isPresented = false
    @State private var showTask: Task<Void, Never>?
    @State private var hideTask: Task<Void, Never>?
    @FocusState private var isFocused: Bool

    /// VoiceOver label formatted as `"About <title>"` (or localized equivalent).
    var accessibilityLabelText: String {
        let title = accessibilityTitleOverride ?? topic.localizedTitle
        return String(format: NSLocalizedString("About %@", comment: ""), title)
    }

    var body: some View {
        Button(action: togglePinnedPopover) {
            ZStack {
                Circle()
                    .fill(isTriggerHovered || isPresented ? Theme.hoverFill : Color.clear)
                Image(systemName: "questionmark.circle")
                    .font(Theme.Font.micro)
                    .foregroundStyle(isTriggerHovered || isPresented ? tint : Theme.mutedInk)
            }
            .frame(width: 15, height: 15)
            .v2InteractiveSurface()
            .overlay {
                if isFocused {
                    Circle()
                        .stroke(Theme.selection, lineWidth: 1.5)
                }
            }
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover(perform: handleTriggerHover)
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            MetricHelpPopoverCard(topic: topic, tint: tint)
                .onHover(perform: handlePopoverHover)
        }
        .onChange(of: isPresented) { _, presented in
            if !presented {
                isPinnedByClick = false
                isPopoverHovered = false
            }
        }
        .onDisappear {
            cancelPendingTasks()
            isTriggerHovered = false
            isPopoverHovered = false
            isPinnedByClick = false
            isPresented = false
        }
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint(topic.accessibilityHintText)
    }

    /// Toggles click-pinned presentation immediately so keyboard, VoiceOver, and trackpad tap users can inspect help reliably.
    private func togglePinnedPopover() {
        cancelPendingTasks()
        if isPinnedByClick && isPresented {
            isPinnedByClick = false
            isPresented = false
        } else {
            isPinnedByClick = true
            isPresented = true
        }
    }

    /// Schedules delayed popover open on hover enter and delayed dismissal on hover exit unless pinned or hovering the popover.
    private func handleTriggerHover(_ hovering: Bool) {
        isTriggerHovered = hovering
        if hovering {
            hideTask?.cancel()
            hideTask = nil
            guard !isPresented else { return }
            showTask?.cancel()
            showTask = Task { @MainActor in
                try? await Task.sleep(for: MetricHelpPopoverTiming.showDelay)
                guard !Task.isCancelled, isTriggerHovered else { return }
                isPresented = true
            }
        } else {
            showTask?.cancel()
            showTask = nil
            guard !isPopoverHovered, !isPinnedByClick else { return }
            scheduleHide(after: MetricHelpPopoverTiming.triggerExitHideDelay)
        }
    }

    /// Keeps the popover alive while the pointer rests over the card and dismisses shortly after leaving both surfaces.
    private func handlePopoverHover(_ hovering: Bool) {
        isPopoverHovered = hovering
        if hovering {
            hideTask?.cancel()
            hideTask = nil
        } else {
            guard !isTriggerHovered, !isPinnedByClick else { return }
            scheduleHide(after: MetricHelpPopoverTiming.popoverExitHideDelay)
        }
    }

    /// Schedules popover dismissal after a brief grace window so pointer movement between trigger and card does not flicker.
    private func scheduleHide(after delay: Duration) {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, !isTriggerHovered, !isPopoverHovered, !isPinnedByClick else {
                return
            }
            isPresented = false
        }
    }

    /// Cancels any queued hover open or dismissal tasks.
    private func cancelPendingTasks() {
        showTask?.cancel()
        showTask = nil
        hideTask?.cancel()
        hideTask = nil
    }
}

/// Structured popover card presenting a topic's title, plain-language definition, and practical significance.
private struct MetricHelpPopoverCard: View {
    let topic: MetricHelpTopic
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(topic.localizedTitle)
                .font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 2) {
                Text("What it is")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                Text(topic.localizedWhatItIs)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().overlay(Theme.divider)

            VStack(alignment: .leading, spacing: 2) {
                Text("Why it matters")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(tint)
                Text(topic.localizedWhyItMatters)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(width: MetricHelpPopoverTiming.popoverWidth, alignment: .leading)
    }
}
