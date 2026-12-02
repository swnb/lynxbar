import AppKit
import SwiftUI
import XCTest
@testable import LynxBar

/// 验证 P1-A 网络洞察升级：会话累计流量、PID 复用防泄漏、多维排序、VPN 活跃筛选、区间峰值、详情弹窗与回归锁。
final class NetworkInsightsRedesignTests: XCTestCase {
    func testTrackerAccumulatesSessionTotalsAcrossTicksIdleGapsAndResetsOnPIDReuse() {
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
        XCTAssertEqual(tracker.usages[0].replacingName(with: "Safari Browser").sessionDownloadBytes, 600)
        XCTAssertEqual(tracker.usages[0].replacingName(with: "Safari Browser").sessionUploadBytes, 300)

        // 第三帧：空闲无新增流量，但存活进程的累计值应保留。
        let t2 = origin.addingTimeInterval(6)
        XCTAssertTrue(tracker.beginAttempt(at: t2, minimumInterval: 3))
        tracker.finish(
            .success([
                .init(pid: 42, processName: "Safari", receivedBytes: 1_600, sentBytes: 800),
            ]),
            at: t2
        )
        XCTAssertTrue(tracker.usages.isEmpty)

        // 第四帧：继续增长，应在前置 600/300 基础上继续累加。
        let t3 = origin.addingTimeInterval(9)
        XCTAssertTrue(tracker.beginAttempt(at: t3, minimumInterval: 3))
        tracker.finish(
            .success([
                .init(pid: 42, processName: "Safari", receivedBytes: 2_000, sentBytes: 1_000),
            ]),
            at: t3
        )
        XCTAssertEqual(tracker.usages.count, 1)
        XCTAssertEqual(tracker.usages[0].sessionDownloadBytes, 1_000)
        XCTAssertEqual(tracker.usages[0].sessionUploadBytes, 500)
        XCTAssertEqual(tracker.usages[0].sessionTotalBytes, 1_500)

        // 第五帧：PID 42 被新进程复用，累计值不得继承旧进程 Safari 的流量。
        let t4 = origin.addingTimeInterval(12)
        XCTAssertTrue(tracker.beginAttempt(at: t4, minimumInterval: 3))
        tracker.finish(
            .success([
                .init(pid: 42, processName: "curl", receivedBytes: 500, sentBytes: 100),
            ]),
            at: t4
        )
        XCTAssertTrue(tracker.usages.isEmpty)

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

    func testSortModesRankProcessesByTotalDownloadAndUpload() {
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
    }

    func testNetworkSnapshotActiveVPNInterfacesFiltersOnlyOnlineAddressedTunnels() {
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
        let activeVPN = NetworkProvider.Interface(
            name: "utun4",
            ipv4: "10.8.0.2",
            ipv6: nil,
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
        let unaddressedVPN = NetworkProvider.Interface(
            name: "utun6",
            ipv4: nil,
            ipv6: nil,
            macAddress: nil,
            inBytes: nil,
            outBytes: nil,
            isPhysical: false,
            isUp: true,
            isRunning: true,
            isPrimary: false,
            kind: .vpn
        )

        var snapshot = NetworkSnapshot()
        snapshot.interfaces = [wifi, activeVPN, downVPN, unaddressedVPN]
        snapshot.primaryInterface = wifi

        XCTAssertEqual(snapshot.activeVPNInterfaces.map(\.name), ["utun4"])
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

    @MainActor
    func testNetworkProcessDetailSheetResolvesActionTargetAndHostsCleanly() {
        let usage = NetworkProcessProvider.Usage(
            pid: 512,
            name: "Safari",
            downloadBytesPerSecond: 2_500_000,
            uploadBytesPerSecond: 120_000,
            sessionDownloadBytes: 64_000_000,
            sessionUploadBytes: 3_200_000
        )
        let kernelIdentity = ProcessKernelIdentity(
            pid: 512,
            startTime: ProcessStartTime(seconds: 1_700_000_000, microseconds: 123),
            ownerUID: getuid(),
            parentPID: 1,
            name: "Safari"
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

        let resolved = NetworkProcessDetailSheet.resolveActionProcess(
            for: usage,
            identityLookup: { _ in kernelIdentity },
            applicationLookup: { _ in appSnapshot }
        )
        XCTAssertEqual(resolved?.pid, 512)
        XCTAssertEqual(resolved?.actionTarget?.application.bundleIdentifier, "com.apple.Safari")

        let missing = NetworkProcessDetailSheet.resolveActionProcess(
            for: usage,
            identityLookup: { _ in nil },
            applicationLookup: { _ in appSnapshot }
        )
        XCTAssertNil(missing)

        let sheet = NetworkProcessDetailSheet(
            usage: usage,
            sessionStartedAt: Date().addingTimeInterval(-95),
            remediationContextProvider: { .inspectionOnly },
            executablePathLookup: { _ in "/Applications/Safari.app/Contents/MacOS/Safari" },
            actionProcessResolver: { _ in resolved }
        )
        let host = NSHostingView(rootView: sheet)
        let size = host.fittingSize
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertLessThanOrEqual(size.width, 461)
        XCTAssertLessThanOrEqual(size.height, 421)
    }

    func testProcessProviderExecutablePathReadsCurrentProcessAndRejectsInvalidPID() {
        let selfPath = ProcessProvider.executablePath(for: getpid())
        XCTAssertNotNil(selfPath)
        XCTAssertEqual(selfPath?.hasPrefix("/"), true)
        XCTAssertNil(ProcessProvider.executablePath(for: 0))
        XCTAssertNil(ProcessProvider.executablePath(for: -1))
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
}
