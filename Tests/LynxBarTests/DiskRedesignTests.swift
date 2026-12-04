import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

@MainActor
final class DiskRedesignTests: XCTestCase {
    func testDiskVolumePurgeableHintRequiresAtLeastOneGiBDelta() {
        let oneGiB: UInt64 = 1_073_741_824
        let belowThreshold = DiskVolume(
            device: "/dev/disk3s1s1",
            name: "Macintosh HD",
            mountPoint: "/",
            fileSystem: "apfs",
            totalBytes: 500 * oneGiB,
            freeBytes: 50 * oneGiB,
            isInternal: true,
            isEjectable: true,
            importantUsageAvailableBytes: 50 * oneGiB + oneGiB - 1
        )
        XCTAssertNil(belowThreshold.purgeableHintBytes)
        XCTAssertFalse(belowThreshold.isEjectable, "Root volume must never be marked ejectable")

        let aboveThreshold = DiskVolume(
            device: "/dev/disk3s1s1",
            name: "Macintosh HD",
            mountPoint: "/",
            fileSystem: "apfs",
            totalBytes: 500 * oneGiB,
            freeBytes: 50 * oneGiB,
            isInternal: true,
            isEjectable: false,
            importantUsageAvailableBytes: 85 * oneGiB
        )
        XCTAssertEqual(aboveThreshold.purgeableHintBytes, 35 * oneGiB)
    }

    func testDiskVolumeActionsEjectGuardRejectsRootSystemRelativeCaseAndSymlinkBypasses() async throws {
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "/", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "///", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: ".", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "foo", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "~", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "/System", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "/System/Volumes/..", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "/System/Volumes/Data", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "/system/volumes/data", isEjectable: true))
        XCTAssertFalse(DiskVolumeActions.canEject(mountPoint: "/Volumes/BackupSSD", isEjectable: false))
        XCTAssertTrue(DiskVolumeActions.canEject(mountPoint: "/Volumes/BackupSSD", isEjectable: true))

        let rootResult = await DiskVolumeActions.eject(mountPoint: "/", isEjectable: true)
        if case .failure(.notEjectable) = rootResult {
            // Expected rejection for root volume
        } else {
            XCTFail("Expected .failure(.notEjectable) for root volume, got \(rootResult)")
        }

        let systemResult = await DiskVolumeActions.eject(
            mountPoint: "/system/volumes/data",
            isEjectable: true
        )
        if case .failure(.notEjectable) = systemResult {
            // Expected rejection for case-variant system volume
        } else {
            XCTFail("Expected .failure(.notEjectable) for system volume, got \(systemResult)")
        }

        // Symlink pointing to "/" must also be rejected after symlink resolution
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarEjectSymlinkTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let rootSymlink = tempDir.appendingPathComponent("FakeExternal")
        try FileManager.default.createSymbolicLink(atPath: rootSymlink.path, withDestinationPath: "/")

        let symlinkResult = await DiskVolumeActions.eject(mountPoint: rootSymlink.path, isEjectable: true)
        if case .failure(.notEjectable) = symlinkResult {
            // Expected rejection after resolving symlink to "/"
        } else {
            XCTFail("Expected .failure(.notEjectable) for symlink to root, got \(symlinkResult)")
        }
    }

    func testDiskProcessBeginAttemptAndWriteTargetsRetargetWorkCleanly() async {
        var tracker = DiskProcessAttributionTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_650_000)
        XCTAssertTrue(tracker.beginAttempt(at: t0, minimumInterval: 2))
        tracker.cancelAttempt()
        XCTAssertFalse(tracker.beginAttempt(at: t0.addingTimeInterval(1), minimumInterval: 2))
        // Backward wall-clock step must NOT throttle sampling
        XCTAssertTrue(tracker.beginAttempt(at: t0.addingTimeInterval(-30), minimumInterval: 2))
        tracker.cancelAttempt()

        let procA = DiskProcessProvider.Usage(
            identity: ProcessProvider.ProcessIdentity(pid: 801, startTime: 10),
            name: "ProcA",
            readBytesPerSecond: 100,
            writeBytesPerSecond: 200
        )
        let procB = DiskProcessProvider.Usage(
            identity: ProcessProvider.ProcessIdentity(pid: 802, startTime: 20),
            name: "ProcB",
            readBytesPerSecond: 300,
            writeBytesPerSecond: 400
        )
        let recordedPIDs = DiskTestLockedBox<[Int32]>([])
        let sheetVM = DiskProcessWriteTargetsViewModel(
            process: procA,
            inspector: { pid, _ in
                recordedPIDs.withLock { $0.append(pid) }
                return ProcessWriteTargetSnapshot(
                    pid: pid,
                    state: .ready,
                    currentWorkingDirectory: "/tmp/\(pid)",
                    targets: [],
                    sampledAt: t0
                )
            },
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )

        sheetVM.start()
        for _ in 0..<200 where sheetVM.snapshot?.pid != 801 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(sheetVM.snapshot?.pid, 801)

        sheetVM.retarget(to: procB)
        for _ in 0..<200 where sheetVM.snapshot?.pid != 802 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        sheetVM.stop()

        XCTAssertEqual(sheetVM.process.pid, 802)
        XCTAssertEqual(sheetVM.snapshot?.pid, 802)
        XCTAssertTrue(recordedPIDs.withLock { $0.contains(801) && $0.contains(802) })
    }

    func testLiveDiskProviderMarksRootBrowsableAndHidesSystemDontBrowseVolumes() {
        let snapshot = DiskProvider.sample()
        if let primary = snapshot.primaryVolume, primary.mountPoint == "/" {
            XCTAssertTrue(primary.isBrowsable)
        }
        for volume in snapshot.volumes where volume.mountPoint.hasPrefix("/System/Volumes/") {
            XCTAssertFalse(volume.isBrowsable, "OS firmware mount \(volume.mountPoint) should not be marked browsable")
        }
    }

    func testDiskProcessSortModesAndNaNSafety() {
        let reader = DiskProcessProvider.Usage(
            identity: ProcessProvider.ProcessIdentity(pid: 101, startTime: 10),
            name: "Reader",
            readBytesPerSecond: 9_000,
            writeBytesPerSecond: 100
        )
        let writer = DiskProcessProvider.Usage(
            identity: ProcessProvider.ProcessIdentity(pid: 102, startTime: 10),
            name: "Writer",
            readBytesPerSecond: 200,
            writeBytesPerSecond: 7_000
        )
        let balanced = DiskProcessProvider.Usage(
            identity: ProcessProvider.ProcessIdentity(pid: 103, startTime: 10),
            name: "Balanced",
            readBytesPerSecond: 5_000,
            writeBytesPerSecond: 5_000
        )
        let corrupt = DiskProcessProvider.Usage(
            identity: ProcessProvider.ProcessIdentity(pid: 104, startTime: 10),
            name: "Corrupt",
            readBytesPerSecond: .nan,
            writeBytesPerSecond: .infinity
        )

        let byAll = DiskProcessProvider.sorted([reader, writer, balanced, corrupt], by: .all)
        XCTAssertEqual(byAll.map(\.name), ["Balanced", "Reader", "Writer", "Corrupt"])

        let byRead = DiskProcessProvider.sorted([writer, balanced, reader, corrupt], by: .read)
        XCTAssertEqual(byRead.map(\.name), ["Reader", "Balanced", "Writer", "Corrupt"])

        let byWrite = DiskProcessProvider.sorted([reader, balanced, writer, corrupt], by: .write)
        XCTAssertEqual(byWrite.map(\.name), ["Writer", "Balanced", "Reader", "Corrupt"])
    }

    func testDiskProcessAttributionTrackerAccumulatesSessionTotalsHandlesIdleClockStepAndExit() throws {
        var tracker = DiskProcessAttributionTracker()
        let anchor = Date(timeIntervalSince1970: 1_760_600_000)
        let idA = ProcessProvider.ProcessIdentity(pid: 301, startTime: 1_000)
        let idB = ProcessProvider.ProcessIdentity(pid: 302, startTime: 1_000)

        // Baseline sample
        tracker.finish(
            .success([
                DiskProcessProvider.Counter(identity: idA, processName: "swiftc", readBytes: 1_000, writeBytes: 2_000),
                DiskProcessProvider.Counter(identity: idB, processName: "clang", readBytes: 500, writeBytes: 500),
            ]),
            at: anchor
        )
        XCTAssertEqual(tracker.availability, .collecting)
        XCTAssertEqual(tracker.sessionStartedAt, anchor)

        // Normal forward step: both active
        tracker.finish(
            .success([
                DiskProcessProvider.Counter(identity: idA, processName: "swiftc", readBytes: 5_000, writeBytes: 10_000),
                DiskProcessProvider.Counter(identity: idB, processName: "clang", readBytes: 1_500, writeBytes: 500),
            ]),
            at: anchor.addingTimeInterval(2)
        )
        XCTAssertEqual(tracker.availability, .ready)
        let activeA = try XCTUnwrap(tracker.sessionUsage(identity: idA))
        XCTAssertEqual(activeA.sessionReadBytes, 4_000)
        XCTAssertEqual(activeA.sessionWriteBytes, 8_000)
        XCTAssertEqual(activeA.readBytesPerSecond, 2_000, accuracy: 0.1)

        // Backward clock step: still accumulates byte deltas without losing session totals
        tracker.finish(
            .success([
                DiskProcessProvider.Counter(identity: idA, processName: "swiftc", readBytes: 6_000, writeBytes: 12_000),
                DiskProcessProvider.Counter(identity: idB, processName: "clang", readBytes: 1_500, writeBytes: 500),
            ]),
            at: anchor.addingTimeInterval(1)
        )
        XCTAssertTrue(tracker.usages.isEmpty)
        let afterClockStepA = try XCTUnwrap(tracker.sessionUsage(identity: idA))
        XCTAssertEqual(afterClockStepA.sessionReadBytes, 5_000)
        XCTAssertEqual(afterClockStepA.sessionWriteBytes, 10_000)
        XCTAssertEqual(afterClockStepA.readBytesPerSecond, 0)

        // Forward step: idA goes idle (0 delta) while still alive, idB exits
        tracker.finish(
            .success([
                DiskProcessProvider.Counter(identity: idA, processName: "swiftc", readBytes: 6_000, writeBytes: 12_000),
            ]),
            at: anchor.addingTimeInterval(3)
        )
        let idleA = try XCTUnwrap(tracker.sessionUsage(identity: idA))
        XCTAssertEqual(idleA.readBytesPerSecond, 0)
        XCTAssertEqual(idleA.writeBytesPerSecond, 0)
        XCTAssertEqual(idleA.sessionReadBytes, 5_000)
        XCTAssertEqual(idleA.sessionWriteBytes, 10_000)
        XCTAssertNil(tracker.sessionUsage(identity: idB))
    }

    func testDiskViewModelSortsFullProcessListBeforeTopNClearsStaleOnRestartAndComputesPeaks() async throws {
        let suiteName = "LynxBarTests.DiskRedesign.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        settings.processTopN = 5

        let anchor = Date(timeIntervalSince1970: 1_760_700_000)
        let clockBox = DiskTestLockedBox(anchor)
        let tickBox = DiskTestLockedBox(0)

        // 7 active processes: first 6 are read-heavy (high total), 7th is pure writer (lower total, highest write)
        let baselineCounters: [DiskProcessProvider.Counter] = (0..<7).map { index in
            DiskProcessProvider.Counter(
                identity: ProcessProvider.ProcessIdentity(pid: Int32(500 + index), startTime: 100),
                processName: index == 6 ? "TopWriter" : "Reader\(index)",
                readBytes: 1_000,
                writeBytes: 1_000
            )
        }
        let nextCounters: [DiskProcessProvider.Counter] = (0..<7).map { index in
            if index == 6 {
                return DiskProcessProvider.Counter(
                    identity: ProcessProvider.ProcessIdentity(pid: Int32(500 + index), startTime: 100),
                    processName: "TopWriter",
                    readBytes: 1_000,
                    writeBytes: 1_000 + 8_000
                )
            }
            return DiskProcessProvider.Counter(
                identity: ProcessProvider.ProcessIdentity(pid: Int32(500 + index), startTime: 100),
                processName: "Reader\(index)",
                readBytes: 1_000 + UInt64((20 - index) * 2_000),
                writeBytes: 1_000 + 100
            )
        }

        let viewModel = DiskViewModel(
            settings: settings,
            historyStore: MetricHistoryStore(fileURL: nil),
            activitySampler: {
                .success([
                    DiskActivityProvider.RawDiskCounter(
                        bsdName: "disk0",
                        name: "APPLE SSD",
                        isInternal: true,
                        readBytes: UInt64(tickBox.withLock { $0 }) * 4_000,
                        writeBytes: UInt64(tickBox.withLock { $0 }) * 2_000,
                        readOperations: 10,
                        writeOperations: 10
                    )
                ])
            },
            processSampler: {
                let tick = tickBox.withLock { value -> Int in
                    let current = value
                    value += 1
                    return current
                }
                return .success(tick == 0 ? baselineCounters : nextCounters)
            },
            sleeper: { _ in
                clockBox.withLock { $0 = $0.addingTimeInterval(2) }
                try await Task.sleep(for: .milliseconds(15))
            },
            now: { clockBox.withLock { $0 } },
            nameCache: ProcessDisplayNameCache(resolve: { _ in nil })
        )

        viewModel.startProcessAttribution()
        viewModel.startActivitySampling()

        let deadline = Date().addingTimeInterval(2)
        while viewModel.processActivity.isEmpty && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        viewModel.stopActivitySampling()
        viewModel.stopProcessAttribution()

        XCTAssertEqual(viewModel.processActivity.count, 5)
        XCTAssertFalse(
            viewModel.processActivity.contains { $0.name == "TopWriter" },
            "In All mode TopWriter sits below Top-5 read-heavy processes"
        )

        viewModel.selectProcessSortMode(.write)
        XCTAssertEqual(viewModel.processActivity.first?.name, "TopWriter")
        XCTAssertEqual(viewModel.processActivity.first?.sessionWriteBytes, 8_000)

        // Restarting attribution must clear stale list immediately
        viewModel.startProcessAttribution()
        XCTAssertTrue(viewModel.processActivity.isEmpty)
        XCTAssertEqual(viewModel.processAttributionAvailability, .collecting)
        XCTAssertNil(viewModel.processAttributionSessionStartedAt)

        let peaks = DiskViewModel.peakActivityRates(
            read: MetricHistoryResult(
                range: .minute,
                points: [
                    MetricPoint(timestamp: anchor, value: 1_000),
                    MetricPoint(timestamp: anchor.addingTimeInterval(2), value: .nan),
                    MetricPoint(timestamp: anchor.addingTimeInterval(4), value: 9_500),
                ],
                availableDuration: 4,
                isWarmingUp: true
            ),
            write: MetricHistoryResult(
                range: .minute,
                points: [MetricPoint(timestamp: anchor, value: 3_200)],
                availableDuration: 0,
                isWarmingUp: true
            )
        )
        XCTAssertEqual(try XCTUnwrap(peaks.read), 9_500, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(peaks.write), 3_200, accuracy: 0.1)
    }

    /// 验证单卷去重展示判定、有符号容量净变化格式化与后台关闭提示显隐规则。
    func testDiskPanelPresentationSingleVolumeDedupCapacityDeltaAndBackgroundHint() throws {
        let oneGiB: UInt64 = 1_073_741_824
        let primaryRoot = DiskVolume(
            device: "/dev/disk3s1s1",
            name: "Macintosh HD",
            mountPoint: "/",
            fileSystem: "apfs",
            totalBytes: 500 * oneGiB,
            freeBytes: 120 * oneGiB,
            isInternal: true,
            isEjectable: false
        )
        let externalSSD = DiskVolume(
            device: "/dev/disk4s1",
            name: "Backup SSD",
            mountPoint: "/Volumes/Backup SSD",
            fileSystem: "apfs",
            totalBytes: 1_000 * oneGiB,
            freeBytes: 400 * oneGiB,
            isInternal: false,
            isEjectable: true
        )

        // 空列表不展示；单内置主卷隐藏重复的底部「已挂载卷」卡片。
        XCTAssertFalse(
            DiskPanelPresentation.shouldShowMountedVolumesCard(visibleVolumes: [], primary: primaryRoot)
        )
        XCTAssertFalse(
            DiskPanelPresentation.shouldShowMountedVolumesCard(visibleVolumes: [primaryRoot], primary: primaryRoot)
        )
        // 多卷、唯一可见卷非主卷、或唯一卷为外接可弹出卷时必须展示「已挂载卷」卡片。
        XCTAssertTrue(
            DiskPanelPresentation.shouldShowMountedVolumesCard(
                visibleVolumes: [primaryRoot, externalSSD],
                primary: primaryRoot
            )
        )
        XCTAssertEqual(
            DiskPanelPresentation.secondaryVolumes(
                from: [primaryRoot, externalSSD],
                primary: primaryRoot
            ).map(\.mountPoint),
            ["/Volumes/Backup SSD"]
        )
        XCTAssertTrue(
            DiskPanelPresentation.secondaryVolumes(
                from: [primaryRoot],
                primary: primaryRoot
            ).isEmpty
        )
        XCTAssertTrue(
            DiskPanelPresentation.shouldShowMountedVolumesCard(
                visibleVolumes: [externalSSD],
                primary: primaryRoot
            )
        )
        XCTAssertTrue(
            DiskPanelPresentation.shouldShowMountedVolumesCard(
                visibleVolumes: [externalSSD],
                primary: externalSSD
            )
        )
        XCTAssertTrue(
            DiskPanelPresentation.shouldShowMountedVolumesCard(
                visibleVolumes: [primaryRoot],
                primary: nil
            )
        )

        // 有符号容量净变化格式化（< 1 MiB 视为 0 B，正数带 +，负数带 Unicode 减号 −，Int64.min 安全无溢出）。
        XCTAssertNil(DiskPanelPresentation.formattedCapacityDelta(nil))
        XCTAssertEqual(DiskPanelPresentation.formattedCapacityDelta(0), "0 B")
        XCTAssertEqual(DiskPanelPresentation.formattedCapacityDelta(1_048_575), "0 B")
        XCTAssertEqual(DiskPanelPresentation.formattedCapacityDelta(-1_048_575), "0 B")
        XCTAssertEqual(DiskPanelPresentation.formattedCapacityDelta(2_576_980_378), "+2.4 GB")
        XCTAssertEqual(DiskPanelPresentation.formattedCapacityDelta(-1_932_735_283), "−1.8 GB")
        let minFormatted = try XCTUnwrap(DiskPanelPresentation.formattedCapacityDelta(Int64.min))
        XCTAssertTrue(minFormatted.hasPrefix("−"))

        // 后台读写历史关闭提示仅在 `.off` + 非 `1m` 窗口 + 覆盖未满时显示。
        XCTAssertFalse(DiskPanelPresentation.shouldShowBackgroundActivityHint(
            backgroundInterval: .oneMinute,
            selectedRange: .hour,
            totalsStatus: .partial
        ))
        XCTAssertFalse(DiskPanelPresentation.shouldShowBackgroundActivityHint(
            backgroundInterval: .off,
            selectedRange: .minute,
            totalsStatus: .collecting
        ))
        XCTAssertFalse(DiskPanelPresentation.shouldShowBackgroundActivityHint(
            backgroundInterval: .off,
            selectedRange: .hour,
            totalsStatus: .complete
        ))
        XCTAssertTrue(DiskPanelPresentation.shouldShowBackgroundActivityHint(
            backgroundInterval: .off,
            selectedRange: .hour,
            totalsStatus: .partial
        ))
        XCTAssertTrue(DiskPanelPresentation.shouldShowBackgroundActivityHint(
            backgroundInterval: .off,
            selectedRange: .day,
            totalsStatus: .collecting
        ))
    }

    func testDiskPanelViewHostsCleanlyInSingleAndMultiVolumeStorageAndActivityModes() async {
        let suiteName = "LynxBarTests.DiskPanelHost.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let oneGiB: UInt64 = 1_073_741_824
        let primaryRoot = DiskVolume(
            device: "/dev/disk3s1s1",
            name: "Macintosh HD",
            mountPoint: "/",
            fileSystem: "apfs",
            totalBytes: 500 * oneGiB,
            freeBytes: 120 * oneGiB,
            isInternal: true,
            isEjectable: false
        )
        let externalSSD = DiskVolume(
            device: "/dev/disk4s1",
            name: "Backup SSD",
            mountPoint: "/Volumes/Backup SSD",
            fileSystem: "apfs",
            totalBytes: 1_000 * oneGiB,
            freeBytes: 400 * oneGiB,
            isInternal: false,
            isEjectable: true
        )

        let snapshots = [
            DiskSnapshot(
                volumes: [primaryRoot],
                primaryVolume: primaryRoot,
                totalUsed: primaryRoot.usedBytes,
                totalCapacity: primaryRoot.totalBytes
            ),
            DiskSnapshot(
                volumes: [primaryRoot, externalSSD],
                primaryVolume: primaryRoot,
                totalUsed: primaryRoot.usedBytes,
                totalCapacity: primaryRoot.totalBytes
            ),
        ]

        for snapshot in snapshots {
            let viewModel = DiskViewModel(
                settings: settings,
                historyStore: MetricHistoryStore(fileURL: nil),
                sampler: { snapshot },
                sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
            )
            viewModel.startSampling()
            for _ in 0..<100 where viewModel.snapshot.primaryVolume == nil {
                try? await Task.sleep(for: .milliseconds(10))
            }
            viewModel.stopSampling()

            for mode in DiskPanelMode.allCases {
                let hosting = NSHostingView(
                    rootView: DiskPanelView(
                        viewModel: viewModel,
                        initialMode: mode,
                        onOpenSettings: {}
                    )
                    .frame(width: 420, height: 496)
                )
                hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 496)
                hosting.layoutSubtreeIfNeeded()
                XCTAssertEqual(hosting.frame.width, 420)
                XCTAssertEqual(hosting.frame.height, 496)
            }
        }
    }
}

private final class DiskTestLockedBox<Value>: @unchecked Sendable {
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
