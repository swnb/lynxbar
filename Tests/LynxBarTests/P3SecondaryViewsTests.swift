import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

@MainActor
final class P3SecondaryViewsTests: XCTestCase {
    func testAboutViewDiagnosticsSummaryExcludesUsernameAndHostsCleanly() {
        let summary = AboutView.diagnosticsSummaryLine
        XCTAssertTrue(summary.hasPrefix("LynxBar "))
        XCTAssertTrue(summary.contains("macOS "))
        let user = NSUserName()
        if !user.isEmpty {
            XCTAssertFalse(summary.contains(user))
        }

        let hosting = NSHostingView(
            rootView: AboutView(
                onReportIssue: {},
                copyToClipboard: { _ in true },
                openURL: { _ in true }
            )
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 344, height: 260)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.frame.width, 344)
    }

    func testProcessRemediationSheetHostsCleanlyWithUpdatedPillControls() {
        let process = DisplayProcess(
            pid: 4242,
            name: "SampleApp",
            cpuUsage: 0.35,
            memoryBytes: 512 * 1_048_576
        )
        let hosting = NSHostingView(
            rootView: ProcessRemediationSheet(
                process: process,
                contextProvider: { .inspectionOnly }
            )
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 480, height: 460)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.frame.width, 480)
        XCTAssertEqual(hosting.frame.height, 460)
    }

    func testSettingsViewWithReportIssueCallbackHostsCleanly() {
        let suiteName = "LynxBarTests.P3Settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        let settings = Settings(defaults: defaults)
        let hosting = NSHostingView(
            rootView: SettingsView(
                settings: settings,
                historyStore: MetricHistoryStore(fileURL: nil),
                onOpenAbout: {},
                onOpenReportIssue: {},
                onQuit: {},
                onHistoryCleared: {}
            )
            .frame(width: 420, height: 496)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 496)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.frame.width, 420)
        XCTAssertEqual(hosting.frame.height, 496)
    }

    func testStandardMainMenuProvidesEditAndCloseShortcutsWithoutStealingPanelNavigation() {
        let menu = AppDelegate.buildStandardMainMenu()
        let allItems = menu.items.flatMap { $0.submenu?.items ?? [] }
        let keyEquivalents = Set(allItems.map(\.keyEquivalent))

        XCTAssertTrue(keyEquivalents.contains("c"))
        XCTAssertTrue(keyEquivalents.contains("v"))
        XCTAssertTrue(keyEquivalents.contains("x"))
        XCTAssertTrue(keyEquivalents.contains("a"))
        XCTAssertTrue(keyEquivalents.contains("z"))
        XCTAssertTrue(keyEquivalents.contains("w"))
        XCTAssertTrue(keyEquivalents.contains("q"))
        // Panel navigation shortcuts remain owned exclusively by StatusBarPanel.performKeyEquivalent
        XCTAssertFalse(keyEquivalents.contains(","))
        XCTAssertFalse(keyEquivalents.contains("1"))
    }
}
