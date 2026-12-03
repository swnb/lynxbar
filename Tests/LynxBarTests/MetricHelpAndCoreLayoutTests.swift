import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

/// Verifies centralized `MetricHelpTopic` bilingual coverage, `MetricHelpPopoverState` transitions,
/// `MetricHelpCoordinator` non-key placement & Esc layering, `MetricHelpBadge` rendering/accessibility,
/// and Plan A CPU clustered core layout geometry.
@MainActor
final class MetricHelpAndCoreLayoutTests: XCTestCase {
    private static let requiredPopoverUIKeys = [
        "What it is",
        "Why it matters",
        "About %@",
    ]

    /// Verifies that every `MetricHelpTopic` case and floating card heading has non-empty, duplicate-free,
    /// language-appropriate strings in both English and Simplified Chinese `Localizable.strings` files.
    func testAllMetricHelpTopicsHaveCompleteBilingualLocalizations() throws {
        let resourcesDir = E2ERepoInspector.repoRootURL()
            .appendingPathComponent("Sources/LynxBar/Resources")

        let enURL = resourcesDir.appendingPathComponent("en.lproj/Localizable.strings")
        let zhURL = resourcesDir.appendingPathComponent("zh-Hans.lproj/Localizable.strings")

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: enURL.path),
            "Expected English localization file at \(enURL.path)"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: zhURL.path),
            "Expected Simplified Chinese localization file at \(zhURL.path)"
        )

        let enParsed = try E2ERepoInspector.parseLocalizableStrings(at: enURL)
        let zhParsed = try E2ERepoInspector.parseLocalizableStrings(at: zhURL)

        XCTAssertTrue(
            enParsed.duplicates.isEmpty,
            "Duplicate keys in en.lproj/Localizable.strings: \(enParsed.duplicates)"
        )
        XCTAssertTrue(
            zhParsed.duplicates.isEmpty,
            "Duplicate keys in zh-Hans.lproj/Localizable.strings: \(zhParsed.duplicates)"
        )
        XCTAssertGreaterThanOrEqual(enParsed.entries.count, 100, "English strings dictionary unexpectedly small")
        XCTAssertGreaterThanOrEqual(zhParsed.entries.count, 100, "Chinese strings dictionary unexpectedly small")
        XCTAssertFalse(MetricHelpTopic.allCases.isEmpty)

        for key in Self.requiredPopoverUIKeys {
            let enValue = try XCTUnwrap(enParsed.entries[key], "Missing English key: \(key)")
            let zhValue = try XCTUnwrap(zhParsed.entries[key], "Missing Chinese key: \(key)")
            XCTAssertFalse(enValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(zhValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(containsCJK(enValue), "Unexpected CJK in English value for \(key): \(enValue)")
            XCTAssertTrue(containsCJK(zhValue), "Expected Chinese characters in zh-Hans value for \(key): \(zhValue)")
        }

        for topic in MetricHelpTopic.allCases {
            for key in [topic.titleKey, topic.whatItIsKey, topic.whyItMattersKey] {
                let enValue = try XCTUnwrap(enParsed.entries[key], "Missing English MetricHelp key: \(key)")
                let zhValue = try XCTUnwrap(zhParsed.entries[key], "Missing Chinese MetricHelp key: \(key)")
                XCTAssertFalse(
                    enValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "Empty English value for \(key)"
                )
                XCTAssertFalse(
                    zhValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "Empty Chinese value for \(key)"
                )
                XCTAssertFalse(
                    containsCJK(enValue),
                    "English MetricHelp value should not contain CJK (\(key)): \(enValue)"
                )
                XCTAssertTrue(
                    containsCJK(zhValue),
                    "Chinese MetricHelp value should contain Chinese characters (\(key)): \(zhValue)"
                )
            }
        }
    }

    /// Verifies `MetricHelpBadge` exposes resolved localized title/hint metadata matching the topic heading
    /// and hosts cleanly inside a compact control frame.
    func testMetricHelpBadgeProvidesAccessibilityMetadataAndHostsCleanly() {
        let badge = MetricHelpBadge(topic: .memoryPressure)
        XCTAssertFalse(badge.accessibilityLabelText.isEmpty)
        XCTAssertTrue(badge.accessibilityLabelText.contains(badge.topic.localizedTitle))
        XCTAssertFalse(badge.topic.localizedTitle.isEmpty)
        XCTAssertNotEqual(badge.topic.localizedTitle, badge.topic.titleKey)
        XCTAssertNotEqual(badge.topic.localizedWhatItIs, badge.topic.whatItIsKey)
        XCTAssertNotEqual(badge.topic.localizedWhyItMatters, badge.topic.whyItMattersKey)
        XCTAssertTrue(badge.topic.accessibilityHintText.contains(badge.topic.localizedWhatItIs))
        XCTAssertTrue(badge.topic.accessibilityHintText.contains(badge.topic.localizedWhyItMatters))

        let host = NSHostingView(rootView: badge)
        host.frame = NSRect(x: 0, y: 0, width: 20, height: 20)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.width, 20)
        XCTAssertEqual(host.bounds.height, 20)
    }

    /// Verifies Chinese localization uses "核心负载" (core load) instead of the ambiguous "核心数" (core count)
    /// and aligns MetricHelp terminology with live panel labels.
    func testChineseLocalizationUsesCoreLoadAndAlignedTerminology() throws {
        let zhURL = E2ERepoInspector.repoRootURL()
            .appendingPathComponent("Sources/LynxBar/Resources/zh-Hans.lproj/Localizable.strings")
        let zhEntries = try E2ERepoInspector.parseLocalizableStrings(at: zhURL).entries

        XCTAssertEqual(zhEntries["Cores"], "核心负载")
        XCTAssertEqual(zhEntries["metricHelp.memoryWired.title"], "有线内存（Wired）")
        XCTAssertTrue(try XCTUnwrap(zhEntries["metricHelp.processPIDs.what"]).contains("按应用"))
        XCTAssertTrue(try XCTUnwrap(zhEntries["metricHelp.processPIDs.what"]).contains("按进程"))
        XCTAssertTrue(try XCTUnwrap(zhEntries["metricHelp.thermalState.what"]).contains("正常、偏热、较热、临界"))
    }

    // MARK: - MetricHelpPopoverState State Machine Tests

    /// Verifies hover dwell opens the card, trigger->popover handoff keeps it open, and exit grace dismisses it cleanly.
    func testPopoverStateHoverOpenHandoffAndExitGrace() {
        var state = MetricHelpPopoverState()
        let id = UUID()

        state.triggerHoverChanged(id: id, topic: .cpuLoadAverage, hovering: true)
        XCTAssertEqual(state.phase, .closed)
        XCTAssertFalse(state.isPresented)
        XCTAssertEqual(state.pendingTransition, .show(id))

        state.commitPendingTransition()
        XCTAssertEqual(state.phase, .hoverOpen)
        XCTAssertTrue(state.isPresented)
        XCTAssertEqual(state.pendingTransition, .none)

        // Leaving trigger starts trigger-exit grace window.
        state.triggerHoverChanged(id: id, topic: .cpuLoadAverage, hovering: false)
        XCTAssertEqual(state.phase, .hoverOpen)
        XCTAssertEqual(state.pendingTransition, .hide(id, MetricHelpPopoverTiming.triggerExitHideDelay))

        // Entering the floating card before grace expires cancels hide and keeps card alive.
        state.popoverHoverChanged(hovering: true)
        XCTAssertEqual(state.phase, .hoverOpen)
        XCTAssertTrue(state.isPresented)
        XCTAssertEqual(state.pendingTransition, .none)

        // Leaving the floating card starts popover-exit grace window and closes on commit.
        state.popoverHoverChanged(hovering: false)
        XCTAssertEqual(state.pendingTransition, .hide(id, MetricHelpPopoverTiming.popoverExitHideDelay))

        state.commitPendingTransition()
        XCTAssertEqual(state.phase, .closed)
        XCTAssertFalse(state.isPresented)
        XCTAssertNil(state.activeID)
        XCTAssertEqual(state.pendingTransition, .none)
    }

    /// Verifies click-to-pin and click-to-unpin enter `.hoverSuppressed` without bounce-back until pointer exit.
    func testPopoverStateClickToPinAndUnpinSuppressesHoverBounceUntilPointerExit() {
        var state = MetricHelpPopoverState()
        let id = UUID()

        // Hover then click -> immediately pinned.
        state.triggerHoverChanged(id: id, topic: .memoryPressure, hovering: true)
        state.triggerClicked(id: id, topic: .memoryPressure)
        XCTAssertEqual(state.phase, .pinned)
        XCTAssertTrue(state.isPresented)
        XCTAssertEqual(state.pendingTransition, .none)

        // Clicking again while open closes immediately and suppresses hover re-open.
        state.triggerClicked(id: id, topic: .memoryPressure)
        XCTAssertEqual(state.phase, .hoverSuppressed)
        XCTAssertFalse(state.isPresented)
        XCTAssertEqual(state.pendingTransition, .none)

        // Remaining hovered (or duplicate hover true) must NOT re-open while suppressed.
        state.triggerHoverChanged(id: id, topic: .memoryPressure, hovering: true)
        XCTAssertEqual(state.phase, .hoverSuppressed)
        XCTAssertEqual(state.pendingTransition, .none)

        // Clicking while suppressed explicitly re-pins immediately.
        state.triggerClicked(id: id, topic: .memoryPressure)
        XCTAssertEqual(state.phase, .pinned)
        XCTAssertTrue(state.isPresented)

        // Click to suppress again, then move pointer away -> suppression clears to `.closed`.
        state.triggerClicked(id: id, topic: .memoryPressure)
        XCTAssertEqual(state.phase, .hoverSuppressed)
        state.triggerHoverChanged(id: id, topic: .memoryPressure, hovering: false)
        XCTAssertEqual(state.phase, .closed)
        XCTAssertNil(state.activeID)

        // Hovering again after pointer exit opens normally.
        state.triggerHoverChanged(id: id, topic: .memoryPressure, hovering: true)
        XCTAssertEqual(state.pendingTransition, .show(id))
        state.commitPendingTransition()
        XCTAssertEqual(state.phase, .hoverOpen)

        // Clicking a hover-open trigger also suppresses hover bounce cleanly.
        state.triggerClicked(id: id, topic: .memoryPressure)
        XCTAssertEqual(state.phase, .hoverSuppressed)
        XCTAssertFalse(state.isPresented)
        XCTAssertEqual(state.pendingTransition, .none)
    }

    /// Verifies single-popover exclusivity across multiple badges and ignores stale exit callbacks from previous badges.
    func testPopoverStateEnforcesSinglePopoverExclusivity() {
        var state = MetricHelpPopoverState()
        let badgeA = UUID()
        let badgeB = UUID()

        state.triggerHoverChanged(id: badgeA, topic: .networkPublicIP, hovering: true)
        state.commitPendingTransition()
        XCTAssertEqual(state.activeID, badgeA)
        XCTAssertEqual(state.topic, .networkPublicIP)
        XCTAssertEqual(state.phase, .hoverOpen)

        // Hovering badge B replaces badge A immediately and schedules dwell for B.
        state.triggerHoverChanged(id: badgeB, topic: .networkPrivateIP, hovering: true)
        XCTAssertEqual(state.activeID, badgeB)
        XCTAssertEqual(state.topic, .networkPrivateIP)
        XCTAssertEqual(state.phase, .closed)
        XCTAssertEqual(state.pendingTransition, .show(badgeB))

        // Stale hover-exit from badge A must not cancel or corrupt badge B.
        state.triggerHoverChanged(id: badgeA, topic: .networkPublicIP, hovering: false)
        XCTAssertEqual(state.activeID, badgeB)
        XCTAssertEqual(state.pendingTransition, .show(badgeB))

        state.commitPendingTransition()
        XCTAssertEqual(state.phase, .hoverOpen)
        XCTAssertEqual(state.activeID, badgeB)

        // Clicking badge A immediately replaces badge B as pinned.
        state.triggerClicked(id: badgeA, topic: .networkPublicIP)
        XCTAssertEqual(state.activeID, badgeA)
        XCTAssertEqual(state.topic, .networkPublicIP)
        XCTAssertEqual(state.phase, .pinned)
    }

    /// Verifies `scrollOccurred()` immediately dismisses hover-open or pending-hover help while leaving pinned help untouched.
    func testPopoverStateScrollDismissesHoverWithoutDisturbingPinned() {
        var state = MetricHelpPopoverState()
        let id = UUID()

        // Pending show cancelled cleanly on scroll.
        state.triggerHoverChanged(id: id, topic: .diskIOPS, hovering: true)
        XCTAssertEqual(state.pendingTransition, .show(id))
        state.scrollOccurred()
        XCTAssertEqual(state.phase, .closed)
        XCTAssertNil(state.activeID)
        XCTAssertFalse(state.isTriggerHovered)
        XCTAssertEqual(state.pendingTransition, .none)

        // Hover-open dismissed immediately on scroll with no stale hover state.
        state.triggerHoverChanged(id: id, topic: .diskIOPS, hovering: true)
        state.commitPendingTransition()
        XCTAssertEqual(state.phase, .hoverOpen)
        state.scrollOccurred()
        XCTAssertEqual(state.phase, .closed)
        XCTAssertNil(state.activeID)
        XCTAssertFalse(state.isTriggerHovered)
        XCTAssertFalse(state.isPopoverHovered)

        // Pinned panel stays open across scroll events.
        state.triggerClicked(id: id, topic: .diskIOPS)
        XCTAssertEqual(state.phase, .pinned)
        state.scrollOccurred()
        XCTAssertEqual(state.phase, .pinned)
        XCTAssertTrue(state.isPresented)
        XCTAssertEqual(state.activeID, id)
    }

    // MARK: - MetricHelpCoordinator Placement & Esc Contract Tests

    /// Verifies floating panel origin defaults ABOVE the trigger anchor, flips BELOW near the top edge,
    /// and clamps horizontally within the visible screen frame.
    func testCoordinatorPanelOriginPlacementAndClamping() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let panelSize = NSSize(width: 244, height: 140)
        let gap = MetricHelpPopoverTiming.anchorVerticalGap
        let margin = MetricHelpPopoverTiming.screenEdgeMargin

        // Centered anchor with plenty of top headroom -> places ABOVE trigger.
        let middleAnchor = NSRect(x: 600, y: 400, width: 15, height: 15)
        let aboveOrigin = MetricHelpCoordinator.panelOrigin(
            forAnchor: middleAnchor,
            panelSize: panelSize,
            visibleFrame: screen
        )
        XCTAssertEqual(aboveOrigin.x, middleAnchor.midX - panelSize.width / 2, accuracy: 0.01)
        XCTAssertEqual(aboveOrigin.y, middleAnchor.maxY + gap, accuracy: 0.01)

        // Near top edge where above placement would clip -> flips BELOW trigger.
        let topAnchor = NSRect(x: 600, y: 820, width: 15, height: 15)
        let belowOrigin = MetricHelpCoordinator.panelOrigin(
            forAnchor: topAnchor,
            panelSize: panelSize,
            visibleFrame: screen
        )
        XCTAssertEqual(belowOrigin.x, topAnchor.midX - panelSize.width / 2, accuracy: 0.01)
        XCTAssertEqual(belowOrigin.y, topAnchor.minY - panelSize.height - gap, accuracy: 0.01)

        // Near left screen edge -> clamps to visibleFrame.minX + margin.
        let leftAnchor = NSRect(x: 20, y: 400, width: 15, height: 15)
        let leftOrigin = MetricHelpCoordinator.panelOrigin(
            forAnchor: leftAnchor,
            panelSize: panelSize,
            visibleFrame: screen
        )
        XCTAssertEqual(leftOrigin.x, screen.minX + margin, accuracy: 0.01)
        XCTAssertEqual(leftOrigin.y, leftAnchor.maxY + gap, accuracy: 0.01)

        // Near right screen edge -> clamps to visibleFrame.maxX - panelSize.width - margin.
        let rightAnchor = NSRect(x: 1410, y: 400, width: 15, height: 15)
        let rightOrigin = MetricHelpCoordinator.panelOrigin(
            forAnchor: rightAnchor,
            panelSize: panelSize,
            visibleFrame: screen
        )
        XCTAssertEqual(rightOrigin.x, screen.maxX - panelSize.width - margin, accuracy: 0.01)
        XCTAssertEqual(rightOrigin.y, rightAnchor.maxY + gap, accuracy: 0.01)
    }

    /// Verifies `dismissIfPresented()` reports `false` when closed and `true` when closing an active help card,
    /// and proves `PanelHost` `Esc` closes only the floating help card first before closing the main panel.
    func testCoordinatorDismissIfPresentedAndPanelHostEscapeLayering() {
        let coordinator = MetricHelpCoordinator.shared
        coordinator.dismiss()
        defer { coordinator.dismiss() }

        XCTAssertFalse(coordinator.dismissIfPresented())

        let demandCoordinator = MonitoringDemandCoordinator()
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }
        let host = PanelHost(statusItem: statusItem, demandCoordinator: demandCoordinator) { _ in
            NSViewController()
        }
        defer { host.close() }

        host.toggle()
        XCTAssertTrue(host.isVisible)

        let badgeID = UUID()
        coordinator.triggerClicked(
            id: badgeID,
            topic: .cpuLoadAverage,
            tint: Theme.cpu,
            anchor: MetricHelpAnchorBox(),
            locale: Locale(identifier: "en"),
            dynamicTypeSize: .medium
        )
        XCTAssertEqual(coordinator.presentedBadgeID, badgeID)

        // First Escape dismisses ONLY the open help card; PanelHost remains visible.
        host.handleEscapeKey()
        XCTAssertNil(coordinator.presentedBadgeID)
        XCTAssertTrue(host.isVisible)
        XCTAssertFalse(coordinator.dismissIfPresented())

        // Second Escape closes PanelHost cleanly.
        host.handleEscapeKey()
        XCTAssertFalse(host.isVisible)
    }

    // MARK: - ClusteredCoreLayout Matrix Tests

    /// Verifies Plan A `ClusteredCoreLayout.resolve` across symmetric, asymmetric, `>12` core, single-cluster,
    /// custom width, and enlarged Dynamic Type header-width matrices.
    func testClusteredCoreLayoutMatrixAcrossTopologiesWidthsAndDynamicType() {
        struct LayoutCase {
            let performance: Int
            let efficiency: Int
            let availableWidth: CGFloat
            let minimumHeaderWidth: CGFloat
            let expected: CoreClusterArrangement
            let label: String
        }

        let baseline = CoreGaugeLayout.baselineContentWidth
        let defaultHeader = CoreGaugeLayout.minimumClusterHeaderWidth

        let cases: [LayoutCase] = [
            // Symmetric & balanced Apple Silicon <= 12 cores (4pt spacing, max 24pt divider)
            LayoutCase(
                performance: 4, efficiency: 4, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .sideBySide(itemSpacing: 4, dividerSlotWidth: 24, performanceSpan: 124, efficiencySpan: 124),
                label: "4P+4E"
            ),
            LayoutCase(
                performance: 6, efficiency: 4, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .sideBySide(itemSpacing: 4, dividerSlotWidth: 24, performanceSpan: 188, efficiencySpan: 124),
                label: "6P+4E"
            ),
            LayoutCase(
                performance: 5, efficiency: 6, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .sideBySide(itemSpacing: 4, dividerSlotWidth: 24, performanceSpan: 156, efficiencySpan: 188),
                label: "5P+6E"
            ),
            // 12-core tight fits -> compact 3pt spacing, exact 384pt flush fit
            LayoutCase(
                performance: 6, efficiency: 6, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .sideBySide(itemSpacing: 3, dividerSlotWidth: 18, performanceSpan: 183, efficiencySpan: 183),
                label: "6P+6E"
            ),
            LayoutCase(
                performance: 8, efficiency: 4, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .sideBySide(itemSpacing: 3, dividerSlotWidth: 18, performanceSpan: 245, efficiencySpan: 121),
                label: "8P+4E"
            ),
            // Asymmetric 9P+3E: 9P@3pt=276, 3E=max(90,108)=108 -> 276+12+108=396 > 384 -> stacked
            LayoutCase(
                performance: 9, efficiency: 3, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 9, efficiencyColumns: 3, itemSpacing: 4),
                label: "9P+3E header-safe fallback"
            ),
            // Asymmetric 2P+10E & 10P+2E -> header minimum width forces safe stacked fallback
            LayoutCase(
                performance: 2, efficiency: 10, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 2, efficiencyColumns: 10, itemSpacing: 4),
                label: "2P+10E header-safe fallback"
            ),
            LayoutCase(
                performance: 10, efficiency: 2, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 10, efficiencyColumns: 2, itemSpacing: 4),
                label: "10P+2E header-safe fallback"
            ),
            // >12 core configurations: stacked grids capped at 12 columns per row
            LayoutCase(
                performance: 10, efficiency: 4, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 10, efficiencyColumns: 4, itemSpacing: 4),
                label: "10P+4E"
            ),
            LayoutCase(
                performance: 12, efficiency: 4, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 12, efficiencyColumns: 4, itemSpacing: 4),
                label: "12P+4E"
            ),
            LayoutCase(
                performance: 16, efficiency: 8, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 12, efficiencyColumns: 8, itemSpacing: 4),
                label: "16P+8E"
            ),
            LayoutCase(
                performance: 24, efficiency: 8, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 12, efficiencyColumns: 8, itemSpacing: 4),
                label: "24P+8E"
            ),
            // Single-cluster & empty edge cases
            LayoutCase(
                performance: 0, efficiency: 8, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 0, efficiencyColumns: 8, itemSpacing: 4),
                label: "0P+8E"
            ),
            LayoutCase(
                performance: 8, efficiency: 0, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 8, efficiencyColumns: 0, itemSpacing: 4),
                label: "8P+0E"
            ),
            LayoutCase(
                performance: 0, efficiency: 0, availableWidth: baseline, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 0, efficiencyColumns: 0, itemSpacing: 4),
                label: "0P+0E"
            ),
            // Custom narrower availableWidth forces stacked fallback
            LayoutCase(
                performance: 4, efficiency: 4, availableWidth: 250, minimumHeaderWidth: defaultHeader,
                expected: .stackedGrid(performanceColumns: 4, efficiencyColumns: 4, itemSpacing: 4),
                label: "4P+4E narrow availableWidth=250"
            ),
            // Enlarged Dynamic Type minimumHeaderWidth forces stacked fallback before headers truncate
            LayoutCase(
                performance: 4, efficiency: 4, availableWidth: baseline, minimumHeaderWidth: 190,
                expected: .stackedGrid(performanceColumns: 4, efficiencyColumns: 4, itemSpacing: 4),
                label: "4P+4E enlarged Dynamic Type header=190"
            ),
        ]

        for testCase in cases {
            let resolved = ClusteredCoreLayout.resolve(
                performanceCount: testCase.performance,
                efficiencyCount: testCase.efficiency,
                availableWidth: testCase.availableWidth,
                minimumHeaderWidth: testCase.minimumHeaderWidth
            )
            XCTAssertEqual(
                resolved.arrangement,
                testCase.expected,
                "Unexpected arrangement for \(testCase.label)"
            )
            XCTAssertLessThanOrEqual(
                resolved.totalWidth,
                max(testCase.availableWidth, CoreGaugeLayout.rowWidth(itemCount: min(max(testCase.performance, testCase.efficiency), CoreGaugeLayout.maxGridColumns))),
                "Unexpected width for \(testCase.label)"
            )
            if testCase.availableWidth == baseline {
                XCTAssertLessThanOrEqual(
                    resolved.totalWidth,
                    baseline,
                    "Width exceeded 384pt baseline for \(testCase.label)"
                )
            }
        }
    }

    /// Verifies cluster-labeled `CoreUtilizationGauge` retains both cluster identity (`P1`) and logical core index (`7`)
    /// in accessibility labels and hover tooltips.
    func testClusterLabeledCoreGaugePreservesLogicalCoreIdentityInAccessibilityAndTooltip() {
        let gauge = CoreUtilizationGauge(coreIndex: 6, usage: 0.704, displayLabel: "P1")

        XCTAssertTrue(gauge.accessibilityLabelText.hasPrefix("P1 · "))
        XCTAssertTrue(gauge.accessibilityLabelText.hasSuffix("7"))
        XCTAssertEqual(gauge.accessibilityValueText, "70.4%")
        XCTAssertEqual(gauge.tooltipText, "\(gauge.accessibilityLabelText) · 70.4%")

        let host = NSHostingView(rootView: gauge)
        host.frame = NSRect(x: 0, y: 0, width: CoreGaugeLayout.itemWidth, height: 44)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.width, CoreGaugeLayout.itemWidth)
    }

    // MARK: - Wiring & Overview Guardrail Tests

    /// Verifies every `MetricHelpTopic` case is explicitly wired via a badge/helpTopic call site across detail modules,
    /// and both `OverviewView.swift` and `OverviewAIQuotaRow.swift` stay uncluttered without `?` badges.
    func testEveryMetricHelpTopicIsExplicitlyWiredAndOverviewStaysUncluttered() throws {
        let repoRoot = E2ERepoInspector.repoRootURL()
        let overviewPaths = [
            "Sources/LynxBar/Modules/Dashboard/OverviewView.swift",
            "Sources/LynxBar/Modules/AIUsage/OverviewAIQuotaRow.swift",
        ]

        for relativePath in overviewPaths {
            let fileURL = repoRoot.appendingPathComponent(relativePath)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Missing \(relativePath)")
            let contents = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertFalse(
                contents.contains("MetricHelpBadge")
                    || contents.contains("helpTopic:")
                    || contents.contains("iopsHelpTopic:"),
                "\(relativePath) must stay uncluttered without MetricHelp '?' badges"
            )
        }

        let moduleFiles = try E2ERepoInspector.swiftSourceFiles(under: "Sources/LynxBar/Modules")
        XCTAssertGreaterThanOrEqual(moduleFiles.count, 15, "Unexpectedly few module Swift files scanned")

        let combinedModulesSource = try moduleFiles
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")

        var unreferenced: [String] = []
        for topic in MetricHelpTopic.allCases {
            let escaped = NSRegularExpression.escapedPattern(for: topic.rawValue)
            let pattern = #"(?:MetricHelpBadge\(\s*topic:\s*\.|(?:iopsH|h)elpTopic:\s*\.|MetricHelpTopic\.)"# + escaped + #"\b"#
            let regex = try NSRegularExpression(pattern: pattern)
            let range = NSRange(combinedModulesSource.startIndex..<combinedModulesSource.endIndex, in: combinedModulesSource)
            if regex.firstMatch(in: combinedModulesSource, range: range) == nil {
                unreferenced.append(topic.rawValue)
            }
        }
        XCTAssertTrue(
            unreferenced.isEmpty,
            "MetricHelpTopic cases without explicit UI wiring: \(unreferenced.joined(separator: ", "))"
        )
    }

    /// Regression lock: verifies idle `MetricHelpBadge` renders its `?` glyph with readable sRGB luminance contrast
    /// against `Theme.surface` in both Light (`.aqua`) and Dark (`.darkAqua`) appearances without washing out to pure white.
    func testMetricHelpBadgeRenderedColorInLightAndDarkAppearances() throws {
        func maxSurfaceContrast(appearance: NSAppearance.Name) throws -> (maxContrast: Double, peakLuminance: Double) {
            let badge = MetricHelpBadge(topic: .cpuLoadAverage)
                .frame(width: 24, height: 24)
                .background(Theme.surface)
            let host = NSHostingView(rootView: badge)
            host.appearance = NSAppearance(named: appearance)
            // Position offscreen so tests never flash visible windows on the desktop while still allowing AppKit appearance resolution.
            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 24, height: 24),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: appearance)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.orderOut(nil); window.close() }
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)

            let surfaceColor = Theme.nsSurface.resolved(for: appearance)
            var maxContrast = 1.0
            var peakLuminance = 0.0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    maxContrast = max(maxContrast, Theme.contrastRatio(pixel, surfaceColor))
                    let lum = 0.2126 * Double(pixel.redComponent)
                        + 0.7152 * Double(pixel.greenComponent)
                        + 0.0722 * Double(pixel.blueComponent)
                    peakLuminance = max(peakLuminance, lum)
                }
            }
            return (maxContrast, peakLuminance)
        }

        let light = try maxSurfaceContrast(appearance: .aqua)
        let dark = try maxSurfaceContrast(appearance: .darkAqua)

        XCTAssertGreaterThan(
            light.maxContrast,
            1.8,
            "MetricHelpBadge must draw a clearly visible muted '?' glyph on Light surface (got contrast=\(light.maxContrast))"
        )
        XCTAssertGreaterThan(
            dark.maxContrast,
            1.8,
            "MetricHelpBadge must draw a clearly visible muted '?' glyph on Dark surface (got contrast=\(dark.maxContrast))"
        )
        XCTAssertLessThan(
            dark.peakLuminance,
            0.85,
            "Idle MetricHelpBadge should use muted gray in Dark mode rather than washed-out pure white (got peakLuminance=\(dark.peakLuminance))"
        )
    }

    /// Returns `true` when `text` contains at least one CJK Unified Ideograph.
    private func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
        }
    }
}
