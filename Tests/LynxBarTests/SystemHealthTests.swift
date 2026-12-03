import XCTest
@testable import LynxBar

final class SystemHealthTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testShortCPUSpikeDoesNotTriggerSustainedRule() {
        let input = healthyInput(cpu: points(value: 0.99, duration: 10))
        let summary = SystemHealthEvaluator.evaluate(input)

        XCTAssertEqual(summary.severity, .healthy)
        XCTAssertFalse(summary.issues.contains { $0.kind == .sustainedCPU })
    }

    func testThirtySecondHighCPUTriggersAttention() {
        let input = healthyInput(cpu: points(value: 0.86, duration: 30))
        let summary = SystemHealthEvaluator.evaluate(input)

        XCTAssertEqual(summary.severity, .attention)
        XCTAssertEqual(summary.issues.first?.kind, .sustainedCPU)
    }

    func testCriticalMemoryPressureWinsOverAttention() {
        var input = healthyInput(cpu: points(value: 0.86, duration: 30))
        input.memoryPressure = .critical
        let summary = SystemHealthEvaluator.evaluate(input)

        XCTAssertEqual(summary.severity, .critical)
        XCTAssertEqual(summary.issues.first?.kind, .memoryPressureCritical)
    }

    func testDiskAbsoluteAndFractionThresholds() {
        var attention = healthyInput(cpu: points(value: 0.2, duration: 30))
        attention.diskTotalBytes = 500 * 1_000_000_000
        attention.diskFreeBytes = 30 * 1_000_000_000
        XCTAssertEqual(SystemHealthEvaluator.evaluate(attention).issues.first?.kind, .lowDisk)

        var critical = attention
        critical.diskFreeBytes = 10 * 1_000_000_000
        XCTAssertEqual(
            SystemHealthEvaluator.evaluate(critical).issues.first?.kind,
            .criticalDisk
        )
    }

    func testUnknownSignalsRemainCollecting() {
        let summary = SystemHealthEvaluator.evaluate(SystemHealthInput(
            cpuHistory: [],
            memoryPressure: .unknown,
            diskFreeBytes: nil,
            diskTotalBytes: nil,
            hasPrimaryNetwork: nil,
            now: now
        ))

        XCTAssertEqual(summary.severity, .collecting)
        XCTAssertTrue(summary.issues.isEmpty)
    }

    func testPublicThermalStatesDetermineHealthWithoutNumericTemperature() {
        for (state, kind, severity) in [
            (SystemThermalState.fair, HealthIssueKind.thermalFair, HealthSeverity.attention),
            (.serious, .thermalSerious, .attention),
            (.critical, .thermalCritical, .critical),
        ] {
            var input = healthyInput(cpu: points(value: 0.2, duration: 30))
            input.thermalState = state
            let summary = SystemHealthEvaluator.evaluate(input)
            XCTAssertEqual(summary.severity, severity)
            XCTAssertEqual(summary.issues.map(\.kind), [kind])
            XCTAssertNil(summary.issues.first?.measuredValue)
        }
    }

    func testUnknownOrNominalThermalStateDoesNotCreateAnIssue() {
        for state in [SystemThermalState.unknown, .nominal] {
            var input = healthyInput(cpu: points(value: 0.2, duration: 30))
            input.thermalState = state
            XCTAssertTrue(SystemHealthEvaluator.evaluate(input).issues.isEmpty)
        }
    }

    func testSustainedCPUDoesNotFlickerBetweenSamplingTicksWhenDiskIsAlsoCritical() {
        let cpuSamples = points(value: 0.99, duration: 30)
        // Simulate wall-clock redraws occurring 0.5s, 2.2s, and 3.5s after the last 2s CPU sample.
        for lag in [0.0, 0.5, 2.2, 3.5] {
            var input = healthyInput(cpu: cpuSamples)
            input.diskTotalBytes = 500 * 1_000_000_000
            input.diskFreeBytes = 10 * 1_000_000_000
            input.now = now.addingTimeInterval(lag)

            let summary = SystemHealthEvaluator.evaluate(input)
            XCTAssertEqual(summary.issues.map(\.kind), [.criticalCPU, .criticalDisk], "Unexpected flicker at lag \(lag)s")
        }
    }

    func testStaleCPUHistoryBeyondFreshnessToleranceDoesNotTriggerSustainedRule() {
        var input = healthyInput(cpu: points(value: 0.99, duration: 30))
        input.now = now.addingTimeInterval(SystemHealthEvaluator.cpuFreshnessTolerance + 1)
        let summary = SystemHealthEvaluator.evaluate(input)
        XCTAssertFalse(summary.issues.contains { $0.kind == .criticalCPU || $0.kind == .sustainedCPU })
    }

    func testLowAndCriticalBatteryTriggerOnlyWhenDischargingAndNeverBlockReadiness() {
        // Discharging at 12% -> .lowBattery (.attention)
        var lowBattery = healthyInput(cpu: points(value: 0.2, duration: 30))
        lowBattery.batteryLevel = 0.12
        lowBattery.isBatteryOnAC = false
        let lowSummary = SystemHealthEvaluator.evaluate(lowBattery)
        XCTAssertEqual(lowSummary.severity, .attention)
        XCTAssertEqual(lowSummary.issues.map(\.kind), [.lowBattery])

        // Discharging at 4% -> .criticalBattery (.critical)
        var criticalBattery = healthyInput(cpu: points(value: 0.2, duration: 30))
        criticalBattery.batteryLevel = 0.04
        criticalBattery.isBatteryOnAC = false
        let criticalSummary = SystemHealthEvaluator.evaluate(criticalBattery)
        XCTAssertEqual(criticalSummary.severity, .critical)
        XCTAssertEqual(criticalSummary.issues.map(\.kind), [.criticalBattery])

        // Same 4% on AC power -> healthy (charging, no low-battery alert)
        var pluggedIn = criticalBattery
        pluggedIn.isBatteryOnAC = true
        let pluggedSummary = SystemHealthEvaluator.evaluate(pluggedIn)
        XCTAssertEqual(pluggedSummary.severity, .healthy)
        XCTAssertTrue(pluggedSummary.issues.isEmpty)

        // Desktop Mac (nil battery) -> healthy, never stuck in .collecting
        let desktop = healthyInput(cpu: points(value: 0.2, duration: 30))
        XCTAssertEqual(SystemHealthEvaluator.evaluate(desktop).severity, .healthy)
    }

    func testOptInAIQuotaLowAndAuthExpiredIssuesEvaluateWithoutBlockingReadiness() {
        var lowAI = healthyInput(cpu: points(value: 0.2, duration: 30))
        lowAI.aiLowestFreshRemainingRatio = 0.08
        let lowSummary = SystemHealthEvaluator.evaluate(lowAI)
        XCTAssertEqual(lowSummary.severity, .attention)
        XCTAssertEqual(lowSummary.issues.map(\.kind), [.lowAIQuota])

        var authExpired = healthyInput(cpu: points(value: 0.2, duration: 30))
        authExpired.aiAuthExpiredProviderCount = 1
        let authSummary = SystemHealthEvaluator.evaluate(authExpired)
        XCTAssertEqual(authSummary.severity, .attention)
        XCTAssertEqual(authSummary.issues.map(\.kind), [.aiAuthRequired])

        // Healthy AI quota (> 10%) creates no issue
        var healthyAI = healthyInput(cpu: points(value: 0.2, duration: 30))
        healthyAI.aiLowestFreshRemainingRatio = 0.45
        XCTAssertTrue(SystemHealthEvaluator.evaluate(healthyAI).issues.isEmpty)
    }

    @MainActor
    func testLiveFactoryRespectsAIOptInPinnedWindowTTLAndIgnoresTransientRateLimit() async {
        let suiteName = "LynxBarTests.SystemHealthLive.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        let settings = Settings(defaults: defaults)
        settings.claudeUsageEnabled = true
        settings.codexUsageEnabled = true
        settings.setPinnedAIWindowID("weekly7d", for: .claude)

        let anchor = now
        let claudeProvider = LiveHealthStubAIProvider(
            id: .claude,
            result: .success(AIProviderQuotaSnapshot(
                providerID: .claude,
                primaryWindow: AIQuotaWindow(id: "session5h", kind: .session5h, title: "5-hour session", usedRatio: 0.20, resetsAt: anchor.addingTimeInterval(3_600)),
                secondaryWindow: AIQuotaWindow(id: "weekly7d", kind: .weekly7d, title: "7-day weekly", usedRatio: 0.94, resetsAt: anchor.addingTimeInterval(86_400)),
                fetchedAt: anchor
            ))
        )
        let codexProvider = LiveHealthStubAIProvider(
            id: .codex,
            result: .failure(.rateLimited(retryAfter: 60))
        )
        let aiVM = AIUsageViewModel(
            settings: settings,
            providers: [.claude: claudeProvider, .codex: codexProvider],
            now: { anchor }
        )
        _ = await aiVM.performManualRefresh(for: .claude)
        _ = await aiVM.performManualRefresh(for: .codex)

        let interface = NetworkProvider.Interface(
            name: "en0",
            ipv4: "192.168.1.2",
            ipv6: nil,
            macAddress: nil,
            inBytes: 1_000,
            outBytes: 500,
            isPhysical: true,
            isUp: true,
            isRunning: true,
            isPrimary: true,
            kind: .wifi,
            localizedDisplayName: "Wi-Fi"
        )
        let liveInput = SystemHealthInput.live(
            cpuHistory: points(value: 0.2, duration: 30),
            memoryPressure: .normal,
            diskPrimaryVolume: DiskVolume(
                device: "/dev/disk3s1s1",
                name: "Macintosh HD",
                mountPoint: "/",
                fileSystem: "apfs",
                totalBytes: 500_000_000_000,
                freeBytes: 200_000_000_000
            ),
            networkSnapshot: NetworkSnapshot(interfaces: [interface], primaryInterface: interface),
            thermalState: .nominal,
            batterySnapshot: BatterySnapshot(availability: .available, level: 0.11, chargeState: .discharging, powerSource: .battery),
            hasObservedBatteryPowerState: true,
            aiUsage: aiVM,
            enabledAIProviders: settings.enabledAIUsageProviders,
            pinnedAIWindowIDs: settings.aiPinnedWindowIDs,
            aiRefreshInterval: settings.aiUsageRefreshInterval,
            now: anchor
        )
        let summary = SystemHealthEvaluator.evaluate(liveInput)
        // Pinned weekly7d has 6% remaining -> .lowAIQuota; discharging 11% -> .lowBattery; transient 429 does NOT emit .aiAuthRequired
        XCTAssertTrue(summary.issues.contains { $0.kind == .lowAIQuota })
        XCTAssertTrue(summary.issues.contains { $0.kind == .lowBattery })
        XCTAssertFalse(summary.issues.contains { $0.kind == .aiAuthRequired })
        // Core hardware alert (.lowBattery) MUST outrank opt-in AI alert (.lowAIQuota / .aiAuthRequired) at equal severity
        XCTAssertEqual(summary.issues.first?.kind, .lowBattery)

        var aiAndCoreAttention = healthyInput(cpu: points(value: 0.2, duration: 30))
        // 30 GB free on 500 GB volume (6%): exceeds critical thresholds (>5% and >10 GB), triggers .lowDisk (.attention)
        aiAndCoreAttention.diskFreeBytes = 30 * 1_000_000_000
        aiAndCoreAttention.aiLowestFreshRemainingRatio = 0.05
        aiAndCoreAttention.aiAuthExpiredProviderCount = 2
        let coreFirst = SystemHealthEvaluator.evaluate(aiAndCoreAttention)
        XCTAssertEqual(coreFirst.severity, .attention)
        XCTAssertEqual(coreFirst.issues.map(\.kind), [.lowDisk, .lowAIQuota, .aiAuthRequired])
    }

    private func healthyInput(cpu: [MetricPoint]) -> SystemHealthInput {
        SystemHealthInput(
            cpuHistory: cpu,
            memoryPressure: .normal,
            diskFreeBytes: 200 * 1_000_000_000,
            diskTotalBytes: 500 * 1_000_000_000,
            hasPrimaryNetwork: true,
            now: now
        )
    }

    private func points(value: Double, duration: Int) -> [MetricPoint] {
        stride(from: duration, through: 0, by: -2).map {
            MetricPoint(timestamp: now.addingTimeInterval(Double(-$0)), value: value)
        }
    }
}

private struct LiveHealthStubAIProvider: AIUsageProvider {
    let id: AIUsageProviderID
    let result: Result<AIProviderQuotaSnapshot, AIUsageFetchError>

    func fetchQuota(now: Date) async -> Result<AIProviderQuotaSnapshot, AIUsageFetchError> {
        result
    }
}
