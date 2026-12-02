import Foundation
import XCTest
@testable import LynxBar

/// 验证 P1-A 内存数据层重构：Swap 有界历史、默认 `1h` 窗口联动、应用级内存聚合及字节曲线缩放边界。
@MainActor
final class MemoryRedesignTests: XCTestCase {
    /// 验证 `.memorySwapUsed` 序列可正常记录、跨 `MetricHistoryStore` 二进制归档往返恢复，且兼容不含该序列的旧归档。
    func testMemorySwapUsedHistoryPersistsAndRemainsBackwardCompatible() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("history-v3.plist")
        let anchor = Date(timeIntervalSince1970: 1_760_600_000)

        let writer = MetricHistoryStore(fileURL: fileURL)
        await writer.load()
        await writer.record(.memorySwapUsed, value: 2.5 * 1_073_741_824, at: anchor.addingTimeInterval(-30))
        await writer.record(.memorySwapUsed, value: 3.5 * 1_073_741_824, at: anchor)
        try await writer.flush()

        let reader = MetricHistoryStore(fileURL: fileURL)
        await reader.load()
        let hourResult = await reader.query(.memorySwapUsed, range: .hour, now: anchor)
        XCTAssertFalse(hourResult.points.isEmpty)
        XCTAssertEqual(hourResult.points.last?.value ?? 0, 3.5 * 1_073_741_824, accuracy: 1_024)

        let legacyJSON = #"{"schemaVersion":2,"series":[]}"#
        let decodedLegacy = try JSONDecoder().decode(MetricHistoryArchive.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decodedLegacy.query(.memorySwapUsed, range: .hour, now: anchor).points.isEmpty)
    }

    /// 验证 `MemoryViewModel` 默认窗口为 `.hour`、保持 `.minute` 供 Overview 使用，且采样同步更新 `historyResult` 与 `swapHistoryResult`。
    func testMemoryViewModelDefaultsToHourAndRecordsUsageAndSwapHistory() async {
        let suiteName = "com.swnb.LynxBarTests.memoryVM.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults)
        let store = MetricHistoryStore(fileURL: nil)
        let now = Date(timeIntervalSince1970: 1_760_610_000)

        let fixedSnapshot = MemorySnapshot(
            total: 32 * 1_073_741_824,
            appMemory: 14 * 1_073_741_824,
            wired: 4 * 1_073_741_824,
            compressed: 2 * 1_073_741_824,
            cached: 8 * 1_073_741_824,
            free: 4 * 1_073_741_824,
            swapUsed: 3 * 1_073_741_824,
            swapTotal: 4 * 1_073_741_824,
            usage: 20.0 / 32.0
        )

        let viewModel = MemoryViewModel(
            settings: settings,
            historyStore: store,
            sampler: { fixedSnapshot },
            sleeper: { _ in throw CancellationError() },
            now: { now }
        )

        XCTAssertEqual(viewModel.selectedRange, .hour)
        XCTAssertEqual(viewModel.historyResult.range, .hour)
        XCTAssertEqual(viewModel.swapHistoryResult.range, .hour)
        XCTAssertEqual(viewModel.recentHistory.range, .minute)

        viewModel.startSampling()
        let sampled = await waitUntil {
            !viewModel.historyResult.points.isEmpty && !viewModel.swapHistoryResult.points.isEmpty
        }
        viewModel.stopSampling()

        XCTAssertTrue(sampled)
        XCTAssertEqual(viewModel.recentHistory.range, .minute)
        XCTAssertEqual(viewModel.recentHistory.points.count, 1)
        XCTAssertEqual(viewModel.swapHistoryResult.points.last?.value ?? 0, 3 * 1_073_741_824, accuracy: 1_024)

        viewModel.selectRange(.day)
        let switched = await waitUntil {
            viewModel.historyResult.range == .day && viewModel.swapHistoryResult.range == .day
        }
        XCTAssertTrue(switched)
        XCTAssertFalse(viewModel.swapHistoryResult.points.isEmpty)
    }

    /// 验证 `ProcessViewModel.liveAppsByMemory` 将同 `.app` 的多个 Helper 合并计算总物理内存并按内存降序排列。
    func testProcessViewModelAggregatesLiveAppsByMemoryAndSortsProcessesByMemory() async {
        let suiteName = "com.swnb.LynxBarTests.liveAppsMem.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults)
        settings.processTopN = 5
        let store = MetricHistoryStore(fileURL: nil)
        let now = Date(timeIntervalSince1970: 1_760_620_000)

        let raws: [ProcessProvider.RawProcess] = [
            ProcessProvider.RawProcess(
                identity: ProcessProvider.ProcessIdentity(pid: 101, startTime: 10),
                name: "Chrome Helper 1",
                cpuTimeNs: 1_000,
                prevCpuTimeNs: nil,
                memoryBytes: 1_500_000_000,
                instantCPUUsage: 0.02,
                executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
            ),
            ProcessProvider.RawProcess(
                identity: ProcessProvider.ProcessIdentity(pid: 102, startTime: 11),
                name: "Chrome Helper 2",
                cpuTimeNs: 1_000,
                prevCpuTimeNs: nil,
                memoryBytes: 2_500_000_000,
                instantCPUUsage: 0.01,
                executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
            ),
            ProcessProvider.RawProcess(
                identity: ProcessProvider.ProcessIdentity(pid: 201, startTime: 12),
                name: "swift-frontend",
                cpuTimeNs: 9_000,
                prevCpuTimeNs: nil,
                memoryBytes: 2_000_000_000,
                instantCPUUsage: 0.65,
                executablePath: "/usr/local/bin/swift-frontend"
            ),
        ]

        let viewModel = ProcessViewModel(
            settings: settings,
            sampler: { _ in (raws, [:]) },
            sleeper: { _ in throw CancellationError() },
            now: { now },
            applicationResolver: { _ in nil },
            historyStore: store
        )

        viewModel.startSampling()
        let published = await waitUntil { viewModel.liveAppsByMemory.count == 2 }
        viewModel.stopSampling()

        XCTAssertTrue(published)
        // Chrome 合计 4.0 GB 超过单进程 swift-frontend（2.0 GB），即使 swift-frontend CPU 更高，内存榜 Chrome 仍排第一。
        XCTAssertEqual(viewModel.liveAppsByMemory[0].bundlePath, "/Applications/Google Chrome.app")
        XCTAssertEqual(viewModel.liveAppsByMemory[0].processCount, 2)
        XCTAssertEqual(viewModel.liveAppsByMemory[0].memoryBytes, 4_000_000_000)
        XCTAssertEqual(viewModel.liveAppsByMemory[0].processes.map(\.pid), [102, 101])
        XCTAssertEqual(
            viewModel.liveAppsByMemory[0].shareOfSystemMemory(totalSystemMemory: 16_000_000_000),
            0.25,
            accuracy: 0.0001
        )
        XCTAssertEqual(viewModel.liveAppsByMemory[1].displayName, "swift-frontend")
    }

    /// 验证 `BytesHistoryChartScale` 在空点集、零值与超大 GiB 场景下产出合理友好的纵轴上界。
    func testBytesHistoryChartScaleProducesSensibleUpperBounds() {
        let zeroUpper = BytesHistoryChartScale.upperBound(for: [])
        XCTAssertGreaterThanOrEqual(zeroUpper, BytesHistoryChartScale.defaultMinimumUpperBound)

        let threeGiB = 3.0 * 1_073_741_824.0
        let scaled = BytesHistoryChartScale.upperBound(
            for: [MetricPoint(timestamp: Date(), value: threeGiB)],
            minimumUpperBound: BytesHistoryChartScale.defaultMinimumUpperBound
        )
        XCTAssertGreaterThanOrEqual(scaled, threeGiB * 1.15)
        XCTAssertLessThanOrEqual(scaled, 10.0 * 1_073_741_824.0)
    }

    /// 验证 `MemoryPanelPresentation` 的内存构成比例归一化与 `swapUsed / swapTotal` 状态副文案。
    func testMemoryCompositionSegmentsAndSwapDetailFormatting() {
        let snapshot = MemorySnapshot(
            total: 16 * 1_073_741_824,
            appMemory: 6 * 1_073_741_824,
            wired: 2 * 1_073_741_824,
            compressed: 2 * 1_073_741_824,
            cached: 4 * 1_073_741_824,
            free: 2 * 1_073_741_824,
            swapUsed: 3 * 1_073_741_824,
            swapTotal: 4 * 1_073_741_824,
            usage: 10.0 / 16.0
        )

        let segments = MemoryPanelPresentation.compositionSegments(for: snapshot)
        XCTAssertEqual(segments.map(\.kind), [.app, .wired, .compressed, .cached, .free])
        let totalFraction = segments.reduce(0.0) { $0 + $1.fraction }
        XCTAssertEqual(totalFraction, 1.0, accuracy: 0.0001)
        XCTAssertEqual(segments[3].fraction, 0.25, accuracy: 0.0001) // Cached 4/16

        let emptySegments = MemoryPanelPresentation.compositionSegments(for: MemorySnapshot())
        XCTAssertTrue(emptySegments.allSatisfy { $0.fraction == 0 })

        let lowSwap = MemoryPanelPresentation.swapDetailText(swapUsed: 512 * 1_048_576, swapTotal: 2 * 1_073_741_824)
        XCTAssertNotNil(lowSwap)
        XCTAssertTrue(lowSwap?.contains("2.0 GB") == true)

        let elevatedSwap = MemoryPanelPresentation.swapDetailText(swapUsed: 3 * 1_073_741_824, swapTotal: 4 * 1_073_741_824)
        XCTAssertTrue(elevatedSwap?.contains("4.0 GB") == true)
        XCTAssertTrue(elevatedSwap?.contains("·") == true)

        XCTAssertNil(MemoryPanelPresentation.swapDetailText(swapUsed: 0, swapTotal: 0))
    }

    /// 回归锁：`MemoryPanelView` 源码中不得再出现越界的 CPU 排序切换（`ProcessListView.Metric` / `byCpu`）。
    func testMemoryPanelViewRemovesCPUSortToggle() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let panelURL = repoRoot.appendingPathComponent("Sources/LynxBar/Modules/Memory/MemoryPanelView.swift")
        let source = try String(contentsOf: panelURL, encoding: .utf8)
        XCTAssertFalse(source.contains("processViewModel.byCpu"), "MemoryPanelView must not switch to CPU process ranking")
        XCTAssertFalse(source.contains("ProcessListView.Metric"), "MemoryPanelView must not retain legacy CPU/Memory sort switcher")
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        predicate: @MainActor () -> Bool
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
