import AppKit
import SwiftUI
import XCTest
@testable import LynxBar

/// 验证 P1-A Overview 升级：网络健康行实时速率格式化、隐藏 Tab 返回条检测、AI 配额窗口短标及 3 服务商并发异常布局约束。
final class OverviewP1ATests: XCTestCase {
    private let sampleInterface = NetworkProvider.Interface(
        name: "en0",
        ipv4: "192.168.1.5",
        ipv6: nil,
        macAddress: nil,
        inBytes: 1_000,
        outBytes: 1_000,
        isPhysical: true,
        isUp: true,
        isRunning: true,
        isPrimary: true,
        kind: .wifi
    )

    func testOverviewNetworkSummaryFormatterCoversUnavailableIdleAndDirectionalRates() {
        let unavailable = OverviewNetworkSummaryFormatter.format(
            primaryInterface: nil,
            downloadBytesPerSecond: 5_000_000,
            uploadBytesPerSecond: 1_000_000
        )
        XCTAssertEqual(unavailable.text, NSLocalizedString("Unavailable", comment: ""))
        XCTAssertFalse(unavailable.isLive)

        let idle = OverviewNetworkSummaryFormatter.format(
            primaryInterface: sampleInterface,
            downloadBytesPerSecond: 999,
            uploadBytesPerSecond: .nan
        )
        XCTAssertEqual(idle.text, NSLocalizedString("Idle", comment: ""))
        XCTAssertTrue(idle.isLive)

        let negativeIdle = OverviewNetworkSummaryFormatter.format(
            primaryInterface: sampleInterface,
            downloadBytesPerSecond: -500,
            uploadBytesPerSecond: 0
        )
        XCTAssertEqual(negativeIdle.text, NSLocalizedString("Idle", comment: ""))
        XCTAssertTrue(negativeIdle.isLive)

        let downloadOnly = OverviewNetworkSummaryFormatter.format(
            primaryInterface: sampleInterface,
            downloadBytesPerSecond: 1_200_000,
            uploadBytesPerSecond: 200
        )
        XCTAssertEqual(downloadOnly.text, "↓1.2M")
        XCTAssertTrue(downloadOnly.isLive)

        let uploadOnly = OverviewNetworkSummaryFormatter.format(
            primaryInterface: sampleInterface,
            downloadBytesPerSecond: 0,
            uploadBytesPerSecond: 420_000
        )
        XCTAssertEqual(uploadOnly.text, "↑420K")
        XCTAssertTrue(uploadOnly.isLive)

        let dualDirection = OverviewNetworkSummaryFormatter.format(
            primaryInterface: sampleInterface,
            downloadBytesPerSecond: 1_200_000,
            uploadBytesPerSecond: 84_000
        )
        XCTAssertEqual(dualDirection.text, "↓1.2M ↑84K")
        XCTAssertTrue(dualDirection.isLive)

        let gigabit = OverviewNetworkSummaryFormatter.format(
            primaryInterface: sampleInterface,
            downloadBytesPerSecond: 2_500_000_000,
            uploadBytesPerSecond: 12_000_000
        )
        XCTAssertEqual(gigabit.text, "↓2.5G ↑12M")
        XCTAssertTrue(gigabit.isLive)
    }

    @MainActor
    func testDashboardHiddenSectionReturnBarDetection() {
        let visible: [DashboardSection] = [.overview, .cpu, .memory, .disk]

        XCTAssertFalse(DashboardView.isSectionHiddenFromDock(selection: .overview, visibleSections: []))
        XCTAssertFalse(DashboardView.isSectionHiddenFromDock(selection: .settings, visibleSections: visible))
        XCTAssertFalse(DashboardView.isSectionHiddenFromDock(selection: .cpu, visibleSections: visible))
        XCTAssertTrue(DashboardView.isSectionHiddenFromDock(selection: .network, visibleSections: visible))
        XCTAssertTrue(DashboardView.isSectionHiddenFromDock(selection: .aiUsage, visibleSections: visible))
    }

    func testAIQuotaWindowCompactTagsMatchProductSpec() {
        XCTAssertEqual(AIQuotaWindow.Kind.session5h.compactTag, "5h")
        XCTAssertEqual(AIQuotaWindow.Kind.weekly7d.compactTag, "7d")
        XCTAssertEqual(AIQuotaWindow.Kind.weeklyModelSpecific.compactTag, "7d")
        XCTAssertEqual(AIQuotaWindow.Kind.codeReview.compactTag, "CR")
        XCTAssertEqual(AIQuotaWindow.Kind.modelQuota.compactTag, "M")
    }

    @MainActor
    func testOverviewAIQuotaRowFits420x36EvenWithThreeSimultaneousStaleErrors() async {
        let originalClaude = Settings.shared.claudeUsageEnabled
        let originalCodex = Settings.shared.codexUsageEnabled
        let originalAntigravity = Settings.shared.antigravityUsageEnabled
        defer {
            Settings.shared.claudeUsageEnabled = originalClaude
            Settings.shared.codexUsageEnabled = originalCodex
            Settings.shared.antigravityUsageEnabled = originalAntigravity
        }

        let clock = OverviewTestClock(Date(timeIntervalSince1970: 1_760_000_000))
        let now = clock.now()
        let claudeProvider = SequencedOverviewAIProvider(
            id: .claude,
            results: [
                .success(makeSnapshot(id: .claude, kind: .session5h, used: 0.22, now: now)),
                .failure(.rateLimited(retryAfter: 60)),
            ]
        )
        let codexProvider = SequencedOverviewAIProvider(
            id: .codex,
            results: [
                .success(makeSnapshot(id: .codex, kind: .weekly7d, used: 0.45, now: now)),
                .failure(.rateLimited(retryAfter: 60)),
            ]
        )
        let antigravityProvider = SequencedOverviewAIProvider(
            id: .antigravity,
            results: [
                .success(makeSnapshot(id: .antigravity, kind: .modelQuota, used: 0.15, now: now)),
                .failure(.rateLimited(retryAfter: 60)),
            ]
        )

        let aiUsage = AIUsageViewModel(
            settings: Settings.shared,
            providers: [
                .claude: claudeProvider,
                .codex: codexProvider,
                .antigravity: antigravityProvider,
            ],
            sleeper: { _ in try await Task.sleep(for: .seconds(600)) },
            now: { clock.now() }
        )
        defer { aiUsage.stopSampling() }

        Settings.shared.claudeUsageEnabled = true
        Settings.shared.codexUsageEnabled = true
        Settings.shared.antigravityUsageEnabled = true

        // 首次刷新写入有效快照，推进时钟越过手动刷新节流后再触发全员并发异常（保留旧快照 + lastError != nil）。
        _ = await aiUsage.performManualRefresh()
        clock.advance(by: 15)
        _ = await aiUsage.performManualRefresh()

        for id in AIUsageProviderID.allCases {
            XCTAssertNotNil(aiUsage.providerStates[id]?.currentSnapshot)
            XCTAssertNotNil(aiUsage.providerStates[id]?.lastError)
        }

        let row = OverviewAIQuotaRow(aiUsage: aiUsage, selection: .constant(.overview))
            .padding(.horizontal, 10)
            .frame(width: 420)
        let host = NSHostingView(rootView: row)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 60),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.close()
        }
        host.layoutSubtreeIfNeeded()

        XCTAssertLessThanOrEqual(host.fittingSize.width, 420.5)
        XCTAssertLessThanOrEqual(host.fittingSize.height, OverviewLayoutMetrics.aiQuotaRowHeight + 0.5)
    }

    @MainActor
    func testDashboardWithHiddenTabReturnBarFits420x600() {
        let originalNetworkEnabled = Settings.shared.networkEnabled
        defer { Settings.shared.networkEnabled = originalNetworkEnabled }
        Settings.shared.networkEnabled = false

        let store = MetricHistoryStore(fileURL: nil)
        let dashboard = DashboardView(
            cpu: CPUViewModel(settings: .shared, historyStore: store),
            memory: MemoryViewModel(settings: .shared, historyStore: store),
            disk: DiskViewModel(settings: .shared, historyStore: store),
            network: NetworkViewModel(settings: .shared, historyStore: store),
            gpu: GPUViewModel(settings: .shared),
            battery: BatteryViewModel(settings: .shared),
            process: ProcessViewModel(settings: .shared, historyStore: store),
            thermal: ThermalViewModel(settings: .shared),
            accessoryPower: AccessoryPowerViewModel(settings: .shared),
            aiUsage: AIUsageViewModel(settings: .shared),
            initialSelection: .network
        )
        let host = NSHostingView(rootView: dashboard)
        let size = host.fittingSize
        XCTAssertLessThanOrEqual(size.width, 420.5)
        XCTAssertLessThanOrEqual(size.height, 600.5)
    }

    private func makeSnapshot(
        id: AIUsageProviderID,
        kind: AIQuotaWindow.Kind,
        used: Double,
        now: Date
    ) -> AIProviderQuotaSnapshot {
        AIProviderQuotaSnapshot(
            providerID: id,
            primaryWindow: AIQuotaWindow(
                id: "primary",
                kind: kind,
                title: "Window",
                usedRatio: used,
                resetsAt: now.addingTimeInterval(3_600)
            ),
            secondaryWindow: nil,
            additionalWindows: [],
            extraUsage: nil,
            planLabel: "Pro",
            fetchedAt: now
        )
    }
}

private actor SequencedOverviewAIProvider: AIUsageProvider {
    nonisolated let id: AIUsageProviderID
    private let results: [Result<AIProviderQuotaSnapshot, AIUsageFetchError>]
    private var cursor = 0

    init(id: AIUsageProviderID, results: [Result<AIProviderQuotaSnapshot, AIUsageFetchError>]) {
        self.id = id
        self.results = results
    }

    func fetchQuota(now: Date) async -> Result<AIProviderQuotaSnapshot, AIUsageFetchError> {
        let index = min(cursor, max(0, results.count - 1))
        cursor += 1
        return results[index]
    }
}

private final class OverviewTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}
