import CodexBarCore
import Foundation
import XCTest
@testable import LynxBar

/// Offline unit tests verifying `CodexBarUsageProvider` privacy constraints, snapshot normalization,
/// Antigravity quota window promotion, and upstream error classification without touching disk or network.
final class CodexBarUsageProviderTests: XCTestCase {
    private let referenceNow = Date(timeIntervalSince1970: 1_760_000_000)

    func testMakeFetchContextDisablesBrowserCookiesAcrossAllProviders() {
        for providerID in AIUsageProviderID.allCases {
            let context = CodexBarUsageProvider.makeFetchContext(for: providerID, environment: [:])
            XCTAssertEqual(context.settings?.claude?.cookieSource, .off)
            XCTAssertEqual(context.settings?.claude?.webExtrasEnabled, false)
            XCTAssertEqual(context.settings?.claude?.desktopCookiesEnabled, false)
            XCTAssertEqual(context.settings?.codex?.cookieSource, .off)
            XCTAssertFalse(context.webDebugDumpHTML)
            if providerID == .claude {
                XCTAssertEqual(context.sourceMode, .oauth)
            } else {
                XCTAssertEqual(context.sourceMode, .auto)
            }
            XCTAssertEqual(context.persistsCLISessions, providerID == .antigravity)
        }
    }

    func testAntigravitySnapshotPromotesExtraQuotaSummaryWindowsAndMapsIdentity() async throws {
        let resetAt = referenceNow.addingTimeInterval(3_600)
        let usage = UsageSnapshot(
            primary: nil,
            secondary: nil,
            tertiary: nil,
            extraRateWindows: [
                NamedRateWindow(
                    id: "antigravity-quota-summary-gemini-5h",
                    title: "Gemini Models",
                    window: RateWindow(usedPercent: 25, windowMinutes: 300, resetsAt: resetAt, resetDescription: nil),
                    usageKnown: true
                ),
                NamedRateWindow(
                    id: "antigravity-quota-summary-3p-weekly",
                    title: "Claude and GPT",
                    window: RateWindow(usedPercent: 40, windowMinutes: 10_080, resetsAt: resetAt, resetDescription: nil),
                    usageKnown: true
                ),
                NamedRateWindow(
                    id: "antigravity-unknown",
                    title: "Unknown Window",
                    window: RateWindow(usedPercent: 100, windowMinutes: 300, resetsAt: nil, resetDescription: nil),
                    usageKnown: false
                ),
            ],
            updatedAt: referenceNow,
            identity: ProviderIdentitySnapshot(
                providerID: .antigravity,
                accountEmail: "dev@example.com",
                accountOrganization: nil,
                loginMethod: "Google AI Pro"
            )
        )

        let fetchResult = ProviderFetchResult(
            usage: usage,
            credits: nil,
            dashboard: nil,
            sourceLabel: "antigravity.app-local",
            strategyID: "antigravity.app-local",
            strategyKind: .localProbe
        )

        let provider = CodexBarUsageProvider(
            providerID: .antigravity,
            environment: [:],
            upstreamFetch: { upstream, _ in
                XCTAssertEqual(upstream, .antigravity)
                return ProviderFetchOutcome(result: .success(fetchResult), attempts: [])
            }
        )

        let result = await provider.fetchQuota(now: referenceNow)
        let snapshot = try result.get()
        XCTAssertEqual(snapshot.providerID, .antigravity)
        XCTAssertEqual(snapshot.primaryWindow?.title, "Gemini Models")
        XCTAssertEqual(snapshot.primaryWindow?.usedRatio ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(snapshot.primaryWindow?.kind, .session5h)
        XCTAssertEqual(snapshot.secondaryWindow?.title, "Claude and GPT")
        XCTAssertEqual(snapshot.secondaryWindow?.usedRatio ?? -1, 0.40, accuracy: 0.0001)
        XCTAssertEqual(snapshot.secondaryWindow?.kind, .weekly7d)
        XCTAssertTrue(snapshot.additionalWindows.isEmpty, "Unknown usage windows must be filtered out")
        XCTAssertEqual(snapshot.accountLabel, "dev@example.com")
        XCTAssertEqual(snapshot.planLabel, "Google AI Pro")
    }

    func testClaudeAndCodexSnapshotsFilterSyntheticPlaceholdersAndMapExtrasAndCredits() async throws {
        let placeholderPrimary = RateWindow(
            usedPercent: 0,
            windowMinutes: 300,
            resetsAt: nil,
            resetDescription: nil,
            isSyntheticPlaceholder: true
        )
        let realWeekly = RateWindow(
            usedPercent: 35,
            windowMinutes: 10_080,
            resetsAt: referenceNow.addingTimeInterval(86_400),
            resetDescription: nil
        )
        let usage = UsageSnapshot(
            primary: placeholderPrimary,
            secondary: realWeekly,
            providerCost: ProviderCostSnapshot(used: 12.5, limit: 50, currencyCode: "USD", updatedAt: referenceNow),
            updatedAt: referenceNow,
            identity: ProviderIdentitySnapshot(
                providerID: .codex,
                accountEmail: "codex@example.com",
                accountOrganization: nil,
                loginMethod: "plus"
            )
        )
        let credits = CreditsSnapshot(
            remaining: 42.25,
            events: [],
            updatedAt: referenceNow,
            balanceReadSucceeded: true,
            creditsAvailable: true
        )
        let fetchResult = ProviderFetchResult(
            usage: usage,
            credits: credits,
            dashboard: nil,
            sourceLabel: "codex.oauth",
            strategyID: "codex.oauth",
            strategyKind: .oauth
        )

        let provider = CodexBarUsageProvider(
            providerID: .codex,
            environment: [:],
            upstreamFetch: { _, _ in
                ProviderFetchOutcome(result: .success(fetchResult), attempts: [])
            }
        )

        let snapshot = try await provider.fetchQuota(now: referenceNow).get()
        XCTAssertNil(snapshot.primaryWindow, "Synthetic placeholder windows must not render as 0% usage")
        XCTAssertEqual(snapshot.secondaryWindow?.usedRatio ?? -1, 0.35, accuracy: 0.0001)
        XCTAssertEqual(snapshot.extraUsage?.usedAmount, 12.5)
        XCTAssertEqual(snapshot.extraUsage?.monthlyLimit, 50)
        XCTAssertEqual(snapshot.credits?.balanceAmount, 42.25)
        XCTAssertEqual(snapshot.credits?.hasCredits, true)
    }

    func testErrorMappingClassifiesUpstreamErrorsAccurately() {
        XCTAssertEqual(
            CodexBarUsageProvider.mapError(ProviderFetchClassifiedError(kind: .missingCredential, message: "missing")),
            .credentialsMissing
        )
        XCTAssertEqual(
            CodexBarUsageProvider.mapError(ProviderFetchClassifiedError(kind: .authenticationExpired, message: "expired")),
            .tokenExpired
        )
        XCTAssertEqual(
            CodexBarUsageProvider.mapError(ProviderFetchClassifiedError(kind: .permissionDenied, message: "denied")),
            .unauthorized
        )
        XCTAssertEqual(
            CodexBarUsageProvider.mapError(ProviderFetchClassifiedError(kind: .rateLimited, message: "429", retryAfterSeconds: 8)),
            .rateLimited(retryAfter: 8)
        )
        XCTAssertEqual(
            CodexBarUsageProvider.mapError(AntigravityStatusProbeError.notRunning),
            .credentialsMissing
        )
    }

    func testOfflineFallbackSnapshotSurfacesUnderlyingLiveFailureInsteadOfDecodingFailure() async {
        let offlineUsage = UsageSnapshot(
            primary: nil,
            secondary: nil,
            extraRateWindows: [
                NamedRateWindow(
                    id: "antigravity-offline-conversations",
                    title: "Offline · 3 conversations",
                    window: RateWindow(usedPercent: 0, windowMinutes: nil, resetsAt: nil, resetDescription: nil),
                    usageKnown: false
                ),
            ],
            updatedAt: referenceNow
        )
        let fetchResult = ProviderFetchResult(
            usage: offlineUsage,
            credits: nil,
            dashboard: nil,
            sourceLabel: "offline",
            strategyID: "antigravity.offline",
            strategyKind: .localProbe,
            diagnostic: "Live Antigravity usage is unavailable; showing offline data. Antigravity is not running."
        )
        let provider = CodexBarUsageProvider(providerID: .antigravity, environment: [:]) { _, _ in
            ProviderFetchOutcome(
                result: .success(fetchResult),
                attempts: [
                    ProviderFetchAttempt(strategyID: "antigravity.app-local", kind: .localProbe, wasAvailable: true, errorDescription: "Antigravity is not running"),
                    ProviderFetchAttempt(strategyID: "antigravity.cli-https", kind: .cli, wasAvailable: false, errorDescription: nil),
                    ProviderFetchAttempt(strategyID: "antigravity.offline", kind: .localProbe, wasAvailable: true, errorDescription: nil),
                ]
            )
        }

        let result = await provider.fetchQuota(now: referenceNow)
        XCTAssertEqual(result, .failure(.credentialsMissing))
    }

    /// Verifies Antigravity inactive (100% remaining) windows reporting Unix epoch-0 reset timestamps
    /// normalize `resetsAt` to `nil` while preserving valid future reset timestamps on active windows.
    func testAntigravityEpochZeroResetTimestampsNormalizeToNil() async throws {
        let validReset = referenceNow.addingTimeInterval(41 * 60)
        let usage = UsageSnapshot(
            primary: nil,
            secondary: nil,
            tertiary: nil,
            extraRateWindows: [
                NamedRateWindow(
                    id: "antigravity-quota-summary-gemini",
                    title: "Gemini Models",
                    window: RateWindow(usedPercent: 83.4, windowMinutes: 300, resetsAt: validReset, resetDescription: nil),
                    usageKnown: true
                ),
                NamedRateWindow(
                    id: "antigravity-quota-summary-3p",
                    title: "Claude and GPT",
                    window: RateWindow(usedPercent: 0, windowMinutes: 300, resetsAt: Date(timeIntervalSince1970: 0), resetDescription: nil),
                    usageKnown: true
                ),
                NamedRateWindow(
                    id: "antigravity-quota-summary-3p-weekly",
                    title: "Claude/GPT weekly",
                    window: RateWindow(usedPercent: 0, windowMinutes: 10_080, resetsAt: Date(timeIntervalSince1970: -1), resetDescription: nil),
                    usageKnown: true
                ),
            ],
            updatedAt: referenceNow
        )

        let fetchResult = ProviderFetchResult(
            usage: usage,
            credits: nil,
            dashboard: nil,
            sourceLabel: "antigravity.app-local",
            strategyID: "antigravity.app-local",
            strategyKind: .localProbe
        )

        let provider = CodexBarUsageProvider(providerID: .antigravity, environment: [:]) { _, _ in
            ProviderFetchOutcome(result: .success(fetchResult), attempts: [])
        }

        let snapshot = try await provider.fetchQuota(now: referenceNow).get()
        XCTAssertEqual(snapshot.primaryWindow?.resetsAt, validReset)
        XCTAssertNil(snapshot.secondaryWindow?.resetsAt, "Unix epoch-0 sentinel must not leak as a 1970 reset date")
        XCTAssertEqual(snapshot.additionalWindows.count, 1)
        XCTAssertNil(snapshot.additionalWindows.first?.resetsAt, "Negative Unix sentinel must normalize to nil")
    }

    /// Verifies that when `CodexBarCore` populates both `primary`/`secondary` summary representatives
    /// and the full `antigravity-quota-summary-*` `extraRateWindows` buckets, duplicate summary rows
    /// are suppressed and only the four distinct family/cadence windows are emitted.
    func testAntigravityQuotaSummaryDeduplicatesPrimaryAndSecondaryRepresentatives() async throws {
        let gemini5hReset = referenceNow.addingTimeInterval(4 * 3_600)
        let geminiWeeklyReset = referenceNow.addingTimeInterval((6 * 24 + 23) * 3_600)
        let claude5hReset = referenceNow.addingTimeInterval((4 * 60 + 6) * 60)
        let claudeWeeklyReset = referenceNow.addingTimeInterval((6 * 24 + 3) * 3_600)

        let gemini5h = RateWindow(usedPercent: 11.7, windowMinutes: 300, resetsAt: gemini5hReset, resetDescription: nil)
        let geminiWeekly = RateWindow(usedPercent: 2.9, windowMinutes: 10_080, resetsAt: geminiWeeklyReset, resetDescription: nil)
        let claude5h = RateWindow(usedPercent: 15.2, windowMinutes: 300, resetsAt: claude5hReset, resetDescription: nil)
        let claudeWeekly = RateWindow(usedPercent: 44.6, windowMinutes: 10_080, resetsAt: claudeWeeklyReset, resetDescription: nil)

        let usage = UsageSnapshot(
            primary: gemini5h,
            secondary: claudeWeekly,
            tertiary: nil,
            extraRateWindows: [
                NamedRateWindow(id: "antigravity-quota-summary-gemini-5h", title: "Gemini 5-hour", window: gemini5h, usageKnown: true),
                NamedRateWindow(id: "antigravity-quota-summary-gemini-weekly", title: "Gemini weekly", window: geminiWeekly, usageKnown: true),
                NamedRateWindow(id: "antigravity-quota-summary-3p-5h", title: "Claude/GPT 5-hour", window: claude5h, usageKnown: true),
                NamedRateWindow(id: "antigravity-quota-summary-3p-weekly", title: "Claude/GPT weekly", window: claudeWeekly, usageKnown: true),
            ],
            updatedAt: referenceNow
        )

        let fetchResult = ProviderFetchResult(
            usage: usage,
            credits: nil,
            dashboard: nil,
            sourceLabel: "antigravity.app-local",
            strategyID: "antigravity.app-local",
            strategyKind: .localProbe
        )
        let provider = CodexBarUsageProvider(providerID: .antigravity, environment: [:]) { _, _ in
            ProviderFetchOutcome(result: .success(fetchResult), attempts: [])
        }

        let snapshot = try await provider.fetchQuota(now: referenceNow).get()
        let allWindows = [snapshot.primaryWindow, snapshot.secondaryWindow].compactMap(\.self) + snapshot.additionalWindows
        XCTAssertEqual(allWindows.map(\.title), [
            "Gemini 5-hour",
            "Gemini weekly",
            "Claude/GPT 5-hour",
            "Claude/GPT weekly",
        ])
        XCTAssertEqual(allWindows.count, 4)
    }
}
