import Darwin
import XCTest
@testable import LynxBar

final class DiskActivityTests: XCTestCase {
    private let anchor = Date(timeIntervalSince1970: 2_000_000_000)

    // MARK: - DiskActivityProvider 单元测试

    func testParseDriverSampleExtractsInternalPhysicalDisk() throws {
        let driverProps: [String: Any] = [
            "Statistics": [
                "Bytes (Read)": UInt64(10_000_000_000),
                "Bytes (Write)": UInt64(5_000_000_000),
                "Operations (Read)": UInt64(250_000),
                "Operations (Write)": UInt64(120_000),
            ]
        ]
        let mediaProps: [String: Any] = [
            "BSD Name": "disk0",
            "Whole": true,
            "Removable": false,
            "Ejectable": false,
        ]

        let counter = try XCTUnwrap(
            DiskActivityProvider.parseDriverSample(
                driverProperties: driverProps,
                mediaProperties: mediaProps,
                mediaNodeName: "APPLE SSD AP0512Z Media",
                ancestorClassNames: ["AppleANS3NVMeController"],
                ancestorInterconnect: "Apple Fabric",
                ancestorInterconnectLocation: "Internal",
                ancestorProductName: nil
            )
        )

        XCTAssertEqual(counter.bsdName, "disk0")
        XCTAssertEqual(counter.name, "APPLE SSD AP0512Z")
        XCTAssertTrue(counter.isInternal)
        XCTAssertEqual(counter.readBytes, 10_000_000_000)
        XCTAssertEqual(counter.writeBytes, 5_000_000_000)
        XCTAssertEqual(counter.readOperations, 250_000)
        XCTAssertEqual(counter.writeOperations, 120_000)
    }

    func testParseDriverSampleFiltersVirtualDiskImages() {
        let driverProps: [String: Any] = [
            "Statistics": [
                "Bytes (Read)": 1_024,
                "Bytes (Write)": 0,
                "Operations (Read)": 10,
                "Operations (Write)": 0,
            ]
        ]
        let mediaProps: [String: Any] = [
            "BSD Name": "disk7",
            "Whole": true,
            "Removable": true,
        ]

        // 通过父驱动类名识别 `.dmg` 镜像并过滤。
        XCTAssertNil(
            DiskActivityProvider.parseDriverSample(
                driverProperties: driverProps,
                mediaProperties: mediaProps,
                mediaNodeName: "Apple UDIF read-only compressed (zlib) Media",
                ancestorClassNames: ["IOHDIXHDDriveOutKernel"],
                ancestorInterconnect: "Virtual Interface"
            )
        )

        // 外接雷电/USB 固态盘应被保留并识别为外置。
        let external = DiskActivityProvider.parseDriverSample(
            driverProperties: driverProps,
            mediaProperties: mediaProps,
            mediaNodeName: "Samsung Portable SSD T7 Media",
            ancestorClassNames: ["IOUSBMassStorageDriver"],
            ancestorInterconnect: "USB",
            ancestorInterconnectLocation: "External"
        )
        XCTAssertNotNil(external)
        XCTAssertEqual(external?.isInternal, false)
        XCTAssertEqual(external?.name, "Samsung Portable SSD T7")
    }

    func testEvaluateHandlesBaselineWarmupNormalDeltaAndRollback() throws {
        let disk0Start = DiskActivityProvider.RawDiskCounter(
            bsdName: "disk0",
            name: "APPLE SSD",
            isInternal: true,
            readBytes: 1_000_000,
            writeBytes: 2_000_000,
            readOperations: 100,
            writeOperations: 200
        )

        // 首次采样无基线 -> collecting，不得产出虚假速率或增量。
        let first = DiskActivityProvider.evaluate(
            current: [disk0Start],
            currentAt: anchor,
            previous: [:],
            previousAt: nil
        )
        XCTAssertEqual(first.snapshot.availability, .collecting)
        XCTAssertNil(first.transferDelta)

        // 2 秒后正常增长，且同时新接入外接盘 disk4（首轮不产生假突刺）。
        let disk0Next = DiskActivityProvider.RawDiskCounter(
            bsdName: "disk0",
            name: "APPLE SSD",
            isInternal: true,
            readBytes: 3_000_000,
            writeBytes: 2_500_000,
            readOperations: 500,
            writeOperations: 300
        )
        let disk4New = DiskActivityProvider.RawDiskCounter(
            bsdName: "disk4",
            name: "External SSD",
            isInternal: false,
            readBytes: 99_000_000,
            writeBytes: 88_000_000,
            readOperations: 9_999,
            writeOperations: 8_888
        )

        let second = DiskActivityProvider.evaluate(
            current: [disk0Next, disk4New],
            currentAt: anchor.addingTimeInterval(2),
            previous: ["disk0": disk0Start],
            previousAt: anchor
        )
        XCTAssertEqual(second.snapshot.availability, .ready)
        XCTAssertEqual(second.snapshot.readBytesPerSecond, 1_000_000, accuracy: 0.01)
        XCTAssertEqual(second.snapshot.writeBytesPerSecond, 250_000, accuracy: 0.01)
        XCTAssertEqual(second.snapshot.readOpsPerSecond, 200, accuracy: 0.01)
        XCTAssertEqual(second.snapshot.writeOpsPerSecond, 50, accuracy: 0.01)
        XCTAssertEqual(second.transferDelta?.readBytes, 2_000_000)
        XCTAssertEqual(second.transferDelta?.writeBytes, 500_000)
        XCTAssertEqual(second.snapshot.disks.count, 2)
        XCTAssertEqual(second.snapshot.disks[1].readBytesPerSecond, 0)

        // 写入计数回退时，写入方向增量必须为 nil，而读取方向仍正常保留。
        let disk0Rollback = DiskActivityProvider.RawDiskCounter(
            bsdName: "disk0",
            name: "APPLE SSD",
            isInternal: true,
            readBytes: 4_000_000,
            writeBytes: 1_000_000,
            readOperations: 700,
            writeOperations: 50
        )
        let third = DiskActivityProvider.evaluate(
            current: [disk0Rollback],
            currentAt: anchor.addingTimeInterval(4),
            previous: ["disk0": disk0Next],
            previousAt: anchor.addingTimeInterval(2)
        )
        XCTAssertEqual(third.transferDelta?.readBytes, 1_000_000)
        XCTAssertNil(third.transferDelta?.writeBytes)
    }

    func testFormattersIOPSFormatting() {
        XCTAssertEqual(Formatters.iops(0), "0 ops/s")
        XCTAssertEqual(Formatters.iops(-5), "0 ops/s")
        XCTAssertEqual(Formatters.iops(680), "680 ops/s")
        XCTAssertEqual(Formatters.iops(1_420), "1.4k ops/s")
        XCTAssertEqual(Formatters.iops(12_300), "12k ops/s")
        XCTAssertEqual(Formatters.iops(1_250_000), "1.2M ops/s")
    }

    // MARK: - DiskProcessProvider 单元测试

    func testProcessRatesProtectAgainstPIDReuse() {
        let oldID = ProcessProvider.ProcessIdentity(pid: 420, startTime: 1_000)
        let reusedID = ProcessProvider.ProcessIdentity(pid: 420, startTime: 2_000)
        let stableID = ProcessProvider.ProcessIdentity(pid: 500, startTime: 1_000)

        let previous: [ProcessProvider.ProcessIdentity: DiskProcessProvider.Counter] = [
            oldID: DiskProcessProvider.Counter(
                identity: oldID,
                processName: "OldTool",
                readBytes: 1_000,
                writeBytes: 2_000
            ),
            stableID: DiskProcessProvider.Counter(
                identity: stableID,
                processName: "Xcode",
                readBytes: 10_000,
                writeBytes: 20_000
            ),
        ]
        let current: [DiskProcessProvider.Counter] = [
            DiskProcessProvider.Counter(
                identity: reusedID,
                processName: "NewTool",
                readBytes: 500_000,
                writeBytes: 500_000
            ),
            DiskProcessProvider.Counter(
                identity: stableID,
                processName: "Xcode",
                readBytes: 30_000,
                writeBytes: 60_000
            ),
        ]

        let usages = DiskProcessProvider.rates(
            current: current,
            previous: previous,
            elapsed: 2.0
        )

        // PID 复用进程缺少同 identity 基线，不得出现虚假大速率；仅保留稳定进程。
        XCTAssertEqual(usages.count, 1)
        XCTAssertEqual(usages.first?.name, "Xcode")
        XCTAssertEqual(usages.first?.readBytesPerSecond ?? 0, 10_000, accuracy: 0.01)
        XCTAssertEqual(usages.first?.writeBytesPerSecond ?? 0, 20_000, accuracy: 0.01)
    }

    func testFilterAndRankWriteTargetsExcludesReadOnlyAndPrioritizesGrowingFiles() {
        let regularMode = UInt16(S_IFREG | 0o644)
        let dirMode = UInt16(S_IFDIR | 0o755)
        let home = "/Users/tester"
        let recentMtime = Int64(anchor.addingTimeInterval(-2).timeIntervalSince1970)
        let olderMtime = Int64(anchor.addingTimeInterval(-120).timeIntervalSince1970)

        let priorTarget = ProcessWriteTarget(
            path: "/Users/tester/Library/Caches/app.db-wal",
            fileName: "app.db-wal",
            displayDirectory: "~/Library/Caches",
            fileSizeBytes: 4_096,
            fileOffsetBytes: 4_096,
            lastModifiedAt: Date(timeIntervalSince1970: TimeInterval(olderMtime)),
            isGrowing: false
        )

        let rawVNodes: [DiskProcessProvider.RawOpenVNode] = [
            // 只读文件：必须排除
            DiskProcessProvider.RawOpenVNode(
                path: "/Users/tester/readonly.txt",
                openFlags: 0x0001,
                mode: regularMode,
                fileSizeBytes: 1_024,
                fileOffsetBytes: 0,
                modifiedTimeSeconds: recentMtime
            ),
            // 目录节点：必须排除
            DiskProcessProvider.RawOpenVNode(
                path: "/Users/tester/Library",
                openFlags: DiskProcessProvider.kernelWriteFlag,
                mode: dirMode,
                fileSizeBytes: 0,
                fileOffsetBytes: 0,
                modifiedTimeSeconds: recentMtime
            ),
            // 设备节点：必须排除
            DiskProcessProvider.RawOpenVNode(
                path: "/dev/null",
                openFlags: DiskProcessProvider.kernelWriteFlag,
                mode: regularMode,
                fileSizeBytes: 0,
                fileOffsetBytes: 0,
                modifiedTimeSeconds: recentMtime
            ),
            // 较旧静态可写文件
            DiskProcessProvider.RawOpenVNode(
                path: "/Users/tester/Logs/old.log",
                openFlags: DiskProcessProvider.kernelWriteFlag,
                mode: regularMode,
                fileSizeBytes: 2_048,
                fileOffsetBytes: 2_048,
                modifiedTimeSeconds: olderMtime
            ),
            // 正在增长的可写文件（体积变化）
            DiskProcessProvider.RawOpenVNode(
                path: "/Users/tester/Library/Caches/app.db-wal",
                openFlags: DiskProcessProvider.kernelWriteFlag,
                mode: regularMode,
                fileSizeBytes: 8_192,
                fileOffsetBytes: 8_192,
                modifiedTimeSeconds: recentMtime
            ),
        ]

        let ranked = DiskProcessProvider.filterAndRankWriteTargets(
            rawVNodes,
            previousTargets: [priorTarget.path: priorTarget],
            now: anchor,
            homeDirectory: home
        )

        XCTAssertEqual(ranked.count, 2)
        XCTAssertEqual(ranked[0].fileName, "app.db-wal")
        XCTAssertEqual(ranked[0].displayDirectory, "~/Library/Caches")
        XCTAssertTrue(ranked[0].isGrowing)
        XCTAssertEqual(ranked[1].fileName, "old.log")
        XCTAssertFalse(ranked[1].isGrowing)
    }

    func testInspectWriteTargetsDetectsRealWritableOpenFileOnCurrentProcess() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lynxbar-write-target-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let writableURL = tempDir.appendingPathComponent("active-output.dat")
        let readOnlyURL = tempDir.appendingPathComponent("readonly-input.dat")
        try Data("seed".utf8).write(to: readOnlyURL)

        let writeFD = open(writableURL.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
        XCTAssertGreaterThanOrEqual(writeFD, 0)
        defer { if writeFD >= 0 { close(writeFD) } }

        let readFD = open(readOnlyURL.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(readFD, 0)
        defer { if readFD >= 0 { close(readFD) } }

        let payload = Data(repeating: 0x41, count: 4_096)
        _ = payload.withUnsafeBytes { bytes in
            Darwin.write(writeFD, bytes.baseAddress, bytes.count)
        }

        let firstSnapshot = DiskProcessProvider.inspectWriteTargets(pid: getpid())
        XCTAssertEqual(firstSnapshot.state, .ready)
        XCTAssertNotNil(firstSnapshot.currentWorkingDirectory)
        XCTAssertTrue(
            firstSnapshot.targets.contains { $0.fileName == "active-output.dat" },
            "应检测到当前进程以可写模式打开的常规文件"
        )
        XCTAssertFalse(
            firstSnapshot.targets.contains { $0.fileName == "readonly-input.dat" },
            "只读打开的文件不应出现在写入目标列表中"
        )

        // 再追加写入一段数据并二次检查，应识别出 isGrowing == true。
        _ = payload.withUnsafeBytes { bytes in
            Darwin.write(writeFD, bytes.baseAddress, bytes.count)
        }
        let priorByPath = Dictionary(
            uniqueKeysWithValues: firstSnapshot.targets.map { ($0.path, $0) }
        )
        let secondSnapshot = DiskProcessProvider.inspectWriteTargets(
            pid: getpid(),
            previousTargets: priorByPath
        )
        let growingTarget = try XCTUnwrap(
            secondSnapshot.targets.first { $0.fileName == "active-output.dat" }
        )
        XCTAssertTrue(growingTarget.isGrowing)
        XCTAssertGreaterThanOrEqual(growingTarget.fileSizeBytes, 8_192)
    }

    // MARK: - MetricHistory 磁盘累计读写持久化测试

    func testMetricHistoryPersistsDiskReadWriteAndTransferTotals() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.plist")

        let store = MetricHistoryStore(fileURL: url)
        await store.load()

        let delta = DiskTransferDelta(
            start: anchor.addingTimeInterval(-2),
            end: anchor,
            readBytes: 2_000_000,
            writeBytes: 1_000_000
        )
        await store.recordDiskTransfer(delta)
        await store.record(.diskRead, value: 1_000_000, at: anchor)
        await store.record(.diskWrite, value: 500_000, at: anchor)
        try await store.flush()

        let restored = MetricHistoryStore(fileURL: url)
        await restored.load()

        let readHour = await restored.query(.diskRead, range: .hour, now: anchor)
        let writeHour = await restored.query(.diskWrite, range: .hour, now: anchor)
        let hourTotals = await restored.queryDiskTransfers(range: .hour, now: anchor)

        XCTAssertEqual(readHour.points.map(\.value), [1_000_000])
        XCTAssertEqual(writeHour.points.map(\.value), [500_000])
        XCTAssertEqual(hourTotals.readBytes, 2_000_000)
        XCTAssertEqual(hourTotals.writeBytes, 1_000_000)
        XCTAssertEqual(hourTotals.status, .partial)
    }

    // MARK: - DiskViewModel 活动采样与归因重置测试

    @MainActor
    func testDiskViewModelSamplesActivityAndResetsAttributionOnRestart() async {
        let suiteName = "DiskActivityTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults)
        let historyStore = MetricHistoryStore(fileURL: nil)
        let nameCache = ProcessDisplayNameCache(resolve: { _ in nil })

        let clockBox = LockedBox(anchor)
        let tickBox = LockedBox(0)
        let diskSnapshots: [DiskActivityProvider.RawSnapshot] = [
            .success([
                DiskActivityProvider.RawDiskCounter(
                    bsdName: "disk0",
                    name: "APPLE SSD",
                    isInternal: true,
                    readBytes: 1_000,
                    writeBytes: 2_000,
                    readOperations: 10,
                    writeOperations: 20
                )
            ]),
            .success([
                DiskActivityProvider.RawDiskCounter(
                    bsdName: "disk0",
                    name: "APPLE SSD",
                    isInternal: true,
                    readBytes: 5_000,
                    writeBytes: 10_000,
                    readOperations: 50,
                    writeOperations: 100
                )
            ]),
        ]
        let procID = ProcessProvider.ProcessIdentity(pid: 777, startTime: 999)
        let processSnapshots: [DiskProcessProvider.Snapshot] = [
            .success([
                DiskProcessProvider.Counter(
                    identity: procID,
                    processName: "swiftc",
                    readBytes: 100,
                    writeBytes: 200
                )
            ]),
            .success([
                DiskProcessProvider.Counter(
                    identity: procID,
                    processName: "swiftc",
                    readBytes: 2_100,
                    writeBytes: 4_200
                )
            ]),
        ]

        let viewModel = DiskViewModel(
            settings: settings,
            historyStore: historyStore,
            activitySampler: {
                let idx = tickBox.withLock { value -> Int in
                    let current = value
                    value += 1
                    return min(current, diskSnapshots.count - 1)
                }
                return diskSnapshots[idx]
            },
            processSampler: {
                let idx = max(0, tickBox.withLock { $0 } - 1)
                return processSnapshots[min(idx, processSnapshots.count - 1)]
            },
            sleeper: { _ in
                clockBox.withLock { $0 = $0.addingTimeInterval(2) }
                try await Task.sleep(for: .milliseconds(15))
            },
            now: { clockBox.withLock { $0 } },
            nameCache: nameCache
        )

        viewModel.startProcessAttribution()
        viewModel.startActivitySampling()

        // 等待至少完成两轮采样，产出真实速率与进程排行。
        let deadline = Date().addingTimeInterval(2)
        while viewModel.activitySnapshot.availability != .ready && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        viewModel.stopActivitySampling()
        viewModel.stopProcessAttribution()

        XCTAssertEqual(viewModel.activitySnapshot.availability, .ready)
        XCTAssertEqual(viewModel.activitySnapshot.readBytesPerSecond, 2_000, accuracy: 1)
        XCTAssertEqual(viewModel.activitySnapshot.writeBytesPerSecond, 4_000, accuracy: 1)
        XCTAssertEqual(viewModel.processAttributionAvailability, .ready)
        XCTAssertEqual(viewModel.processActivity.first?.name, "swiftc")
        XCTAssertEqual(viewModel.selectedActivityTotals.readBytes, 4_000)
        XCTAssertEqual(viewModel.selectedActivityTotals.writeBytes, 8_000)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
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
