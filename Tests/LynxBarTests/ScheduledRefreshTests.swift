import AppKit
import Foundation
import XCTest
@testable import LynxBar

/// 统一后台定时更新框架、双速采样与各模块周期配置的离线单元测试。
@MainActor
final class ScheduledRefreshTests: XCTestCase {
    private final class TestDemandOwner: MonitoringDemandOwner {}

    private final class SpyWakeRefreshable: ScheduledWakeRefreshable {
        private(set) var wakeRefreshCount = 0
        func refreshAfterSystemWakeIfDue() {
            wakeRefreshCount += 1
        }
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.swnb.LynxBarTests.scheduledRefresh.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func makeAISnapshot(at date: Date, usedRatio: Double = 0.25) -> AIProviderQuotaSnapshot {
        AIProviderQuotaSnapshot(
            providerID: .claude,
            primaryWindow: AIQuotaWindow(
                id: "five_hour",
                kind: .session5h,
                title: "5-hour session",
                usedRatio: usedRatio,
                resetsAt: date.addingTimeInterval(3_600)
            ),
            secondaryWindow: nil,
            additionalWindows: [],
            extraUsage: nil,
            planLabel: "Pro",
            fetchedAt: date
        )
    }

    // MARK: - MonitoringDemandCoordinator Dual-Rate & Background Lease

    /// 验证 `.scheduledRefresh` 租约在隐藏弹窗和切换 Tab 时保持模块活跃，并正确在 `.scheduled` 与 `.live` 间切档。
    func testScheduledRefreshLeaseSurvivesPanelCloseAndTabSwitch() {
        let coordinator = MonitoringDemandCoordinator()
        var demandEdges: [Bool] = []
        var modeTransitions: [SamplingMode] = []

        coordinator.onDemandChange = { module, isDemanded in
            if module == .aiUsage {
                demandEdges.append(isDemanded)
            }
        }
        coordinator.onSamplingModeChange = { module, mode in
            if module == .aiUsage {
                modeTransitions.append(mode)
            }
        }

        let backgroundOwner = TestDemandOwner()
        let panelOwner = TestDemandOwner()

        let bgToken = coordinator.acquire(module: .aiUsage, reason: .scheduledRefresh, owner: backgroundOwner)
        XCTAssertEqual(coordinator.samplingMode(for: .aiUsage), .scheduled)
        XCTAssertEqual(demandEdges, [true])
        XCTAssertEqual(modeTransitions, [.scheduled])

        // 打开 AI 面板 -> 升档为 `.live`，但不重复触发 `onDemandChange`。
        let panelToken = coordinator.acquire(module: .aiUsage, reason: .panel(.aiUsage), owner: panelOwner)
        XCTAssertEqual(coordinator.samplingMode(for: .aiUsage), .live)
        XCTAssertEqual(demandEdges, [true])
        XCTAssertEqual(modeTransitions, [.scheduled, .live])

        // 隐藏窗口或切走 Tab -> 释放 `.panel`，模块回落 `.scheduled` 且绝不触发 stopSampling。
        panelToken.cancel()
        XCTAssertEqual(coordinator.samplingMode(for: .aiUsage), .scheduled)
        XCTAssertEqual(coordinator.demandCount(for: .aiUsage), 1)
        XCTAssertEqual(demandEdges, [true])
        XCTAssertEqual(modeTransitions, [.scheduled, .live, .scheduled])

        // 关闭后台定时租约 -> 真正停采。
        bgToken.cancel()
        XCTAssertEqual(coordinator.samplingMode(for: .aiUsage), .stopped)
        XCTAssertEqual(demandEdges, [true, false])
        XCTAssertEqual(modeTransitions, [.scheduled, .live, .scheduled, .stopped])
    }

    // MARK: - ScheduledRefreshCoordinator

    /// 验证协调器严格遵守隐私开关、周期配置与系统唤醒补采，并在 `invalidate()` 后彻底释放租约。
    func testScheduledRefreshCoordinatorPrivacyGatingAndWakeRefresh() async {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        let demandCoordinator = MonitoringDemandCoordinator()
        let wakeSpy = SpyWakeRefreshable()
        let center = NotificationCenter()

        let scheduler = ScheduledRefreshCoordinator(
            settings: settings,
            demandCoordinator: demandCoordinator,
            wakeRefreshables: [wakeSpy],
            wakeNotificationCenter: center,
            wakeSettleDelay: 0
        )

        scheduler.start()
        XCTAssertFalse(scheduler.isLeaseActive(for: .aiUsage))
        XCTAssertFalse(scheduler.isLeaseActive(for: .battery))
        XCTAssertFalse(scheduler.isLeaseActive(for: .gpu))
        XCTAssertTrue(scheduler.isLeaseActive(for: .diskActivity))
        XCTAssertEqual(demandCoordinator.samplingMode(for: .diskActivity), .scheduled)
        XCTAssertEqual(demandCoordinator.demandCount(for: .aiUsage), 0)

        // 关闭后台磁盘活动历史 -> 释放 `.diskActivity` 后台租约；重新开启 5m -> 恢复 `.scheduled`。
        settings.diskActivityBackgroundInterval = .off
        XCTAssertFalse(scheduler.isLeaseActive(for: .diskActivity))
        XCTAssertEqual(demandCoordinator.samplingMode(for: .diskActivity), .stopped)
        settings.diskActivityBackgroundInterval = .fiveMinutes
        XCTAssertTrue(scheduler.isLeaseActive(for: .diskActivity))
        XCTAssertEqual(demandCoordinator.samplingMode(for: .diskActivity), .scheduled)

        // 开启 Codex 且默认 AI 刷新间隔为 5 分钟 -> 自动持有 `.aiUsage` 后台租约。
        settings.codexUsageEnabled = true
        XCTAssertTrue(scheduler.isLeaseActive(for: .aiUsage))
        XCTAssertEqual(demandCoordinator.samplingMode(for: .aiUsage), .scheduled)

        // 将 AI 刷新间隔设为 `.off`（仅打开时刷新）-> 立即释放后台租约。
        settings.aiUsageRefreshInterval = .off
        XCTAssertFalse(scheduler.isLeaseActive(for: .aiUsage))
        XCTAssertEqual(demandCoordinator.samplingMode(for: .aiUsage), .stopped)

        // 切回 15 分钟并启用 Battery / GPU 后台低频更新。
        settings.aiUsageRefreshInterval = .fifteenMinutes
        settings.batteryBackgroundRefreshInterval = .fiveMinutes
        settings.gpuBackgroundRefreshInterval = .fifteenMinutes
        XCTAssertTrue(scheduler.isLeaseActive(for: .aiUsage))
        XCTAssertTrue(scheduler.isLeaseActive(for: .battery))
        XCTAssertTrue(scheduler.isLeaseActive(for: .gpu))
        XCTAssertEqual(demandCoordinator.samplingMode(for: .battery), .scheduled)
        XCTAssertEqual(demandCoordinator.samplingMode(for: .gpu), .scheduled)

        // 系统唤醒通知应触发补采回调。
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitUntil("系统唤醒通知应触发 wakeRefreshables 补采") {
            wakeSpy.wakeRefreshCount == 1
        }

        // 注销协调器后释放全部后台租约并停止响应唤醒。
        scheduler.invalidate()
        XCTAssertEqual(demandCoordinator.samplingMode(for: .aiUsage), .stopped)
        XCTAssertEqual(demandCoordinator.samplingMode(for: .battery), .stopped)
        XCTAssertEqual(demandCoordinator.samplingMode(for: .gpu), .stopped)
        XCTAssertEqual(demandCoordinator.samplingMode(for: .diskActivity), .stopped)

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(wakeSpy.wakeRefreshCount, 1)
    }

    // MARK: - AIUsageViewModel Cadence, Off-On-Open & Wake Catch-up

    /// 验证 AI 定时更新设为 `.off` 时：打开页面刷新一次（带 60s 冷却节流），且不启动后台周期循环。
    func testAIUsageOffModeRefreshesOnceOnOpenWithCooldownAndNoPollingLoop() async {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.claudeUsageEnabled = true
        settings.aiUsageRefreshInterval = .off

        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = LockedClock(start)
        let first = makeAISnapshot(at: start, usedRatio: 0.20)
        let second = makeAISnapshot(at: start.addingTimeInterval(65), usedRatio: 0.35)
        let provider = ScriptedAIProvider(results: [.success(first), .success(second)])
        let sleeper = RecordingSleeper()

        let viewModel = AIUsageViewModel(
            settings: settings,
            provider: provider,
            sleeper: { try await sleeper.sleep($0) },
            now: { clock.now() }
        )
        defer { viewModel.stopSampling() }

        // 首次打开：应立即拉取最新数据，但结束后不再进入周期休眠。
        viewModel.startSampling()
        await waitUntil("`.off` 模式首次打开必须拉取一次最新数据") {
            viewModel.state == .loaded(first)
        }
        try? await Task.sleep(for: .milliseconds(30))
        let delaysAfterFirst = await sleeper.delays
        XCTAssertTrue(delaysAfterFirst.isEmpty, "`.off` 模式不得在拉取完成后启动后台定时循环")
        viewModel.stopSampling()

        // 30 秒内再次打开：受 60 秒冷却节流保护，直接复用缓存不重复请求。
        clock.set(start.addingTimeInterval(30))
        viewModel.startSampling()
        try? await Task.sleep(for: .milliseconds(30))
        let callsWithinCooldown = await provider.callCount
        XCTAssertEqual(callsWithinCooldown, 1)
        XCTAssertEqual(viewModel.state, .loaded(first))
        viewModel.stopSampling()

        // 超过 60 秒冷却后再次打开：刷新一次拿最新数据。
        clock.set(start.addingTimeInterval(65))
        viewModel.startSampling()
        await waitUntil("超过冷却窗口再次打开时应刷新最新数据") {
            viewModel.state == .loaded(second)
        }
        let callsAfterCooldown = await provider.callCount
        XCTAssertEqual(callsAfterCooldown, 2)
    }

    /// 验证 AI 自定义周期（1m / 15m）、实时切频平滑重算、动态菜单栏 TTL 以及唤醒补采。
    func testAIUsageConfigurableIntervalDynamicTTLAndWakeCatchUp() async {
        XCTAssertEqual(AIUsageViewModel.menuBarTTL(for: .oneMinute), 900)
        XCTAssertEqual(AIUsageViewModel.menuBarTTL(for: .fiveMinutes), 900)
        XCTAssertEqual(AIUsageViewModel.menuBarTTL(for: .fifteenMinutes), 2_700)
        XCTAssertEqual(AIUsageViewModel.menuBarTTL(for: .oneHour), 10_800)
        XCTAssertEqual(AIUsageViewModel.effectiveCooldownInterval(for: .oneMinute), 30)
        XCTAssertEqual(AIUsageViewModel.effectiveCooldownInterval(for: .fiveMinutes), 60)

        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.claudeUsageEnabled = true
        settings.aiUsageRefreshInterval = .fifteenMinutes

        let start = Date(timeIntervalSince1970: 1_760_010_000)
        let clock = LockedClock(start)
        let snap1 = makeAISnapshot(at: start, usedRatio: 0.15)
        let snap2 = makeAISnapshot(at: start.addingTimeInterval(120), usedRatio: 0.25)
        let snap3 = makeAISnapshot(at: start.addingTimeInterval(200), usedRatio: 0.35)
        let provider = ScriptedAIProvider(results: [.success(snap1), .success(snap2), .success(snap3)])
        let sleeper = RecordingSleeper()

        let viewModel = AIUsageViewModel(
            settings: settings,
            provider: provider,
            sleeper: { try await sleeper.sleep($0) },
            now: { clock.now() }
        )
        defer { viewModel.stopSampling() }

        viewModel.startSampling()
        await waitUntil("首次拉取完成并按 15 分钟周期等待") {
            let count = await sleeper.delays.count
            return viewModel.state == .loaded(snap1) && count == 1
        }
        let firstDelays = await sleeper.delays
        XCTAssertEqual(firstDelays[0], 900, accuracy: 0.001)

        // 过了 2 分钟后把周期切短到 1 分钟 -> 已超新周期，立即触发一次刷新并按 60s 周期等待。
        clock.set(start.addingTimeInterval(120))
        settings.aiUsageRefreshInterval = .oneMinute
        await waitUntil("切短到已超时的 1 分钟周期后应立即补采") {
            let count = await sleeper.delays.count
            return viewModel.state == .loaded(snap2) && count == 2
        }
        let secondDelays = await sleeper.delays
        XCTAssertEqual(secondDelays[1], 60, accuracy: 0.001)

        // 系统休眠后经过 80 秒（> 60 秒周期）唤醒 -> 补采最新快照。
        clock.set(start.addingTimeInterval(200))
        viewModel.refreshAfterSystemWakeIfDue()
        await waitUntil("系统唤醒超期后应补采最新 AI 额度") {
            viewModel.state == .loaded(snap3)
        }
    }

    // MARK: - NetworkViewModel Public IP Cadence & Off Mode

    /// 验证 Public IP 的自定义周期、`.off` 仅打开网络页刷新一次以及手动刷新节流。
    func testPublicIPRefreshCadenceOffOnOpenAndManualThrottle() async {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.updateInterval = 1
        settings.showPublicIP = true
        settings.publicIPRefreshInterval = .off

        let start = Date(timeIntervalSince1970: 1_760_020_000)
        let clock = LockedClock(start)
        let ipProbe = ScriptedPublicIPFetcher(responses: ["198.51.100.1", "198.51.100.2", "198.51.100.3"])
        let interface = NetworkProvider.Interface(
            name: "en0",
            ipv4: "192.168.1.10",
            ipv6: nil,
            macAddress: nil,
            inBytes: 1_000,
            outBytes: 1_000,
            isPhysical: true,
            isUp: true,
            isRunning: true,
            isPrimary: true
        )
        let counters = NetworkProvider.RawCounters(
            totalIn: 1_000,
            totalOut: 1_000,
            interfaces: [interface],
            primaryInterface: interface
        )

        let viewModel = NetworkViewModel(
            settings: settings,
            defaults: defaults,
            historyStore: MetricHistoryStore(fileURL: nil),
            networkSampler: { counters },
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) },
            now: { clock.now() },
            publicIPFetcher: { await ipProbe.fetch() }
        )
        defer { viewModel.stopSampling() }

        // `.off` 模式下基础后台采样不自动请求公网 IP。
        viewModel.startSampling()
        try? await Task.sleep(for: .milliseconds(40))
        let countBeforeOpen = await ipProbe.count
        XCTAssertEqual(countBeforeOpen, 0)

        // 打开 Network 页面（`startAttribution()`）-> 刷新一次。
        viewModel.startAttribution()
        await waitUntil("`.off` 模式打开网络页面应查询一次公网 IP") {
            viewModel.snapshot.publicIP == "198.51.100.1"
        }
        viewModel.stopAttribution()

        // 20 秒内重新打开 -> 60 秒冷却期内不重复请求。
        clock.advance(by: 20)
        viewModel.startAttribution()
        try? await Task.sleep(for: .milliseconds(30))
        let countDuringCooldown = await ipProbe.count
        XCTAssertEqual(countDuringCooldown, 1)

        // 手动刷新突破 60 秒冷却，并受 5 秒防连点节流保护。
        viewModel.refreshPublicIPNow()
        await waitUntil("手动刷新应更新为最新公网 IP") {
            viewModel.snapshot.publicIP == "198.51.100.2"
        }
        viewModel.refreshPublicIPNow()
        try? await Task.sleep(for: .milliseconds(30))
        let countAfterThrottledManual = await ipProbe.count
        XCTAssertEqual(countAfterThrottledManual, 2)

        // 切回 30 分钟定时模式并经过 31 分钟后系统唤醒 -> 自动补采。
        settings.publicIPRefreshInterval = .thirtyMinutes
        clock.advance(by: 1_860)
        viewModel.refreshAfterSystemWakeIfDue()
        await waitUntil("唤醒超过 30 分钟周期后应补采公网 IP") {
            viewModel.snapshot.publicIP == "198.51.100.3"
        }
    }

    // MARK: - Dual-Rate Battery & GPU ViewModels

    /// 验证 BatteryViewModel 与 GPUViewModel 在 `.scheduled`（后台低频）与 `.live`（前台实时）间平滑切档。
    func testBatteryAndGPUDualRateSamplingModes() async {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.updateInterval = 2
        settings.batteryBackgroundRefreshInterval = .fiveMinutes
        settings.gpuBackgroundRefreshInterval = .fifteenMinutes

        let start = Date(timeIntervalSince1970: 1_760_030_000)
        let clock = LockedClock(start)

        let batterySleeper = RecordingSleeper()
        let batteryVM = BatteryViewModel(
            settings: settings,
            sampler: {
                BatterySnapshot(availability: .available, level: 0.80, chargeState: .charging, powerSource: .ac)
            },
            sleeper: { try await batterySleeper.sleep($0) },
            now: { clock.now() }
        )
        defer { batteryVM.stopSampling() }

        batteryVM.setSamplingMode(.scheduled)
        XCTAssertTrue(batteryVM.isSampling)
        await waitUntil("Battery 后台定时档应立即采一次并按 300s 等待") {
            let count = await batterySleeper.delays.count
            return batteryVM.lastNumericSampleAt != nil && count == 1
        }
        let batteryScheduledDelay = await batterySleeper.delays[0]
        XCTAssertEqual(batteryScheduledDelay, 300, accuracy: 0.001)

        // 打开面板升档 `.live` -> 立即采样并切换至 2s 实时间隔。
        clock.advance(by: 10)
        batteryVM.setSamplingMode(.live)
        await waitUntil("Battery 切至前台实时档应按 2s 等待") {
            await batterySleeper.delays.count == 2
        }
        let batteryLiveDelay = await batterySleeper.delays[1]
        XCTAssertEqual(batteryLiveDelay, 2, accuracy: 0.001)

        // 关闭面板降档回 `.scheduled` -> 先等剩余 295 秒而非立刻重复采样。
        clock.advance(by: 5)
        batteryVM.setSamplingMode(.scheduled)
        await waitUntil("Battery 降档回后台定时应等待剩余周期") {
            await batterySleeper.delays.count == 3
        }
        let batteryDownshiftDelay = await batterySleeper.delays[2]
        XCTAssertEqual(batteryDownshiftDelay, 295, accuracy: 0.001)

        // GPU 同样支持后台低频（900s）与前台实时（2s）双速切换。
        let gpuSleeper = RecordingSleeper()
        let gpuVM = GPUViewModel(
            settings: settings,
            sampler: { GPUSnapshot(availability: .available, devices: [], usage: 0.42) },
            sleeper: { try await gpuSleeper.sleep($0) },
            now: { clock.now() }
        )
        defer { gpuVM.stopSampling() }

        gpuVM.setSamplingMode(.scheduled)
        await waitUntil("GPU 后台定时档应按 900s 周期等待") {
            let count = await gpuSleeper.delays.count
            return gpuVM.lastNumericSampleAt != nil && count == 1
        }
        let gpuScheduledDelay = await gpuSleeper.delays[0]
        XCTAssertEqual(gpuScheduledDelay, 900, accuracy: 0.001)

        gpuVM.setSamplingMode(.live)
        await waitUntil("GPU 切至前台实时档应按 2s 周期等待") {
            await gpuSleeper.delays.count == 2
        }
        let gpuLiveDelay = await gpuSleeper.delays[1]
        XCTAssertEqual(gpuLiveDelay, 2, accuracy: 0.001)
    }

    /// 验证 `DiskViewModel` 后台双速物理盘采样（默认 1m）在 `.scheduled <-> .live` 间保留基线不断档、降档等待剩余周期，以及唤醒断档重置。
    func testDiskActivityDualRateSamplingModeTransitionsAndWakeReset() async {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.updateInterval = 2
        settings.diskActivityBackgroundInterval = .oneMinute

        let start = Date(timeIntervalSince1970: 1_760_040_000)
        let clock = LockedClock(start)
        let historyStore = MetricHistoryStore(fileURL: nil)
        let sleeper = RecordingSleeper()
        let readCounter = ScriptedDiskCounterFeed(counters: [
            DiskActivityProvider.RawDiskCounter(
                bsdName: "disk0",
                name: "APPLE SSD",
                isInternal: true,
                readBytes: 1_000_000,
                writeBytes: 2_000_000,
                readOperations: 100,
                writeOperations: 200
            ),
            DiskActivityProvider.RawDiskCounter(
                bsdName: "disk0",
                name: "APPLE SSD",
                isInternal: true,
                readBytes: 7_000_000,
                writeBytes: 5_000_000,
                readOperations: 700,
                writeOperations: 500
            ),
            DiskActivityProvider.RawDiskCounter(
                bsdName: "disk0",
                name: "APPLE SSD",
                isInternal: true,
                readBytes: 99_000_000,
                writeBytes: 88_000_000,
                readOperations: 9_900,
                writeOperations: 8_800
            ),
        ])

        let viewModel = DiskViewModel(
            settings: settings,
            historyStore: historyStore,
            activitySampler: { .success([await readCounter.next()]) },
            sleeper: { try await sleeper.sleep($0) },
            now: { clock.now() },
            nameCache: ProcessDisplayNameCache(resolve: { _ in nil })
        )
        defer { viewModel.stopActivitySampling() }

        // 1. 后台 `.scheduled` 启动：首帧建立基线并按 60s 周期休眠。
        viewModel.setActivitySamplingMode(.scheduled)
        await waitUntil("Disk 后台活动采样应建立基线并按 60s 等待") {
            await sleeper.delays.count == 1
        }
        let scheduledDelay = await sleeper.delays[0]
        XCTAssertEqual(scheduledDelay, 60, accuracy: 0.001)
        XCTAssertEqual(viewModel.activitySnapshot.availability, .collecting)

        // 2. 经过 30s 后用户切入 Activity 升档 `.live`：保留基线不断档，立即产出 `.ready` 速率并按 2s 等待。
        clock.advance(by: 30)
        viewModel.setActivitySamplingMode(.live)
        await waitUntil("`.scheduled -> .live` 应保留基线并立刻产出有效速率") {
            let count = await sleeper.delays.count
            return viewModel.activitySnapshot.availability == .ready && count == 2
        }
        let liveDelay = await sleeper.delays[1]
        XCTAssertEqual(liveDelay, 2, accuracy: 0.001)
        XCTAssertEqual(viewModel.activitySnapshot.readBytesPerSecond, 200_000, accuracy: 1)
        XCTAssertEqual(viewModel.activitySnapshot.writeBytesPerSecond, 100_000, accuracy: 1)

        // 3. 10s 后离开 Activity 降档回 `.scheduled`：先等待剩余 50s，不立即重复采样。
        clock.advance(by: 10)
        viewModel.setActivitySamplingMode(.scheduled)
        await waitUntil("`.live -> .scheduled` 应等待剩余 50s 周期") {
            await sleeper.delays.count == 3
        }
        let downshiftDelay = await sleeper.delays[2]
        XCTAssertEqual(downshiftDelay, 50, accuracy: 0.001)

        // 4. 系统休眠 2 小时后唤醒：触发基线重置并立即重建新基线，不把休眠期巨额字节写进历史。
        clock.advance(by: 7_200)
        viewModel.refreshAfterSystemWakeIfDue()
        await waitUntil("休眠 2 小时唤醒后应重建基线并重新按 60s 等待") {
            let count = await sleeper.delays.count
            return viewModel.activitySnapshot.availability == .collecting && count == 4
        }
        let postWakeDelay = await sleeper.delays[3]
        XCTAssertEqual(postWakeDelay, 60, accuracy: 0.001)
        let dayTotals = await historyStore.queryDiskTransfers(range: .day, now: clock.now())
        XCTAssertEqual(dayTotals.readBytes, 6_000_000, "休眠断档增量不得污染历史累计读写")
        XCTAssertEqual(dayTotals.writeBytes, 3_000_000)
    }

    // MARK: - Settings Persistence & Normalization

    /// 验证所有新增定时更新周期的默认值、持久化与非法值安全回落。
    func testScheduledRefreshSettingsPersistenceAndValidation() {
        let defaults = makeIsolatedDefaults()
        let fresh = Settings(defaults: defaults)

        XCTAssertEqual(fresh.aiUsageRefreshInterval, .fiveMinutes)
        XCTAssertEqual(fresh.publicIPRefreshInterval, .tenMinutes)
        XCTAssertEqual(fresh.batteryBackgroundRefreshInterval, .off)
        XCTAssertEqual(fresh.gpuBackgroundRefreshInterval, .off)
        XCTAssertEqual(fresh.diskActivityBackgroundInterval, .oneMinute)
        XCTAssertEqual(
            ScheduledRefreshModule.diskActivity.allowedIntervals,
            [.off, .thirtySeconds, .oneMinute, .fiveMinutes]
        )

        fresh.aiUsageRefreshInterval = .thirtyMinutes
        fresh.publicIPRefreshInterval = .oneHour
        fresh.batteryBackgroundRefreshInterval = .fiveMinutes
        fresh.gpuBackgroundRefreshInterval = .fifteenMinutes
        fresh.diskActivityBackgroundInterval = .fiveMinutes

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.aiUsageRefreshInterval, .thirtyMinutes)
        XCTAssertEqual(reloaded.publicIPRefreshInterval, .oneHour)
        XCTAssertEqual(reloaded.batteryBackgroundRefreshInterval, .fiveMinutes)
        XCTAssertEqual(reloaded.gpuBackgroundRefreshInterval, .fifteenMinutes)
        XCTAssertEqual(reloaded.diskActivityBackgroundInterval, .fiveMinutes)

        // 写入非法或不允许的周期（例如 30s 或 AI 不允许的 6h、Disk activity 不允许的 1h）时必须安全回落默认值。
        defaults.set(30.0, forKey: "aiUsage.refreshInterval")
        defaults.set(60.0, forKey: "network.publicIP.refreshInterval")
        defaults.set(3_600.0, forKey: "battery.backgroundRefreshInterval")
        defaults.set(-5.0, forKey: "gpu.backgroundRefreshInterval")
        defaults.set(3_600.0, forKey: "disk.activity.backgroundRefreshInterval")

        let sanitized = Settings(defaults: defaults)
        XCTAssertEqual(sanitized.aiUsageRefreshInterval, .fiveMinutes)
        XCTAssertEqual(sanitized.publicIPRefreshInterval, .tenMinutes)
        XCTAssertEqual(sanitized.batteryBackgroundRefreshInterval, .off)
        XCTAssertEqual(sanitized.gpuBackgroundRefreshInterval, .off)
        XCTAssertEqual(sanitized.diskActivityBackgroundInterval, .oneMinute)
    }

    // MARK: - Helpers

    private func waitUntil(
        _ message: String,
        condition: @escaping @MainActor () async -> Bool
    ) async {
        for _ in 0..<300 {
            if await condition() {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message)
    }
}

private final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func set(_ date: Date) {
        lock.withLock { current = date }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

private actor RecordingSleeper {
    private(set) var delays: [TimeInterval] = []
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func sleep(_ seconds: TimeInterval) async throws {
        delays.append(seconds)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
    }
}

private actor ScriptedAIProvider: AIUsageProvider {
    nonisolated let id: AIUsageProviderID = .claude
    private let results: [Result<AIProviderQuotaSnapshot, AIUsageFetchError>]
    private(set) var callCount = 0

    init(results: [Result<AIProviderQuotaSnapshot, AIUsageFetchError>]) {
        self.results = results
    }

    func fetchQuota(now: Date) async -> Result<AIProviderQuotaSnapshot, AIUsageFetchError> {
        let index = min(callCount, max(0, results.count - 1))
        callCount += 1
        return results[index]
    }
}

private actor ScriptedPublicIPFetcher {
    private let responses: [String?]
    private(set) var count = 0

    init(responses: [String?]) {
        self.responses = responses
    }

    func fetch() -> String? {
        let index = count
        count += 1
        guard index < responses.count else { return nil }
        return responses[index]
    }
}

private actor ScriptedDiskCounterFeed {
    private let counters: [DiskActivityProvider.RawDiskCounter]
    private var index = 0

    init(counters: [DiskActivityProvider.RawDiskCounter]) {
        self.counters = counters
    }

    func next() -> DiskActivityProvider.RawDiskCounter {
        let current = counters[min(index, max(0, counters.count - 1))]
        index += 1
        return current
    }
}
