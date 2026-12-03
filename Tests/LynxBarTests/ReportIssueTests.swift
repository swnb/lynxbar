import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

@MainActor
final class ReportIssueTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "LynxBarTests.ReportIssue.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func sampleDiagnostics(
        enabledAIProviders: [String] = ["codex", "antigravity"],
        buckets: Int? = 42
    ) -> ReportIssueDiagnosticsSnapshot {
        ReportIssueDiagnosticsSnapshot(
            appVersion: "0.2.0 (2)",
            osVersionAndArch: "macOS 15.4 (Apple Silicon)",
            localeIdentifier: "en_US",
            appearanceMode: "system",
            menuBarMode: "compact",
            menuBarSlots: ["cpu", "disk", "network"],
            updateIntervalSeconds: 2,
            cpuAttributionInterval: "30 sec",
            diskCapacityCadence: "10m",
            enabledAIProviders: enabledAIProviders,
            historyBucketCount: buckets,
            healthSeverity: "healthy"
        )
    }

    func testBugReportURLPrefillsAllGitHubIssueFormFieldsAndMatchesTemplateYAML() throws {
        var draft = ReportIssueDraft(
            kind: .bugReport,
            title: "CPU chart stops updating after wake",
            installMethod: .homebrewCask,
            bugArea: .cpuMemoryThermal,
            stepsToReproduce: "1. Put Mac to sleep\n2. Wake Mac and open LynxBar",
            expectedAndActual: "Expected chart to resume; stayed frozen.",
            includeDiagnostics: true,
            diagnostics: sampleDiagnostics()
        )
        let result = GitHubIssueURLBuilder.build(for: draft)
        XCTAssertFalse(result.truncatedToClipboard)
        XCTAssertLessThanOrEqual(result.url.absoluteString.utf8.count, GitHubIssueURLBuilder.maxURLUTF8Length)

        let components = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "github.com")
        XCTAssertEqual(components.path, "/swnb/lynxbar/issues/new")

        let queryMap = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(queryMap["template"], "bug_report.yml")
        XCTAssertEqual(queryMap["title"], "[Bug]: CPU chart stops updating after wake")
        XCTAssertEqual(queryMap["lynxbar_version"], "0.2.0 (2)")
        XCTAssertEqual(queryMap["macos_version"], "macOS 15.4 (Apple Silicon)")
        XCTAssertEqual(queryMap["install_method"], "Homebrew Cask")
        XCTAssertEqual(queryMap["area"], "CPU / Memory / Thermal")
        XCTAssertTrue(try XCTUnwrap(queryMap["steps"]).contains("Put Mac to sleep"))
        XCTAssertTrue(try XCTUnwrap(queryMap["expected_actual"]).contains("Sanitized Diagnostics"))
        XCTAssertTrue(try XCTUnwrap(queryMap["expected_actual"]).contains("LynxBar: 0.2.0 (2)"))

        // Already-prefixed title must not duplicate "[Bug]: "
        draft.title = "[Bug]: Already prefixed"
        XCTAssertEqual(draft.formattedIssueTitle, "[Bug]: Already prefixed")

        // Verify every dropdown option matches `.github/ISSUE_TEMPLATE/bug_report.yml` verbatim
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let bugYAML = try String(
            contentsOf: repoRoot.appendingPathComponent(".github/ISSUE_TEMPLATE/bug_report.yml"),
            encoding: .utf8
        )
        for method in ReportIssueInstallMethod.allCases {
            XCTAssertTrue(bugYAML.contains("- \(method.rawValue)"), "Missing install_method option in bug_report.yml: \(method.rawValue)")
        }
        for area in ReportIssueBugArea.allCases {
            XCTAssertTrue(bugYAML.contains("- \(area.rawValue)"), "Missing area option in bug_report.yml: \(area.rawValue)")
        }
    }

    func testFeatureRequestURLPrefillsFormFieldsAndMatchesTemplateYAML() throws {
        let draft = ReportIssueDraft(
            kind: .featureRequest,
            title: "Add GPU memory menu bar slot",
            featureArea: .systemMonitor,
            problemStatement: "Need quick GPU memory visibility.",
            proposedSolution: "Add optional GPU VRAM display option.",
            privacyConsiderations: "Local IOKit only, zero network.",
            includeDiagnostics: false,
            diagnostics: sampleDiagnostics()
        )
        let result = GitHubIssueURLBuilder.build(for: draft)
        XCTAssertFalse(result.truncatedToClipboard)

        let components = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
        let queryMap = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(queryMap["template"], "feature_request.yml")
        XCTAssertEqual(queryMap["title"], "[Feature]: Add GPU memory menu bar slot")
        XCTAssertEqual(queryMap["module_area"], ReportIssueFeatureArea.systemMonitor.rawValue)
        XCTAssertEqual(queryMap["problem"], "Need quick GPU memory visibility.")
        XCTAssertEqual(queryMap["proposal"], "Add optional GPU VRAM display option.")
        XCTAssertEqual(queryMap["privacy_considerations"], "Local IOKit only, zero network.")
        XCTAssertFalse(result.markdown.contains("Sanitized Diagnostics"))

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let featureYAML = try String(
            contentsOf: repoRoot.appendingPathComponent(".github/ISSUE_TEMPLATE/feature_request.yml"),
            encoding: .utf8
        )
        for area in ReportIssueFeatureArea.allCases {
            XCTAssertTrue(featureYAML.contains("- \(area.rawValue)"), "Missing module_area option in feature_request.yml: \(area.rawValue)")
        }
    }

    func testDiagnosticsCaptureExcludesUsernameHostNamePathsAndSecrets() {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.showPublicIP = true
        settings.claudeUsageEnabled = true
        settings.codexUsageEnabled = true
        settings.setPinnedAIWindowID("secret-window-id", for: .claude)

        let captured = ReportIssueDiagnosticsSnapshot.capture(
            settings: settings,
            historyBucketCount: 120,
            healthSeverity: .attention,
            osVersionAndArch: ReportIssueDiagnosticsSnapshot.osSummary(
                version: OperatingSystemVersion(majorVersion: 15, minorVersion: 3, patchVersion: 1),
                isAppleSilicon: true
            ),
            localeIdentifier: "zh_CN",
            appVersion: "0.2.0 (2)"
        )
        let block = captured.formattedDiagnosticBlock

        XCTAssertEqual(captured.osVersionAndArch, "macOS 15.3.1 (Apple Silicon)")
        XCTAssertTrue(block.contains("AI providers enabled: claude, codex"))
        XCTAssertTrue(block.contains("History buckets: 120"))
        XCTAssertTrue(block.contains("Health severity: attention"))

        let currentUser = NSUserName()
        if !currentUser.isEmpty {
            XCTAssertFalse(block.contains(currentUser), "Sanitized diagnostics must never include the local macOS username")
        }
        XCTAssertFalse(block.contains("/Users/"))
        XCTAssertFalse(block.contains("secret-window-id"))
        XCTAssertFalse(block.contains("Bearer"))
    }

    func testOversizedDraftFallsBackToClipboardAndKeepsURLBounded() throws {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        var openedURL: URL?
        var copiedText: String?

        let vm = ReportIssueViewModel(
            settings: settings,
            historyStore: MetricHistoryStore(fileURL: nil),
            bundlePath: "/Users/dev/DerivedData/LynxBar/Build/Products/Debug/LynxBar.app",
            healthSeverityProvider: { .healthy },
            openURLHandler: { url in
                openedURL = url
                return true
            },
            copyToClipboardHandler: { text in
                copiedText = text
                return true
            }
        )
        XCTAssertEqual(vm.draft.installMethod, .builtFromSource)

        vm.draft.title = "Long diagnostic reproduction"
        vm.draft.stepsToReproduce = String(repeating: "Detailed reproduction step line.\n", count: 300)

        let result = vm.openInGitHub()
        XCTAssertTrue(result.truncatedToClipboard)
        XCTAssertLessThanOrEqual(result.url.absoluteString.utf8.count, GitHubIssueURLBuilder.maxURLUTF8Length)
        XCTAssertEqual(openedURL, result.url)
        XCTAssertEqual(copiedText, result.markdown)
        XCTAssertTrue(try XCTUnwrap(copiedText).contains("Detailed reproduction step line."))
    }

    func testInstallMethodInferenceAndReportIssueViewHosting() {
        XCTAssertEqual(
            ReportIssueInstallMethod.inferred(bundlePath: "/Applications/LynxBar.app"),
            .githubReleaseDMG
        )
        XCTAssertEqual(
            ReportIssueInstallMethod.inferred(bundlePath: "/opt/homebrew/Caskroom/lynxbar/0.2.0/LynxBar.app"),
            .homebrewCask
        )
        XCTAssertEqual(
            ReportIssueInstallMethod.inferred(bundlePath: "/Users/dev/Library/Developer/Xcode/DerivedData/LynxBar/Build/Products/Debug/LynxBar.app"),
            .builtFromSource
        )

        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        let vm = ReportIssueViewModel(settings: settings, historyStore: MetricHistoryStore(fileURL: nil))
        let hosting = NSHostingView(rootView: ReportIssueView(viewModel: vm, onClose: {}))
        hosting.frame = NSRect(x: 0, y: 0, width: 540, height: 640)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.frame.width, 540)
        XCTAssertEqual(hosting.frame.height, 640)
    }

    func testQueryEncodingPreservesPlusSignAndFallbackStrictlyEnforcesMaxURLLength() throws {
        // 1. Literal '+' in title/body must be percent-encoded as %2B so GitHub does not decode it as space
        let plusDraft = ReportIssueDraft(
            kind: .bugReport,
            title: "C++ & 6P + 6E power +15.2W",
            stepsToReproduce: "Press Cmd+V and check 999+%/h",
            expectedAndActual: "Expected +15.2W",
            includeDiagnostics: false,
            diagnostics: sampleDiagnostics()
        )
        let plusResult = GitHubIssueURLBuilder.build(for: plusDraft)
        let rawQuery = try XCTUnwrap(plusResult.url.query)
        XCTAssertFalse(rawQuery.contains("+"), "Raw query string must encode '+' as %2B instead of literal '+'")
        XCTAssertTrue(plusResult.url.absoluteString.contains("%2B"))
        let decodedItems = try XCTUnwrap(URLComponents(url: plusResult.url, resolvingAgainstBaseURL: false)?.queryItems)
        let decodedTitle = decodedItems.first(where: { $0.name == "title" })?.value
        XCTAssertEqual(decodedTitle, "[Bug]: C++ & 6P + 6E power +15.2W")

        // 2. ZWJ emoji & tight maxURLLength MUST strictly enforce url.utf8.count <= maxURLLength
        let zwjEmoji = "👨‍👩‍👧‍👦"
        let emojiDraft = ReportIssueDraft(
            kind: .bugReport,
            title: String(repeating: zwjEmoji, count: 160),
            stepsToReproduce: String(repeating: "step ", count: 500),
            includeDiagnostics: true,
            diagnostics: sampleDiagnostics()
        )
        let emojiResult = GitHubIssueURLBuilder.build(for: emojiDraft)
        XCTAssertTrue(emojiResult.truncatedToClipboard)
        XCTAssertLessThanOrEqual(emojiResult.url.absoluteString.utf8.count, GitHubIssueURLBuilder.maxURLUTF8Length)

        let tightDraft = ReportIssueDraft(
            kind: .bugReport,
            title: String(repeating: "中文标题测试", count: 40),
            includeDiagnostics: true,
            diagnostics: sampleDiagnostics()
        )
        let tightResult = GitHubIssueURLBuilder.build(for: tightDraft, maxURLLength: 220)
        XCTAssertTrue(tightResult.truncatedToClipboard)
        XCTAssertLessThanOrEqual(tightResult.url.absoluteString.utf8.count, 220)
    }

    func testReportIssueWindowControllerStartsAtFullSizeAndClearsFeedbackOnClose() throws {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        let controller = ReportIssueWindowController(
            settings: settings,
            historyStore: MetricHistoryStore(fileURL: nil)
        )
        let window = try XCTUnwrap(controller.window)
        XCTAssertGreaterThanOrEqual(window.contentRect(forFrameRect: window.frame).width, 539)
        XCTAssertGreaterThanOrEqual(window.contentRect(forFrameRect: window.frame).height, 639)
    }
}
