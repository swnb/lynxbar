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
