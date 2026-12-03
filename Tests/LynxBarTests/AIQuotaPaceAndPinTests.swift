import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

@MainActor
final class AIQuotaPaceAndPinTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "LynxBarTests.AIQuotaPacePin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    func testBurnRateDetectsRunsOutBeforeResetLastsUntilResetBurningExhaustedAndInsufficientSamples() throws {
        let t0 = Date(timeIntervalSince1970: 1_760_800_000)
        let resetsAt = t0.addingTimeInterval(4 * 3_600) // 4h from t0 (3.5h from t1)
        let t1 = t0.addingTimeInterval(1_800) // +30m

        // Fast burn: +25% in 30m => 50%/hr; 50% remaining => ~1h left (< 3.5h until reset)
        let fastWindow = AIQuotaWindow(
            id: "session5h",
            kind: .session5h,
            title: "5-hour session",
            usedRatio: 0.50,
            resetsAt: resetsAt
        )
        let fastSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.25, resetsAt: resetsAt),
            AIQuotaWindowSample(observedAt: t1, usedRatio: 0.50, resetsAt: resetsAt),
        ]
        let fastPace = try XCTUnwrap(AIQuotaBurnRate.estimate(samples: fastSamples, currentWindow: fastWindow, now: t1))
        if case let .runsOutBeforeReset(estimatedRemaining, ratePerHour) = fastPace {
            XCTAssertEqual(ratePerHour, 0.50, accuracy: 0.001)
            XCTAssertEqual(estimatedRemaining, 3_600, accuracy: 5)
        } else {
            XCTFail("Expected .runsOutBeforeReset, got \(fastPace)")
        }

        // Gentle burn: +5% in 30m => 10%/hr; 80% remaining => 8h left (> 3.5h until reset)
        let gentleWindow = AIQuotaWindow(
            id: "session5h",
            kind: .session5h,
            title: "5-hour session",
            usedRatio: 0.20,
            resetsAt: resetsAt
        )
        let gentleSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.15, resetsAt: resetsAt),
            AIQuotaWindowSample(observedAt: t1, usedRatio: 0.20, resetsAt: resetsAt),
        ]
        let gentlePace = try XCTUnwrap(AIQuotaBurnRate.estimate(samples: gentleSamples, currentWindow: gentleWindow, now: t1))
        if case let .lastsUntilReset(ratePerHour) = gentlePace {
            XCTAssertEqual(ratePerHour, 0.10, accuracy: 0.001)
        } else {
            XCTFail("Expected .lastsUntilReset, got \(gentlePace)")
        }

        // No reset timestamp => .burning
        let openEndedWindow = AIQuotaWindow(
            id: "model",
            kind: .modelQuota,
            title: "Model quota",
            usedRatio: 0.30,
            resetsAt: nil
        )
        let openSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.20, resetsAt: nil),
            AIQuotaWindowSample(observedAt: t1, usedRatio: 0.30, resetsAt: nil),
        ]
        let burningPace = try XCTUnwrap(AIQuotaBurnRate.estimate(samples: openSamples, currentWindow: openEndedWindow, now: t1))
        if case let .burning(ratePerHour) = burningPace {
            XCTAssertEqual(ratePerHour, 0.20, accuracy: 0.001)
        } else {
            XCTFail("Expected .burning, got \(burningPace)")
        }

        // Exhausted window => .exhausted immediately
        let exhaustedWindow = AIQuotaWindow(
            id: "session5h",
            kind: .session5h,
            title: "5-hour session",
            usedRatio: 1.0,
            resetsAt: resetsAt
        )
        XCTAssertEqual(
            AIQuotaBurnRate.estimate(samples: [], currentWindow: exhaustedWindow, now: t1),
            .exhausted
        )

        // Too short span (< 120s) or tiny delta (< 1%) => nil
        let shortSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.20, resetsAt: resetsAt),
            AIQuotaWindowSample(observedAt: t0.addingTimeInterval(60), usedRatio: 0.30, resetsAt: resetsAt),
        ]
        XCTAssertNil(AIQuotaBurnRate.estimate(samples: shortSamples, currentWindow: fastWindow, now: t0.addingTimeInterval(60)))

        let stagnantSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.20, resetsAt: resetsAt),
            AIQuotaWindowSample(observedAt: t1, usedRatio: 0.205, resetsAt: resetsAt),
        ]
        XCTAssertNil(AIQuotaBurnRate.estimate(samples: stagnantSamples, currentWindow: gentleWindow, now: t1))
    }

    func testBurnRateResetsCycleOnUsageDropOrResetDateJumpAndCapsHistory() {
        let t0 = Date(timeIntervalSince1970: 1_760_810_000)
        let firstReset = t0.addingTimeInterval(3_600)
        let secondReset = t0.addingTimeInterval(6 * 3_600)

        var samples: [AIQuotaWindowSample] = []
        samples = AIQuotaBurnRate.appending(AIQuotaWindowSample(observedAt: t0, usedRatio: 0.50, resetsAt: firstReset), to: samples)
        samples = AIQuotaBurnRate.appending(AIQuotaWindowSample(observedAt: t0.addingTimeInterval(300), usedRatio: 0.70, resetsAt: firstReset), to: samples)
        // Duplicate / backward timestamp ignored
        samples = AIQuotaBurnRate.appending(AIQuotaWindowSample(observedAt: t0.addingTimeInterval(200), usedRatio: 0.75, resetsAt: firstReset), to: samples)
        XCTAssertEqual(samples.count, 2)

        // Window resets: usage drops to 0.05 and resetsAt jumps forward -> old cycle pruned!
        samples = AIQuotaBurnRate.appending(AIQuotaWindowSample(observedAt: t0.addingTimeInterval(4_000), usedRatio: 0.05, resetsAt: secondReset), to: samples)
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0].usedRatio, 0.05, accuracy: 0.000_1)

        // Verify bounded cap at 12 samples
        for step in 1...20 {
            let time = t0.addingTimeInterval(4_000 + Double(step) * 180)
            let ratio = min(0.95, 0.05 + Double(step) * 0.02)
            samples = AIQuotaBurnRate.appending(AIQuotaWindowSample(observedAt: time, usedRatio: ratio, resetsAt: secondReset), to: samples)
        }
        XCTAssertEqual(samples.count, AIQuotaBurnRate.maxRetainedSamplesPerWindow)
    }

    func testSettingsPinnedAIWindowIDsPersistValidateAndFallbackGracefully() {
        let defaults = makeIsolatedDefaults()
        defaults.set(["claude": "weekly7d", "invalid": "foo", "codex": "   "], forKey: "aiUsage.pinnedWindowIDs")

        let loaded = Settings(defaults: defaults)
        XCTAssertEqual(loaded.aiPinnedWindowIDs, [.claude: "weekly7d"])
        XCTAssertEqual(loaded.pinnedAIWindowID(for: .claude), "weekly7d")
        XCTAssertNil(loaded.pinnedAIWindowID(for: .codex))

        loaded.setPinnedAIWindowID("codeReview", for: .codex)
        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.pinnedAIWindowID(for: .codex), "codeReview")

        reloaded.setPinnedAIWindowID(nil, for: .claude)
        reloaded.setPinnedAIWindowID(nil, for: .codex)
        XCTAssertTrue(Settings(defaults: defaults).aiPinnedWindowIDs.isEmpty)
        XCTAssertNil(defaults.object(forKey: "aiUsage.pinnedWindowIDs"))

        let now = Date(timeIntervalSince1970: 1_760_820_000)
        let snapshot = AIProviderQuotaSnapshot(
            providerID: .claude,
            primaryWindow: AIQuotaWindow(id: "session5h", kind: .session5h, title: "5-hour session", usedRatio: 0.20, resetsAt: nil),
            secondaryWindow: AIQuotaWindow(id: "weekly7d", kind: .weekly7d, title: "7-day weekly", usedRatio: 0.65, resetsAt: nil),
            fetchedAt: now
        )
        XCTAssertEqual(snapshot.representativeWindow(pinnedWindowID: nil)?.id, "session5h")
        XCTAssertEqual(snapshot.representativeWindow(pinnedWindowID: "weekly7d")?.id, "weekly7d")
        XCTAssertEqual(snapshot.representativeWindow(pinnedWindowID: "missing-id")?.id, "session5h")
    }

    func testAIUsageViewModelTracksPaceTogglePinAndUpdatesOverviewAndMenuBar() async throws {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.claudeUsageEnabled = true
        settings.menuBarDisplayMode = .focus
        settings.menuBarSlots = [.aiUsage]

        let t0 = Date(timeIntervalSince1970: 1_760_830_000)
        let resetsAt = t0.addingTimeInterval(4 * 3_600)
        let clockBox = AIPaceLockedBox(t0)
        let fetchBox = AIPaceLockedBox(0)

        let scriptedProvider = ScriptedAIQuotaProvider(id: .claude) { fetchNow in
            let index = fetchBox.withLock { count -> Int in
                let current = count
                count += 1
                return current
            }
            let sessionUsed = index == 0 ? 0.20 : 0.45
            return .success(AIProviderQuotaSnapshot(
                providerID: .claude,
                primaryWindow: AIQuotaWindow(
                    id: "session5h",
                    kind: .session5h,
                    title: "5-hour session",
                    usedRatio: sessionUsed,
                    resetsAt: resetsAt
                ),
                secondaryWindow: AIQuotaWindow(
                    id: "weekly7d",
                    kind: .weekly7d,
                    title: "7-day weekly",
                    usedRatio: 0.78,
                    resetsAt: t0.addingTimeInterval(5 * 86_400)
                ),
                fetchedAt: fetchNow
            ))
        }

        let viewModel = AIUsageViewModel(
            settings: settings,
            providers: [.claude: scriptedProvider],
            sleeper: { _ in try await Task.sleep(for: .seconds(300)) },
            now: { clockBox.withLock { $0 } }
        )

        var rendered: [MenuBarStatusPresentation] = []
        let coordinator = MonitoringDemandCoordinator()
        let presenter = MenuBarStatusPresenter(
            statusItem: nil,
            settings: settings,
            cpu: CPUViewModel(settings: settings),
            memory: MemoryViewModel(settings: settings),
            disk: DiskViewModel(settings: settings),
            network: NetworkViewModel(settings: settings),
            gpu: GPUViewModel(settings: settings),
            battery: BatteryViewModel(settings: settings),
            thermal: ThermalViewModel(settings: settings),
            accessoryPower: AccessoryPowerViewModel(settings: settings),
            aiUsage: viewModel,
            demandCoordinator: coordinator,
            locale: Locale(identifier: "en_US"),
            now: { clockBox.withLock { $0 } },
            render: { rendered.append($0) }
        )
        defer { presenter.invalidate() }

        // First sample at t0: primary 20% used => 80% left
        _ = await viewModel.performManualRefresh(for: .claude)
        let firstWindow = try XCTUnwrap(viewModel.representativeWindow(for: .claude))
        XCTAssertEqual(firstWindow.id, "session5h")
        XCTAssertNil(viewModel.paceAssessment(for: firstWindow, providerID: .claude))

        // Second sample +30m later: primary 45% used (+25% in 30m => runs out before 3.5h reset)
        clockBox.withLock { $0 = t0.addingTimeInterval(1_800) }
        _ = await viewModel.performManualRefresh(for: .claude)
        let secondWindow = try XCTUnwrap(viewModel.representativeWindow(for: .claude))
        let pace = try XCTUnwrap(viewModel.paceAssessment(for: secondWindow, providerID: .claude))
        if case .runsOutBeforeReset = pace {
            // Expected
        } else {
            XCTFail("Expected .runsOutBeforeReset, got \(pace)")
        }

        presenter.refreshPresentation()
        XCTAssertEqual(rendered.last?.segments.first?.text, "AI 55%")

        // Pin weekly7d (78% used => 22% left) -> ViewModel, Overview AX, and MenuBar all switch immediately!
        viewModel.togglePinnedWindow("weekly7d", for: .claude)
        XCTAssertEqual(viewModel.pinnedWindowID(for: .claude), "weekly7d")
        XCTAssertEqual(viewModel.representativeWindow(for: .claude)?.id, "weekly7d")
        XCTAssertEqual(rendered.last?.segments.first?.text, "AI 22%")

        let overviewAX = OverviewAIQuotaRow.accessibilityValueSummary(
            enabledIDs: [.claude],
            providerStates: viewModel.providerStates,
            displayStyle: .remaining,
            pinnedWindowIDs: viewModel.pinnedWindowIDs
        )
        XCTAssertEqual(
            overviewAX,
            String(format: NSLocalizedString("%lld%% left", comment: ""), Int64(22))
        )

        // Toggle same window again -> unpins back to session5h (55% left)
        viewModel.togglePinnedWindow("weekly7d", for: .claude)
        XCTAssertNil(viewModel.pinnedWindowID(for: .claude))
        XCTAssertEqual(viewModel.representativeWindow(for: .claude)?.id, "session5h")
        XCTAssertEqual(rendered.last?.segments.first?.text, "AI 55%")

        // Disabling clears in-memory window sample trajectory
        viewModel.setEnabled(false, for: .claude)
        XCTAssertNil(viewModel.paceAssessment(for: secondWindow, providerID: .claude))
    }

    func testAIUsagePanelViewFormatsHourlyRatesOver100PercentAndHostsCleanlyAt420Width() async {
        XCTAssertEqual(AIUsagePanelView.formattedHourlyRate(0.045), "4.5%/h")
        XCTAssertEqual(AIUsagePanelView.formattedHourlyRate(0.224), "22%/h")
        XCTAssertEqual(AIUsagePanelView.formattedHourlyRate(1.50), "150%/h")
        XCTAssertEqual(AIUsagePanelView.formattedHourlyRate(.nan), "0%/h")

        let runsOutBadge = AIUsagePanelView.paceBadge(
            for: .runsOutBeforeReset(estimatedRemaining: 2_700, ratePerHour: 0.40)
        )
        XCTAssertEqual(runsOutBadge.symbolName, "flame.fill")
        XCTAssertTrue(runsOutBadge.text.contains("40%/h"))

        let exhaustedBadge = AIUsagePanelView.paceBadge(for: .exhausted)
        XCTAssertEqual(exhaustedBadge.symbolName, "exclamationmark.octagon.fill")

        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.claudeUsageEnabled = true
        let now = Date(timeIntervalSince1970: 1_760_840_000)
        let provider = ScriptedAIQuotaProvider(id: .claude) { fetchNow in
            .success(AIProviderQuotaSnapshot(
                providerID: .claude,
                primaryWindow: AIQuotaWindow(
                    id: "session5h",
                    kind: .session5h,
                    title: "5-hour session",
                    usedRatio: 0.42,
                    resetsAt: fetchNow.addingTimeInterval(7_200)
                ),
                secondaryWindow: AIQuotaWindow(
                    id: "weekly7d",
                    kind: .weekly7d,
                    title: "7-day weekly",
                    usedRatio: 0.70,
                    resetsAt: fetchNow.addingTimeInterval(3 * 86_400)
                ),
                planLabel: "Max",
                fetchedAt: fetchNow
            ))
        }
        let viewModel = AIUsageViewModel(
            settings: settings,
            providers: [.claude: provider],
            now: { now }
        )
        _ = await viewModel.performManualRefresh(for: .claude)
        viewModel.togglePinnedWindow("weekly7d", for: .claude)

        let hosting = NSHostingView(
            rootView: AIUsagePanelView(
                viewModel: viewModel,
                selection: .constant(.aiUsage)
            )
            .frame(width: 420, height: 496)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 496)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.frame.width, 420)
        XCTAssertEqual(hosting.frame.height, 496)
    }

    func testBurnRateAuditEdgeCasesNilResetTransitionElapsedResetStalenessLongWindowAndIEEE754Drift() throws {
        let t0 = Date(timeIntervalSince1970: 1_760_900_000)
        let activeReset = t0.addingTimeInterval(5 * 3_600)

        // 1. Pre-session idle polls (resetsAt == nil) followed by first active sample (resetsAt != nil) MUST reset cycle -> nil
        var idleThenActive: [AIQuotaWindowSample] = []
        idleThenActive = AIQuotaBurnRate.appending(
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.0, resetsAt: nil),
            to: idleThenActive
        )
        idleThenActive = AIQuotaBurnRate.appending(
            AIQuotaWindowSample(observedAt: t0.addingTimeInterval(1_800), usedRatio: 0.0, resetsAt: nil),
            to: idleThenActive
        )
        let firstActiveAt = t0.addingTimeInterval(2_100)
        idleThenActive = AIQuotaBurnRate.appending(
            AIQuotaWindowSample(observedAt: firstActiveAt, usedRatio: 0.25, resetsAt: activeReset),
            to: idleThenActive
        )
        XCTAssertEqual(idleThenActive.count, 1)
        let activeWindow = AIQuotaWindow(
            id: "session5h",
            kind: .session5h,
            title: "5-hour session",
            usedRatio: 0.25,
            resetsAt: activeReset
        )
        XCTAssertNil(AIQuotaBurnRate.estimate(samples: idleThenActive, currentWindow: activeWindow, now: firstActiveAt))

        // 2. Elapsed resetsAt (<= now) MUST return nil even when exhausted or previously burning
        let elapsedSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.40, resetsAt: t0.addingTimeInterval(600)),
            AIQuotaWindowSample(observedAt: t0.addingTimeInterval(300), usedRatio: 0.60, resetsAt: t0.addingTimeInterval(600)),
        ]
        let elapsedExhaustedWindow = AIQuotaWindow(
            id: "session5h",
            kind: .session5h,
            title: "5-hour session",
            usedRatio: 1.0,
            resetsAt: t0.addingTimeInterval(600)
        )
        let elapsedBurningWindow = AIQuotaWindow(
            id: "session5h",
            kind: .session5h,
            title: "5-hour session",
            usedRatio: 0.60,
            resetsAt: t0.addingTimeInterval(600)
        )
        let afterReset = t0.addingTimeInterval(700)
        XCTAssertNil(AIQuotaBurnRate.estimate(samples: elapsedSamples, currentWindow: elapsedExhaustedWindow, now: afterReset))
        XCTAssertNil(AIQuotaBurnRate.estimate(samples: elapsedSamples, currentWindow: elapsedBurningWindow, now: afterReset))

        // 3. Stale trajectory (> 1 hour old relative to now) MUST return nil
        let staleWindow = AIQuotaWindow(
            id: "weekly7d",
            kind: .weekly7d,
            title: "7-day weekly",
            usedRatio: 0.50,
            resetsAt: t0.addingTimeInterval(5 * 86_400)
        )
        let staleSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.30, resetsAt: staleWindow.resetsAt),
            AIQuotaWindowSample(observedAt: t0.addingTimeInterval(600), usedRatio: 0.50, resetsAt: staleWindow.resetsAt),
        ]
        XCTAssertNil(
            AIQuotaBurnRate.estimate(
                samples: staleSamples,
                currentWindow: staleWindow,
                now: t0.addingTimeInterval(600 + AIQuotaBurnRate.maxSampleAgeSeconds + 60)
            )
        )

        // 4. Long >30d window where timeToExhaustion < untilReset but > 30d MUST NOT claim .lastsUntilReset
        let longReset = t0.addingTimeInterval(90 * 86_400)
        let longWindow = AIQuotaWindow(
            id: "quarterly",
            kind: .modelQuota,
            title: "Quarterly",
            usedRatio: 0.11,
            resetsAt: longReset
        )
        // +1% in 12 hours => ~2%/day => 89% remaining => ~44.5 days (>30d, <90d)
        let longSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.10, resetsAt: longReset),
            AIQuotaWindowSample(observedAt: t0.addingTimeInterval(12 * 3_600), usedRatio: 0.11, resetsAt: longReset),
        ]
        let longPace = try XCTUnwrap(
            AIQuotaBurnRate.estimate(
                samples: longSamples,
                currentWindow: longWindow,
                now: t0.addingTimeInterval(12 * 3_600)
            )
        )
        if case .burning = longPace {
            // Expected: never misclassified as .lastsUntilReset
        } else {
            XCTFail("Expected .burning for >30d projected exhaustion before reset, got \(longPace)")
        }

        // 5. IEEE 754 binary64 exact 1% increment (0.21 - 0.20 == 0.009999999999999981) MUST pass
        let ieeeWindow = AIQuotaWindow(
            id: "session5h",
            kind: .session5h,
            title: "5-hour session",
            usedRatio: 0.21,
            resetsAt: activeReset
        )
        let ieeeSamples = [
            AIQuotaWindowSample(observedAt: t0, usedRatio: 0.20, resetsAt: activeReset),
            AIQuotaWindowSample(observedAt: t0.addingTimeInterval(300), usedRatio: 0.21, resetsAt: activeReset),
        ]
        XCTAssertNotNil(
            AIQuotaBurnRate.estimate(
                samples: ieeeSamples,
                currentWindow: ieeeWindow,
                now: t0.addingTimeInterval(300)
            )
        )

        // 6. Rate & sub-minute duration formatting edge cases
        XCTAssertEqual(AIUsagePanelView.formattedHourlyRate(0.0004), "<0.1%/h")
        XCTAssertEqual(AIUsagePanelView.formattedHourlyRate(0.0996), "10%/h")
        XCTAssertEqual(AIUsagePanelView.formattedHourlyRate(15.0), "999+%/h")
        XCTAssertEqual(AIUsagePanelView.formattedPaceDuration(36), "<1m")
        let subMinuteBadge = AIUsagePanelView.paceBadge(
            for: .runsOutBeforeReset(estimatedRemaining: 36, ratePerHour: 1.0)
        )
        XCTAssertTrue(subMinuteBadge.text.contains("<1m"))
        XCTAssertFalse(subMinuteBadge.text.contains("0m"))
    }
}

private struct ScriptedAIQuotaProvider: AIUsageProvider {
    let id: AIUsageProviderID
    let handler: @Sendable (Date) -> Result<AIProviderQuotaSnapshot, AIUsageFetchError>

    func fetchQuota(now: Date) async -> Result<AIProviderQuotaSnapshot, AIUsageFetchError> {
        handler(now)
    }
}

private final class AIPaceLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
