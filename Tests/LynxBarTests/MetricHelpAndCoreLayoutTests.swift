import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

/// Verifies centralized `MetricHelpTopic` bilingual coverage, `MetricHelpBadge` rendering/accessibility,
/// and Plan A CPU clustered core layout geometry.
@MainActor
final class MetricHelpAndCoreLayoutTests: XCTestCase {
    private static let requiredPopoverUIKeys = [
        "What it is",
        "Why it matters",
        "About %@",
    ]

    /// Verifies that every `MetricHelpTopic` case and popover heading has non-empty, language-appropriate strings
    /// in both English and Simplified Chinese `Localizable.strings` files.
    func testAllMetricHelpTopicsHaveCompleteBilingualLocalizations() throws {
        let resourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LynxBarTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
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

        let enDict = try loadStringsDictionary(from: enURL)
        let zhDict = try loadStringsDictionary(from: zhURL)

        XCTAssertGreaterThanOrEqual(enDict.count, 100, "English strings dictionary unexpectedly small")
        XCTAssertGreaterThanOrEqual(zhDict.count, 100, "Chinese strings dictionary unexpectedly small")
        XCTAssertEqual(MetricHelpTopic.allCases.count, 30)

        for key in Self.requiredPopoverUIKeys {
            let enValue = try XCTUnwrap(enDict[key], "Missing English key: \(key)")
            let zhValue = try XCTUnwrap(zhDict[key], "Missing Chinese key: \(key)")
            XCTAssertFalse(enValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(zhValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(containsCJK(enValue), "Unexpected CJK in English value for \(key): \(enValue)")
            XCTAssertTrue(containsCJK(zhValue), "Expected Chinese characters in zh-Hans value for \(key): \(zhValue)")
        }

        for topic in MetricHelpTopic.allCases {
            for key in [topic.titleKey, topic.whatItIsKey, topic.whyItMattersKey] {
                let enValue = try XCTUnwrap(enDict[key], "Missing English MetricHelp key: \(key)")
                let zhValue = try XCTUnwrap(zhDict[key], "Missing Chinese MetricHelp key: \(key)")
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

    /// Verifies `MetricHelpBadge` exposes resolved localized title/hint metadata and hosts cleanly inside a compact control frame.
    func testMetricHelpBadgeProvidesAccessibilityMetadataAndHostsCleanly() {
        let badge = MetricHelpBadge(topic: .memoryPressure, tint: Theme.memory)
        XCTAssertFalse(badge.accessibilityLabelText.isEmpty)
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

    /// Verifies Chinese localization uses "核心负载" (core load) instead of the ambiguous "核心数" (core count).
    func testChineseCoresSectionTitleReflectsCoreLoad() throws {
        let zhURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/LynxBar/Resources/zh-Hans.lproj/Localizable.strings")
        let zhDict = try loadStringsDictionary(from: zhURL)
        XCTAssertEqual(zhDict["Cores"], "核心负载")
    }

    /// Verifies Plan A `ClusteredCoreLayout.resolve` across Apple Silicon topologies (side-by-side <=12 cores,
    /// compact 3pt side-by-side for 6+6 / 8+4, header safety fallback for 10+2, and stacked grids for >12 or single-cluster).
    func testClusteredCoreLayoutResolvesSideBySideAndStackedTopologiesWithinBaselineWidth() {
        // 4P + 4E: fits side-by-side at default 4pt spacing with max 24pt divider slot
        let layout4x4 = ClusteredCoreLayout.resolve(performanceCount: 4, efficiencyCount: 4)
        XCTAssertEqual(layout4x4.arrangement, .sideBySide(itemSpacing: 4, dividerSlotWidth: 24))
        XCTAssertEqual(layout4x4.performanceColumns, 4)
        XCTAssertEqual(layout4x4.efficiencyColumns, 4)
        XCTAssertLessThanOrEqual(layout4x4.totalWidth(performanceCount: 4, efficiencyCount: 4), CoreGaugeLayout.baselineContentWidth)

        // 6P + 4E: fits side-by-side at default 4pt spacing
        let layout6x4 = ClusteredCoreLayout.resolve(performanceCount: 6, efficiencyCount: 4)
        XCTAssertEqual(layout6x4.arrangement, .sideBySide(itemSpacing: 4, dividerSlotWidth: 24))
        XCTAssertLessThanOrEqual(layout6x4.totalWidth(performanceCount: 6, efficiencyCount: 4), CoreGaugeLayout.baselineContentWidth)

        // 5P + 6E: fits side-by-side at default 4pt spacing
        let layout5x6 = ClusteredCoreLayout.resolve(performanceCount: 5, efficiencyCount: 6)
        XCTAssertEqual(layout5x6.arrangement, .sideBySide(itemSpacing: 4, dividerSlotWidth: 24))
        XCTAssertLessThanOrEqual(layout5x6.totalWidth(performanceCount: 5, efficiencyCount: 6), CoreGaugeLayout.baselineContentWidth)

        // 6P + 6E: tightens to 3pt spacing with 18pt divider slot, exact 384pt flush fit
        let layout6x6 = ClusteredCoreLayout.resolve(performanceCount: 6, efficiencyCount: 6)
        XCTAssertEqual(layout6x6.arrangement, .sideBySide(itemSpacing: 3, dividerSlotWidth: 18))
        XCTAssertEqual(layout6x6.totalWidth(performanceCount: 6, efficiencyCount: 6), 384)

        // 8P + 4E: tightens to 3pt spacing with 18pt divider slot, exact 384pt flush fit
        let layout8x4 = ClusteredCoreLayout.resolve(performanceCount: 8, efficiencyCount: 4)
        XCTAssertEqual(layout8x4.arrangement, .sideBySide(itemSpacing: 3, dividerSlotWidth: 18))
        XCTAssertEqual(layout8x4.totalWidth(performanceCount: 8, efficiencyCount: 4), 384)

        // 10P + 2E: E-core header minimum width (108pt) makes side-by-side exceed 384pt -> falls back safely to stacked grid
        let layout10x2 = ClusteredCoreLayout.resolve(performanceCount: 10, efficiencyCount: 2)
        XCTAssertEqual(layout10x2.arrangement, .stackedGrid(columns: 12, itemSpacing: 4))
        XCTAssertEqual(layout10x2.performanceColumns, 10)
        XCTAssertEqual(layout10x2.efficiencyColumns, 2)
        XCTAssertLessThanOrEqual(layout10x2.totalWidth(performanceCount: 10, efficiencyCount: 2), CoreGaugeLayout.baselineContentWidth)

        // >12 core configurations: stacked grids capped at 12 columns per row
        let stackedCases: [(p: Int, e: Int, expectedCols: Int, expectedPCols: Int, expectedECols: Int)] = [
            (10, 4, 10, 10, 4),
            (12, 4, 12, 12, 4),
            (16, 8, 12, 12, 8),
            (24, 8, 12, 12, 8),
            (0, 8, 8, 1, 8),
            (8, 0, 8, 8, 1),
            (0, 0, 1, 1, 1),
        ]
        for testCase in stackedCases {
            let resolved = ClusteredCoreLayout.resolve(
                performanceCount: testCase.p,
                efficiencyCount: testCase.e
            )
            XCTAssertEqual(
                resolved.arrangement,
                .stackedGrid(columns: testCase.expectedCols, itemSpacing: 4),
                "Unexpected arrangement for \(testCase.p)P+\(testCase.e)E"
            )
            XCTAssertEqual(resolved.performanceColumns, testCase.expectedPCols)
            XCTAssertEqual(resolved.efficiencyColumns, testCase.expectedECols)
            XCTAssertLessThanOrEqual(
                resolved.totalWidth(performanceCount: testCase.p, efficiencyCount: testCase.e),
                CoreGaugeLayout.baselineContentWidth,
                "Width exceeded 384pt for \(testCase.p)P+\(testCase.e)E"
            )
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

    /// Verifies every `MetricHelpTopic` case is wired in at least one detail module view and `OverviewView` remains uncluttered without `?` badges.
    func testEveryMetricHelpTopicIsReferencedAndOverviewStaysUncluttered() throws {
        let modulesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/LynxBar/Modules")

        let overviewURL = modulesDir.appendingPathComponent("Dashboard/OverviewView.swift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: overviewURL.path))
        let overviewContents = try String(contentsOf: overviewURL, encoding: .utf8)
        XCTAssertFalse(
            overviewContents.contains("MetricHelpBadge") || overviewContents.contains("helpTopic:"),
            "OverviewView should stay uncluttered without MetricHelp '?' badges"
        )

        var combinedModulesSource = ""
        var fileCount = 0
        let enumerator = FileManager.default.enumerator(at: modulesDir, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            fileCount += 1
            combinedModulesSource.append("\n")
            combinedModulesSource.append(try String(contentsOf: url, encoding: .utf8))
        }
        XCTAssertGreaterThanOrEqual(fileCount, 15, "Unexpectedly few module Swift files scanned")

        let unreferenced = MetricHelpTopic.allCases.filter { topic in
            !combinedModulesSource.contains(".\(topic.rawValue)")
        }
        XCTAssertTrue(
            unreferenced.isEmpty,
            "Unreferenced MetricHelpTopic cases: \(unreferenced.map(\.rawValue).joined(separator: ", "))"
        )
    }

    /// Regression lock: verifies `MetricHelpBadge` renders its `?` glyph with `Theme.mutedInk` contrast
    /// in both Light (`.aqua`) and Dark (`.darkAqua`) appearances rather than washing out to pure white.
    func testMetricHelpBadgeRenderedColorInLightAndDarkAppearances() throws {
        func renderStats(appearance: NSAppearance.Name) throws -> (minR: CGFloat, maxR: CGFloat) {
            let badge = MetricHelpBadge(topic: .cpuLoadAverage, tint: Theme.cpu)
                .frame(width: 24, height: 24)
                .background(Theme.surface)
            let host = NSHostingView(rootView: badge)
            host.appearance = NSAppearance(named: appearance)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 24, height: 24),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: appearance)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.close() }
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var minR: CGFloat = 1
            var maxR: CGFloat = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    minR = min(minR, c.redComponent)
                    maxR = max(maxR, c.redComponent)
                }
            }
            return (minR, maxR)
        }

        let light = try renderStats(appearance: .aqua)
        let dark = try renderStats(appearance: .darkAqua)

        XCTAssertLessThan(
            light.minR,
            0.75,
            "MetricHelpBadge must draw a dark muted '?' glyph on Light surface (got minR=\(light.minR))"
        )
        XCTAssertGreaterThan(
            dark.maxR,
            0.35,
            "MetricHelpBadge must draw a visible '?' glyph on Dark surface (got maxR=\(dark.maxR))"
        )
        XCTAssertLessThan(
            dark.maxR,
            0.85,
            "Idle MetricHelpBadge should use muted gray in Dark mode rather than washed-out pure white (got maxR=\(dark.maxR))"
        )
    }

    /// Loads a `.strings` plist file into a `[String: String]` dictionary for deterministic localization checks.
    private func loadStringsDictionary(from url: URL) throws -> [String: String] {
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        )
        return try XCTUnwrap(plist as? [String: String], "Failed to parse strings file at \(url.path)")
    }

    /// Returns `true` when `text` contains at least one CJK Unified Ideograph.
    private func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
        }
    }
}
