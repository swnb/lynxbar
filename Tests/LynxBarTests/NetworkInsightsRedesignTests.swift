import AppKit
import SwiftUI
import XCTest
@testable import LynxBar

/// 验证 P1-A 网络洞察升级：会话累计流量、PID 复用防泄漏、时钟回拨与空闲保活、全量多维排序、VPN 路由地址筛选、区间峰值、安全详情检查与回归锁。
final class NetworkInsightsRedesignTests: XCTestCase {
    func testTrackerAccumulatesSessionTotalsAcrossTicksIdleGapsClockStepBackAndPIDReuse() {
        let origin = Date(timeIntervalSince1970: 100_000)
        var tracker = NetworkProcessAttributionTracker()

        XCTAssertTrue(tracker.beginAttempt(at: origin, minimumInterval: 3))
        tracker.finish(
            .success([
                .init(pid: 42, processName: "Safari", receivedBytes: 1_000, sentBytes: 500),
            ]),
            at: origin
        )
        XCTAssertEqual(tracker.sessionStartedAt, origin)
        XCTAssertEqual(tracker.availability, .collecting)

        // 第二帧：产生 600 B 下载与 300 B 上传。
        let t1 = origin.addingTimeInterval(3)
        XCTAssertTrue(tracker.beginAttempt(at: t1, minimumInterval: 3))
        tracker.finish(
            .success([
                .init(pid: 42, processName: "Safari", receivedBytes: 1_600, sentBytes: 800),
            ]),
            at: t1
        )
        XCTAssertEqual(tracker.availability, .ready)
        XCTAssertEqual(tracker.usages.count, 1)
        XCTAssertEqual(tracker.usages[0].sessionDownloadBytes, 600)
        XCTAssertEqual(tracker.usages[0].sessionUploadBytes, 300)
        let renamed = tracker.usages[0].replacingName(with: "Safari Browser")
        XCTAssertEqual(renamed.rawProcessName, "Safari")
        XCTAssertEqual(renamed.sessionDownloadBytes, 600)
        XCTAssertEqual(renamed.sessionUploadBytes, 300)

        // 第三帧：空闲无新增流量，usages 为空，但 sessionUsage 应返回 0 B/s 与最新累计 600/300（不得回退）。
        let t2 = origin.addingTimeInterval(6)
        XCTAssertTrue(tracker.beginAttempt(at: t2, minimumInterval: 3))
        tracker.finish(
            .success([
                .init(pid: 42, processName: "Safari", receivedBytes: 1_600, sentBytes: 800),
            ]),
            at: t2
        )
        XCTAssertTrue(tracker.usages.isEmpty)
        let idleSession = tracker.sessionUsage(pid: 42, rawProcessName: "Safari")
        XCTAssertEqual(idleSession?.downloadBytesPerSecond, 0)
        XCTAssertEqual(idleSession?.uploadBytesPerSecond, 0)
        XCTAssertEqual(idleSession?.sessionDownloadBytes, 600)
        XCTAssertEqual(idleSession?.sessionUploadBytes, 300)

        // 第四帧（Audit #8）：模拟系统时钟回拨（elapsed <= 0）且计数器增长 +400 / +200，不产出速率但不得丢失累计字节。
        let backwardTime = t2.addingTimeInterval(-1)
        tracker.finish(
            .success([
                .init(pid: 42, processName: "Safari", receivedBytes: 2_000, sentBytes: 1_000),
            ]),
            at: backwardTime
        )
        XCTAssertTrue(tracker.usages.isEmpty)
        let afterBackward = tracker.sessionUsage(pid: 42, rawProcessName: "Safari")
        XCTAssertEqual(afterBackward?.sessionDownloadBytes, 1_000)
        XCTAssertEqual(afterBackward?.sessionUploadBytes, 500)

        // 第五帧：PID 42 被新进程复用，累计值不得继承旧进程 Safari 的流量，且旧名字查询返回 nil。
        let t4 = origin.addingTimeInterval(12)
        XCTAssertTrue(tracker.beginAttempt(at: t4, minimumInterval: 3))
        tracker.finish(
            .success([
                .init(pid: 42, processName: "curl", receivedBytes: 500, sentBytes: 100),
            ]),
            at: t4
        )
        XCTAssertTrue(tracker.usages.isEmpty)
        XCTAssertNil(tracker.sessionUsage(pid: 42, rawProcessName: "Safari"))

        let t5 = origin.addingTimeInterval(15)
        XCTAssertTrue(tracker.beginAttempt(at: t5, minimumInterval: 3))
        tracker.finish(
            .success([
                .init(pid: 42, processName: "curl", receivedBytes: 650, sentBytes: 130),
            ]),
            at: t5
        )
        XCTAssertEqual(tracker.usages.count, 1)
        XCTAssertEqual(tracker.usages[0].name, "curl")
        XCTAssertEqual(tracker.usages[0].sessionDownloadBytes, 150)
        XCTAssertEqual(tracker.usages[0].sessionUploadBytes, 30)
    }

    func testSortModesRankProcessesByTotalDownloadUploadAndStayNaNSafe() {
        let usages = [
            NetworkProcessProvider.Usage(
                pid: 1,
                name: "Uploader",
                downloadBytesPerSecond: 100,
                uploadBytesPerSecond: 900,
                sessionDownloadBytes: 1_000,
                sessionUploadBytes: 9_000
            ),
            NetworkProcessProvider.Usage(
                pid: 2,
                name: "Downloader",
                downloadBytesPerSecond: 800,
                uploadBytesPerSecond: 50,
                sessionDownloadBytes: 8_000,
                sessionUploadBytes: 500
            ),
            NetworkProcessProvider.Usage(
                pid: 3,
                name: "Balanced",
                downloadBytesPerSecond: 600,
                uploadBytesPerSecond: 600,
                sessionDownloadBytes: 6_000,
                sessionUploadBytes: 6_000
            ),
        ]

        XCTAssertEqual(NetworkProcessProvider.sorted(usages, by: .all).map(\.pid), [3, 1, 2])
        XCTAssertEqual(NetworkProcessProvider.sorted(usages, by: .download).map(\.pid), [2, 3, 1])
        XCTAssertEqual(NetworkProcessProvider.sorted(usages, by: .upload).map(\.pid), [1, 3, 2])

        // Audit #8：含 NaN 速率时仍保持严格弱序且沉底，不崩溃。
        let withNaN = usages + [
            NetworkProcessProvider.Usage(
                pid: 99,
                name: "Corrupt",
                downloadBytesPerSecond: .nan,
                uploadBytesPerSecond: .nan
            ),
        ]
        XCTAssertEqual(NetworkProcessProvider.sorted(withNaN, by: .all).last?.pid, 99)
        XCTAssertEqual(NetworkProcessProvider.sorted(withNaN, by: .download).last?.pid, 99)
        XCTAssertEqual(NetworkProcessProvider.sorted(withNaN, by: .upload).last?.pid, 99)
    }

    /// 回归锁（Audit #1）：排除 macOS 常驻 `utun0–3` 的 `fe80::` 链路本地 IPv6 与 `169.254.*` 自动地址，仅识别真实可路由 VPN 隧道。
    func testNetworkSnapshotActiveVPNInterfacesExcludesLinkLocalSystemTunnels() {
        let wifi = NetworkProvider.Interface(
            name: "en0",
            ipv4: "192.168.1.10",
            ipv6: "fe80::1",
            macAddress: "aa:bb:cc:dd:ee:ff",
            inBytes: 100,
            outBytes: 100,
            isPhysical: true,
            isUp: true,
            isRunning: true,
            isPrimary: true,
            kind: .wifi
        )
        let idleSystemUtunIPv6 = NetworkProvider.Interface(
            name: "utun0",
            ipv4: nil,
            ipv6: "fe80::2e4d:54ff:fe12:3456%utun0",
            macAddress: nil,
            inBytes: 0,
            outBytes: 0,
            isPhysical: false,
            isUp: true,
            isRunning: true,
            isPrimary: false,
            kind: .vpn
        )
        let linkLocalIPv4Utun = NetworkProvider.Interface(
            name: "utun1",
            ipv4: "169.254.10.2",
            ipv6: "febf::1",
            macAddress: nil,
            inBytes: 0,
            outBytes: 0,
            isPhysical: false,
            isUp: true,
            isRunning: true,
            isPrimary: false,
            kind: .vpn
        )
        let activeIPv4VPN = NetworkProvider.Interface(
            name: "utun4",
            ipv4: "10.8.0.2",
            ipv6: "fe80::1",
            macAddress: nil,
            inBytes: 500,
            outBytes: 500,
            isPhysical: false,
            isUp: true,
            isRunning: true,
            isPrimary: false,
            kind: .vpn
        )
        let activeIPv6VPN = NetworkProvider.Interface(
            name: "utun7",
            ipv4: nil,
            ipv6: "fd12:3456:789a::1",
            macAddress: nil,
            inBytes: 500,
            outBytes: 500,
            isPhysical: false,
            isUp: true,
            isRunning: true,
            isPrimary: false,
            kind: .vpn
        )
        let downVPN = NetworkProvider.Interface(
            name: "utun5",
            ipv4: "10.8.0.3",
            ipv6: nil,
            macAddress: nil,
            inBytes: nil,
            outBytes: nil,
            isPhysical: false,
            isUp: false,
            isRunning: false,
            isPrimary: false,
            kind: .vpn
        )

        var snapshot = NetworkSnapshot()
        snapshot.interfaces = [wifi, idleSystemUtunIPv6, linkLocalIPv4Utun, activeIPv4VPN, activeIPv6VPN, downVPN]
        snapshot.primaryInterface = wifi

        XCTAssertEqual(snapshot.activeVPNInterfaces.map(\.name), ["utun4", "utun7"])
    }

    /// 回归锁（Audit #2 & #3）：全量排序先于 Top-N 截断（切 `Up` 能找出被总流量截断的上传进程），且 `startAttribution()` 立即清理旧会话 PID。
    @MainActor
    func testNetworkViewModelSortsFullUsageListBeforeTopNAndClearsStaleTrafficOnRestart() async {
        let suiteName = "LynxBarTests.NetworkSortFullList.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults)
        settings.updateInterval = 1
        settings.showPublicIP = false
        settings.processTopN = 5

        let clock = LockedNetworkTestClock(Date(timeIntervalSince1970: 250_000))
        let probe = UploadHiddenBehindDownloadProbe()
        let viewModel = NetworkViewModel(
            settings: settings,
            historyStore: MetricHistoryStore(fileURL: nil),
            networkSampler: { NetworkProvider.RawCounters() },
            processSampler: { await probe.sampleProcesses() },
            sleeper: { interval in
                clock.advance(by: interval)
                try await probe.sleep()
            },
            now: { clock.now() }
        )

        viewModel.startSampling()
        viewModel.startAttribution()
        let ready = await waitUntilOnMain {
            viewModel.processAttributionAvailability == .ready && viewModel.processTraffic.count == 5
        }
        viewModel.stopSampling()
        XCTAssertTrue(ready)

        // 默认 .all Top 5 全部被大下载进程占据（PID 101...105），两个纯上传进程（PID 201, 202）被截断在 Top 5 之外。
        XCTAssertEqual(viewModel.processTraffic.map(\.pid), [101, 102, 103, 104, 105])

        // 切换至 .upload：必须从全量 8 个进程重排再截断 Top 5，浮出原先被截断的纯上传进程（PID 201, 202）至前两位！
        viewModel.selectProcessSortMode(.upload)
        XCTAssertEqual(viewModel.processTraffic.map(\.pid).prefix(2), [201, 202])
        XCTAssertEqual(viewModel.processTraffic.count, 5)

        // Audit #2：重新打开网络页（startAttribution）时应立刻清空旧会话 PID 与可用态，避免点击到陈旧 PID。
        viewModel.stopAttribution()
        viewModel.startAttribution()
        XCTAssertTrue(viewModel.processTraffic.isEmpty)
        XCTAssertEqual(viewModel.processAttributionAvailability, .collecting)
        XCTAssertNil(viewModel.processAttributionSessionStartedAt)
    }

    @MainActor
    func testPeakRatesComputesMaximumFiniteValuesAndNilForEmptyHistory() {
        let empty = NetworkViewModel.peakRates(
            down: .empty(.hour),
            up: .empty(.hour)
        )
        XCTAssertNil(empty.download)
        XCTAssertNil(empty.upload)

        let now = Date(timeIntervalSince1970: 200_000)
        let down = MetricHistoryResult(
            range: .hour,
            points: [
                MetricPoint(timestamp: now.addingTimeInterval(-60), value: 12_000),
                MetricPoint(timestamp: now.addingTimeInterval(-30), value: .nan),
                MetricPoint(timestamp: now, value: 450_000),
            ],
            availableDuration: 60,
            isWarmingUp: false
        )
        let up = MetricHistoryResult(
            range: .hour,
            points: [
                MetricPoint(timestamp: now.addingTimeInterval(-60), value: -10),
                MetricPoint(timestamp: now, value: 88_000),
            ],
            availableDuration: 60,
            isWarmingUp: false
        )

        let peaks = NetworkViewModel.peakRates(down: down, up: up)
        XCTAssertEqual(peaks.download, 450_000)
        XCTAssertEqual(peaks.upload, 88_000)
    }

    /// 回归锁（Audit #2）：`inspectProcess` 遵守先应用后内核顺序、校验进程名防 PID 复用错绑，并读取真实常驻内存而不伪造 `0 B`。
    @MainActor
    func testNetworkProcessDetailSheetInspectionEnforcesTOCTOUOrderIdentityMatchAndRealMemory() {
        let usage = NetworkProcessProvider.Usage(
            pid: 512,
            name: "Safari",
            rawProcessName: "Safari",
            downloadBytesPerSecond: 2_500_000,
            uploadBytesPerSecond: 120_000,
            sessionDownloadBytes: 64_000_000,
            sessionUploadBytes: 3_200_000
        )
        let matchingIdentity = ProcessKernelIdentity(
            pid: 512,
            startTime: ProcessStartTime(seconds: 1_700_000_000, microseconds: 123),
            ownerUID: getuid(),
            parentPID: 1,
            name: "Safari"
        )
        let mismatchedIdentity = ProcessKernelIdentity(
            pid: 512,
            startTime: ProcessStartTime(seconds: 1_700_000_999, microseconds: 0),
            ownerUID: getuid(),
            parentPID: 1,
            name: "OtherApp"
        )
        let appSnapshot = RunningApplicationSnapshot(
            pid: 512,
            bundleIdentifier: "com.apple.Safari",
            localizedName: "Safari",
            bundleURL: URL(fileURLWithPath: "/Applications/Safari.app"),
            executableURL: URL(fileURLWithPath: "/Applications/Safari.app/Contents/MacOS/Safari"),
            activationPolicy: .regular,
            isTerminated: false
        )

        // 1. 验证采集顺序：applicationLookup 必须先于 identityLookup。
        var callOrder: [String] = []
        let matched = NetworkProcessDetailSheet.inspectProcess(
            for: usage,
            applicationLookup: { _ in
                callOrder.append("app")
                return appSnapshot
            },
            identityLookup: { _ in
                callOrder.append("identity")
                return matchingIdentity
            },
            executablePathLookup: { _ in "/Applications/Safari.app/Contents/MacOS/Safari" },
            memoryBytesLookup: { _ in 128_000_000 }
        )
        XCTAssertEqual(callOrder, ["app", "identity"])
        XCTAssertEqual(matched.executablePath, "/Applications/Safari.app/Contents/MacOS/Safari")
        XCTAssertEqual(matched.actionProcess?.memoryBytes, 128_000_000)
        XCTAssertEqual(matched.actionProcess?.actionTarget?.application.bundleIdentifier, "com.apple.Safari")

        // 2. PID 复用进程名不匹配时，拒绝附着路径和处置对象。
        let reusedPID = NetworkProcessDetailSheet.inspectProcess(
            for: usage,
            applicationLookup: { _ in nil },
            identityLookup: { _ in mismatchedIdentity },
            executablePathLookup: { _ in "/usr/bin/otherapp" },
            memoryBytesLookup: { _ in 64_000_000 }
        )
        XCTAssertNil(reusedPID.executablePath)
        XCTAssertNil(reusedPID.actionProcess)

        // 3. 常驻内存不可读时保留合法路径但拒绝构造假 `0 B` 内存的处置对象。
        let unreadableMemory = NetworkProcessDetailSheet.inspectProcess(
            for: usage,
            applicationLookup: { _ in appSnapshot },
            identityLookup: { _ in matchingIdentity },
            executablePathLookup: { _ in "/Applications/Safari.app/Contents/MacOS/Safari" },
            memoryBytesLookup: { _ in nil }
        )
        XCTAssertEqual(unreadableMemory.executablePath, "/Applications/Safari.app/Contents/MacOS/Safari")
        XCTAssertNil(unreadableMemory.actionProcess)
        XCTAssertEqual(unreadableMemory.directTarget?.identity, matchingIdentity)
        XCTAssertNil(reusedPID.directTarget)

        // 3b. 命令行进程无 GUI 句柄时仍可生成 directTarget 供就地 SIGTERM/SIGKILL 终止。
        let cliUsage = NetworkProcessProvider.Usage(
            pid: 513,
            name: "curl",
            rawProcessName: "curl",
            downloadBytesPerSecond: 100_000,
            uploadBytesPerSecond: 0,
            sessionDownloadBytes: 500_000,
            sessionUploadBytes: 0
        )
        let cliIdentity = ProcessKernelIdentity(
            pid: 513,
            startTime: ProcessStartTime(seconds: 1_700_000_001, microseconds: 456),
            ownerUID: getuid(),
            parentPID: 1,
            name: "curl"
        )
        let cliResult = NetworkProcessDetailSheet.inspectProcess(
            for: cliUsage,
            applicationLookup: { _ in nil },
            identityLookup: { _ in cliIdentity },
            executablePathLookup: { _ in "/usr/bin/curl" },
            memoryBytesLookup: { _ in nil }
        )
        XCTAssertNil(cliResult.actionProcess)
        XCTAssertEqual(cliResult.directTarget?.identity, cliIdentity)
        XCTAssertEqual(cliResult.directTarget?.executablePath, "/usr/bin/curl")
        XCTAssertEqual(cliResult.directTarget?.isGUIApplication, false)

        // 4. 宿主渲染布局检查。
        let sheet = NetworkProcessDetailSheet(
            usage: usage,
            sessionStartedAt: Date().addingTimeInterval(-95),
            remediationContextProvider: { .inspectionOnly },
            inspector: { _ in matched }
        )
        let host = NSHostingView(rootView: sheet)
        let size = host.fittingSize
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertLessThanOrEqual(size.width, 461)
        XCTAssertLessThanOrEqual(size.height, 421)
    }

    func testProcessProviderExecutablePathAndResidentMemoryReadCurrentProcessAndRejectInvalidPID() {
        let selfPath = ProcessProvider.executablePath(for: getpid())
        XCTAssertNotNil(selfPath)
        XCTAssertEqual(selfPath?.hasPrefix("/"), true)
        XCTAssertNil(ProcessProvider.executablePath(for: 0))
        XCTAssertNil(ProcessProvider.executablePath(for: -1))

        let selfMemory = ProcessProvider.residentMemoryBytes(for: getpid())
        XCTAssertNotNil(selfMemory)
        XCTAssertGreaterThan(selfMemory ?? 0, 0)
        XCTAssertNil(ProcessProvider.residentMemoryBytes(for: 0))
        XCTAssertNil(ProcessProvider.residentMemoryBytes(for: -1))
    }

    func testNetworkPanelViewDoesNotJumpDirectlyToActivityMonitorOrHardcodeWiFiIcon() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let panelURL = projectRoot
            .appendingPathComponent("Sources/LynxBar/Modules/Network/NetworkPanelView.swift")
        let source = try String(contentsOf: panelURL, encoding: .utf8)

        XCTAssertFalse(
            source.contains("ActivityMonitor.open()"),
            "NetworkPanelView 行点击应打开应用内详情弹窗，不再直接跳转 Activity Monitor"
        )
        XCTAssertFalse(
            source.contains("Label(\"Primary interface\", systemImage: \"wifi\")"),
            "SelectedRangeTrafficCard 必须绑定主接口真实图标，不得硬编码 wifi"
        )
        XCTAssertTrue(source.contains("NetworkProcessDetailSheet"))
        XCTAssertTrue(source.contains("LynxSegmentedPill"))
        XCTAssertTrue(source.contains("activeVPNInterfaces"))
    }

    @MainActor
    private func waitUntilOnMain(
        timeout: Duration = .seconds(2),
        predicate: () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }
}

private enum SortTestProbeStop: Error {
    case done
}

private actor UploadHiddenBehindDownloadProbe {
    private var processSamples = 0
    private var sleeps = 0

    func sampleProcesses() -> NetworkProcessProvider.Snapshot {
        processSamples += 1
        let m = UInt64(processSamples)
        return .success([
            .init(pid: 101, processName: "DownloaderA", receivedBytes: 60_000 * m, sentBytes: 0),
            .init(pid: 102, processName: "DownloaderB", receivedBytes: 54_000 * m, sentBytes: 0),
            .init(pid: 103, processName: "DownloaderC", receivedBytes: 48_000 * m, sentBytes: 0),
            .init(pid: 104, processName: "DownloaderD", receivedBytes: 42_000 * m, sentBytes: 0),
            .init(pid: 105, processName: "DownloaderE", receivedBytes: 36_000 * m, sentBytes: 0),
            .init(pid: 106, processName: "DownloaderF", receivedBytes: 30_000 * m, sentBytes: 0),
            .init(pid: 201, processName: "UploaderA", receivedBytes: 0, sentBytes: 12_000 * m),
            .init(pid: 202, processName: "UploaderB", receivedBytes: 0, sentBytes: 9_000 * m),
        ])
    }

    func sleep() async throws {
        sleeps += 1
        if sleeps >= 5 { throw SortTestProbeStop.done }
        await Task.yield()
    }
}

private final class LockedNetworkTestClock: @unchecked Sendable {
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
