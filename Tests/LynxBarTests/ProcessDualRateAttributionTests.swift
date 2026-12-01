import Foundation
import XCTest
@testable import LynxBar

/// 验证进程双速采样、后台轻量 CPU 归因、休眠间隙防护以及 `ScheduledRefreshCoordinator` 租约联动的行为契约。
@MainActor
final class ProcessDualRateAttributionTests: XCTestCase {
    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ initial: Date) {
            self.current = initial
        }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            current = current.addingTimeInterval(seconds)
        }
    }

    private actor ScriptedBackgroundProbe {
        struct Frame: Sendable {
            let raw: [ProcessProvider.RawProcess]
            let cpuTimes: [ProcessProvider.ProcessIdentity: UInt64]
        }

        private let frames: [Frame]
        private var index = 0
        private(set) var elevatedFlags: [Bool] = []
        private(set) var callCount = 0

        init(frames: [Frame]) {
            self.frames = frames
        }

        func sample(
            previous: [ProcessProvider.ProcessIdentity: UInt64],
            elevated: Bool
        ) -> (raw: [ProcessProvider.RawProcess], cpuTimes: [ProcessProvider.ProcessIdentity: UInt64]) {
            elevatedFlags.append(elevated)
            callCount += 1
            let currentIndex = min(index, max(0, frames.count - 1))
            index += 1
            let frame = frames[currentIndex]
            return (frame.raw, frame.cpuTimes)
        }
    }

    private func makeIsolatedSettings() -> (Settings, String) {
        let suiteName = "com.swnb.LynxBarTests.dualRateAttr.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (Settings(defaults: defaults), suiteName)
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// `buildAttributionDelta` 必须按最外层 `.app` 聚合 `libproc` 差值、积分跨用户 `/bin/ps` 系统进程，且不把无基线进程全生命周期时间算入本窗口。
    func testBuildAttributionDeltaCombinesLibprocDeltasAndCrossUserPSWithoutCountingLifetimeCPU() throws {
        let start = Date(timeIntervalSince1970: 2_200_000_000)
        let end = start.addingTimeInterval(30)
        let chromeMainID = ProcessProvider.ProcessIdentity(pid: 101, startTime: 1_000)
        let chromeHelperID = ProcessProvider.ProcessIdentity(pid: 102, startTime: 1_001)
        let freshCLIID = ProcessProvider.ProcessIdentity(pid: 201, startTime: 2_000)

        let raw: [ProcessProvider.RawProcess] = [
            ProcessProvider.RawProcess(
                identity: chromeMainID,
                name: "Google Chrome",
                cpuTimeNs: 40_000_000_000,
                prevCpuTimeNs: 10_000_000_000, // +30s CPU
                memoryBytes: 500_000_000,
                executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
            ),
            ProcessProvider.RawProcess(
                identity: chromeHelperID,
                name: "Google Chrome Helper (Renderer)",
                cpuTimeNs: 25_000_000_000,
                prevCpuTimeNs: 5_000_000_000, // +20s CPU
                memoryBytes: 300_000_000,
                executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
            ),
            ProcessProvider.RawProcess(
                pid: 88,
                identity: nil,
                name: "WindowServer",
                cpuTimeNs: 0,
                prevCpuTimeNs: nil,
                memoryBytes: 200_000_000,
                actionIdentity: nil,
                instantCPUUsage: 0.10 // 10% of 10 cores over 30s = 30s CPU
            ),
            ProcessProvider.RawProcess(
                identity: freshCLIID,
                name: "fresh-cli",
                cpuTimeNs: 900_000_000_000,
                prevCpuTimeNs: nil, // 无基线且无 ps 瞬时值，绝不能计入 900s
                memoryBytes: 50_000_000,
                instantCPUUsage: nil,
                executablePath: "/usr/local/bin/fresh-cli"
            ),
        ]

        let delta = try XCTUnwrap(
            ProcessProvider.buildAttributionDelta(
                from: raw,
                start: start,
                end: end,
                cores: 10,
                bundleMetadataProvider: { _ in
                    AppBundleMetadata(bundleIdentifier: "com.google.Chrome", displayName: "Google Chrome")
                }
            )
        )

        XCTAssertEqual(delta.contributions.count, 2)
        XCTAssertEqual(delta.contributions[0].displayName, "Google Chrome")
        XCTAssertEqual(delta.contributions[0].cpuTimeNs, 50_000_000_000)
        XCTAssertEqual(delta.contributions[0].processCount, 2)

        XCTAssertEqual(delta.contributions[1].displayName, "WindowServer")
        XCTAssertEqual(delta.contributions[1].key.kind, .systemDaemon)
        XCTAssertEqual(delta.contributions[1].cpuTimeNs, 30_000_000_000)
        XCTAssertEqual(delta.totalTrackedCPUTimeNs, 80_000_000_000)
    }

    /// 后台 `.scheduled` 模式须传递高载门控标志、写入归因历史且跳过超长休眠跨度，不伪造覆盖时长。
    func testBackgroundScheduledModeRecordsAttributionRespectsElevationAndSkipsSleepGaps() async {
        let (settings, suiteName) = makeIsolatedSettings()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        settings.cpuAttributionInterval = .thirtySeconds

        let store = MetricHistoryStore(fileURL: nil)
        let start = Date(timeIntervalSince1970: 2_300_000_000)
        let clock = ClockBox(start)
        let appID = ProcessProvider.ProcessIdentity(pid: 505, startTime: 9_000)
        let execPath = "/Applications/Xcode.app/Contents/MacOS/Xcode"

        let frames: [ScriptedBackgroundProbe.Frame] = [
            // Frame 1: 建立基线（t = 0）
            .init(
                raw: [
                    ProcessProvider.RawProcess(
                        identity: appID,
                        name: "Xcode",
                        cpuTimeNs: 10_000_000_000,
                        prevCpuTimeNs: nil,
                        memoryBytes: 800_000_000,
                        executablePath: execPath
                    ),
                ],
                cpuTimes: [appID: 10_000_000_000]
            ),
            // Frame 2: 正常 30s 间隔（t = +30s，消耗 +15s CPU）
            .init(
                raw: [
                    ProcessProvider.RawProcess(
                        identity: appID,
                        name: "Xcode",
                        cpuTimeNs: 25_000_000_000,
                        prevCpuTimeNs: 10_000_000_000,
                        memoryBytes: 800_000_000,
                        executablePath: execPath
                    ),
                ],
                cpuTimes: [appID: 25_000_000_000]
            ),
            // Frame 3: 模拟休眠 2 小时后醒来（t = +7230s，必须跳过该跨度防止把睡眠当观测）
            .init(
                raw: [
                    ProcessProvider.RawProcess(
                        identity: appID,
                        name: "Xcode",
                        cpuTimeNs: 26_000_000_000,
                        prevCpuTimeNs: 25_000_000_000,
                        memoryBytes: 800_000_000,
                        executablePath: execPath
                    ),
                ],
                cpuTimes: [appID: 26_000_000_000]
            ),
        ]
        let probe = ScriptedBackgroundProbe(frames: frames)
        final class TestStepState: @unchecked Sendable {
            private let lock = NSLock()
            private var sleepCount = 0
            private var elevated = false

            func nextSleep() -> Int {
                lock.lock()
                defer { lock.unlock() }
                sleepCount += 1
                return sleepCount
            }

            func setElevated(_ value: Bool) {
                lock.lock()
                defer { lock.unlock() }
                elevated = value
            }

            func isElevated() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return elevated
            }
        }
        let stepState = TestStepState()

        let viewModel = ProcessViewModel(
            settings: settings,
            sleeper: { interval in
                let step = stepState.nextSleep()
                if step == 1 {
                    clock.advance(by: interval) // +30s
                } else if step == 2 {
                    stepState.setElevated(true)
                    clock.advance(by: 7_200) // 模拟 2 小时休眠
                } else {
                    throw CancellationError()
                }
            },
            now: { clock.now() },
            applicationResolver: { _ in nil },
            historyStore: store,
            backgroundSampler: { prev, elevated in
                await probe.sample(previous: prev, elevated: elevated)
            },
            isSystemCPUElevated: { stepState.isElevated() }
        )

        viewModel.setSamplingMode(.scheduled)
        let done = await waitUntil { await probe.callCount >= 3 }
        viewModel.stopSampling()

        XCTAssertTrue(done)
        // 后台模式不得填充 UI 瞬时表，保持低开销。
        XCTAssertTrue(viewModel.byCpu.isEmpty)
        let elevatedFlags = await probe.elevatedFlags
        XCTAssertEqual(elevatedFlags, [false, false, true])

        // 校验 5h 窗口（覆盖 t=30s 与 t=7230s）：只应记录了正常的 30 秒观测，2 小时休眠不得被计入。
        let ranking = await store.queryCPUAttribution(range: .fiveHours, now: clock.now(), limit: 10)
        XCTAssertEqual(ranking.observedDuration, 30, accuracy: 0.1)
        XCTAssertEqual(ranking.entries.count, 1)
        XCTAssertEqual(ranking.entries[0].cpuSeconds, 15, accuracy: 0.1)
    }

    /// 切到 `.live` 档位后，`recentAppsRanking` 必须标注已退出应用为离线、仍在运行应用为在线，并发布聚合后的 `liveAppsByCpu`。
    func testLiveModeEnrichesRecentRankingWithRunningAndExitedStatus() async {
        let (settings, suiteName) = makeIsolatedSettings()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let store = MetricHistoryStore(fileURL: nil)
        let now = Date(timeIntervalSince1970: 2_400_000_000)
        let runningKey = AppAttributionKey(rawKey: "exec:/usr/local/bin/worker-live", kind: .commandLine)
        let exitedKey = AppAttributionKey(rawKey: "exec:/usr/local/bin/worker-exited", kind: .commandLine)

        await store.recordCPUAttribution(
            CPUAttributionDelta(
                start: now.addingTimeInterval(-60),
                end: now.addingTimeInterval(-2),
                logicalCores: 8,
                contributions: [
                    AppCPUDeltaContribution(
                        key: exitedKey,
                        displayName: "worker-exited",
                        bundlePath: nil,
                        cpuTimeNs: 90_000_000_000,
                        instantRatio: 0.30,
                        processCount: 1
                    ),
                    AppCPUDeltaContribution(
                        key: runningKey,
                        displayName: "worker-live",
                        bundlePath: nil,
                        cpuTimeNs: 40_000_000_000,
                        instantRatio: 0.15,
                        processCount: 2
                    ),
                ],
                totalTrackedCPUTimeNs: 130_000_000_000
            )
        )

        let id1 = ProcessProvider.ProcessIdentity(pid: 801, startTime: 500)
        let id2 = ProcessProvider.ProcessIdentity(pid: 802, startTime: 501)
        let liveRaw: [ProcessProvider.RawProcess] = [
            ProcessProvider.RawProcess(
                identity: id1,
                name: "worker-live",
                cpuTimeNs: 1_000,
                prevCpuTimeNs: nil,
                memoryBytes: 100_000_000,
                instantCPUUsage: 0.12,
                executablePath: "/usr/local/bin/worker-live"
            ),
            ProcessProvider.RawProcess(
                identity: id2,
                name: "worker-live",
                cpuTimeNs: 2_000,
                prevCpuTimeNs: nil,
                memoryBytes: 80_000_000,
                instantCPUUsage: 0.08,
                executablePath: "/usr/local/bin/worker-live"
            ),
        ]

        let viewModel = ProcessViewModel(
            settings: settings,
            sampler: { _ in (liveRaw, [id1: 1_000, id2: 2_000]) },
            sleeper: { _ in throw CancellationError() },
            now: { now },
            applicationResolver: { _ in nil },
            historyStore: store
        )

        viewModel.setSamplingMode(.live)
        let ready = await waitUntil {
            !viewModel.liveAppsByCpu.isEmpty && viewModel.recentAppsRanking.entries.count == 2
        }
        viewModel.stopSampling()

        XCTAssertTrue(ready)
        XCTAssertEqual(viewModel.liveAppsByCpu.count, 1)
        XCTAssertEqual(viewModel.liveAppsByCpu[0].displayName, "worker-live")
        XCTAssertEqual(viewModel.liveAppsByCpu[0].processCount, 2)
        XCTAssertEqual(viewModel.liveAppsByCpu[0].cpuUsage ?? 0, 0.20, accuracy: 0.001)

        let exitedEntry = viewModel.recentAppsRanking.entries.first { $0.key == exitedKey }
        let liveEntry = viewModel.recentAppsRanking.entries.first { $0.key == runningKey }
        XCTAssertEqual(exitedEntry?.isRunningNow, false)
        XCTAssertEqual(exitedEntry?.activeProcesses.isEmpty, true)
        XCTAssertEqual(liveEntry?.isRunningNow, true)
        XCTAssertEqual(liveEntry?.activeProcesses.count, 2)
    }

    /// `ScheduledRefreshCoordinator` 默认为 `.cpuAttribution` 持有 30s 后台租约，改为 `.off` 立即释放，非法持久值回落默认档位。
    func testScheduledRefreshCoordinatorManagesCPUAttributionLeaseAndSettingsValidation() {
        let (settings, suiteName) = makeIsolatedSettings()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(settings.cpuAttributionInterval, .thirtySeconds)
        settings.cpuAttributionInterval = .sixHours // 不在允许档位内，须回落默认 `.thirtySeconds`
        XCTAssertEqual(settings.cpuAttributionInterval, .thirtySeconds)

        let demand = MonitoringDemandCoordinator()
        let scheduler = ScheduledRefreshCoordinator(
            settings: settings,
            demandCoordinator: demand,
            wakeSettleDelay: 0
        )

        scheduler.start()
        XCTAssertTrue(scheduler.isLeaseActive(for: .cpuAttribution))
        XCTAssertEqual(demand.samplingMode(for: .process), .scheduled)

        settings.cpuAttributionInterval = .off
        XCTAssertFalse(scheduler.isLeaseActive(for: .cpuAttribution))
        XCTAssertEqual(demand.samplingMode(for: .process), .stopped)

        settings.cpuAttributionInterval = .oneMinute
        XCTAssertTrue(scheduler.isLeaseActive(for: .cpuAttribution))
        XCTAssertEqual(demand.samplingMode(for: .process), .scheduled)

        scheduler.invalidate()
        XCTAssertEqual(demand.samplingMode(for: .process), .stopped)
    }
}
