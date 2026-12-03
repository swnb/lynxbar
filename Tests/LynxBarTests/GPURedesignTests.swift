import AppKit
import SwiftUI
import XCTest
@testable import LynxBar

/// 验证 P1-B GPU 升级：Apple Silicon 真实显存与核心数解析、`.gpuUsage` 持久化多时间窗切换、区间峰值及多设备渲染。
final class GPURedesignTests: XCTestCase {
    func testPerformanceSamplePrefersAppleSiliconInUseSystemMemoryAndParsesAllocAndCoreCount() throws {
        let properties: [String: Any] = [
            "gpu-core-count": 18,
            "PerformanceStatistics": [
                "Device Utilization %": 84,
                "Renderer Utilization %": 82,
                "Tiler Utilization %": 79,
                "In use system memory": UInt64(2_672_443_392),
                "In use system memory (driver)": UInt64(0),
                "Alloc system memory": UInt64(5_409_292_288),
            ],
        ]

        let sample = try XCTUnwrap(GPUProvider.performanceSample(from: properties))
        XCTAssertEqual(try XCTUnwrap(sample.usage), 0.84, accuracy: 0.000_1)
        XCTAssertEqual(sample.driverMemoryBytes, 2_672_443_392)
        XCTAssertEqual(sample.allocatedMemoryBytes, 5_409_292_288)
        XCTAssertEqual(sample.gpuCoreCount, 18)
    }

    func testPerformanceSampleRejectsInvalidCoreCountAndFallsBackToDriverMemory() throws {
        let properties: [String: Any] = [
            "gpu-core-count": true,
            "PerformanceStatistics": [
                "Device Utilization %": 25,
                "In use system memory (driver)": UInt64(524_288),
            ],
        ]
        let sample = try XCTUnwrap(GPUProvider.performanceSample(from: properties))
        XCTAssertEqual(sample.driverMemoryBytes, 524_288)
        XCTAssertNil(sample.allocatedMemoryBytes)
        XCTAssertNil(sample.gpuCoreCount)
    }

    func testGPUUsageSeriesPersistsAndReloadsAcrossHistoryStore() async throws {
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lynxbar-gpu-history-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: historyURL) }

        let anchor = Date(timeIntervalSince1970: 1_770_000_000)
        let writer = MetricHistoryStore(fileURL: historyURL)
        await writer.load()
        await writer.record(.gpuUsage, value: 0.35, at: anchor.addingTimeInterval(-120))
        await writer.record(.gpuUsage, value: 0.82, at: anchor)
        try await writer.flush()

        let reader = MetricHistoryStore(fileURL: historyURL)
        await reader.load()
        let hourResult = await reader.query(.gpuUsage, range: .hour, now: anchor)
        XCTAssertFalse(hourResult.points.isEmpty)
        XCTAssertEqual(try XCTUnwrap(GPUViewModel.peakUsage(in: hourResult)), 0.82, accuracy: 0.001)
    }

    @MainActor
    func testGPUViewModelSwitchesRangesAndComputesPeakUsageWithoutBreakingSyncMinuteContract() async throws {
        let suiteName = "LynxBarTests.GPURedesignVM.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults)
        let store = MetricHistoryStore(fileURL: nil)
        let anchor = Date(timeIntervalSince1970: 1_770_100_000)

        await store.record(.gpuUsage, value: 0.25, at: anchor.addingTimeInterval(-1_800))
        await store.record(.gpuUsage, value: 0.78, at: anchor.addingTimeInterval(-900))

        let viewModel = GPUViewModel(
            settings: settings,
            historyStore: store,
            now: { anchor }
        )

        XCTAssertEqual(viewModel.selectedRange, .minute)
        XCTAssertEqual(GPUViewModel.allowedRanges, [.minute, .hour, .fiveHours, .day])

        viewModel.apply(
            GPUSnapshot(availability: .available, devices: [], usage: 0.42),
            at: anchor
        )
        // 1m 窗口同步立即可见。
        XCTAssertEqual(viewModel.history, [0.42])

        // 切换至 1h 窗口，应读出包含历史高点 0.78 的持久序列。
        viewModel.selectRange(.hour)
        let loadedHour = await waitUntil {
            viewModel.historyResult.range == .hour && !viewModel.historyResult.points.isEmpty
        }
        XCTAssertTrue(loadedHour)
        XCTAssertEqual(try XCTUnwrap(GPUViewModel.peakUsage(in: viewModel.historyResult)), 0.78, accuracy: 0.01)

        // 切回 1m 窗口立即恢复 60 秒滑窗。
        viewModel.selectRange(.minute)
        XCTAssertEqual(viewModel.historyResult.range, .minute)
        XCTAssertEqual(viewModel.history, [0.42])
    }

    func testGPUPanelPresentationMemoryFractionGuardsZeroAndClampsAboveOne() throws {
        XCTAssertNil(GPUPanelPresentation.memoryFraction(inUseBytes: nil, workingSetBytes: 1_000))
        XCTAssertNil(GPUPanelPresentation.memoryFraction(inUseBytes: 500, workingSetBytes: 0))
        XCTAssertEqual(
            try XCTUnwrap(GPUPanelPresentation.memoryFraction(inUseBytes: 250, workingSetBytes: 1_000)),
            0.25,
            accuracy: 0.000_1
        )
        XCTAssertEqual(
            try XCTUnwrap(GPUPanelPresentation.memoryFraction(inUseBytes: 2_000, workingSetBytes: 1_000)),
            1.0,
            accuracy: 0.000_1
        )
    }

    @MainActor
    func testGPUPanelViewHostsMultiDeviceSnapshotWithinPanelWidth() {
        let suiteName = "LynxBarTests.GPUMultiDeviceView.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults)
        let viewModel = GPUViewModel(
            settings: settings,
            historyStore: MetricHistoryStore(fileURL: nil)
        )
        viewModel.apply(
            GPUSnapshot(
                availability: .available,
                devices: [
                    GPUDeviceSnapshot(
                        id: 1,
                        name: "Apple M3 Pro",
                        hasUnifiedMemory: true,
                        recommendedMaxWorkingSetBytes: 12 * 1_073_741_824
                    ),
                    GPUDeviceSnapshot(
                        id: 2,
                        name: "External GPU",
                        hasUnifiedMemory: false,
                        recommendedMaxWorkingSetBytes: 8 * 1_073_741_824
                    ),
                ],
                usage: 0.65,
                rendererUsage: 0.62,
                tilerUsage: 0.48,
                driverMemoryBytes: 3 * 1_073_741_824,
                allocatedMemoryBytes: 5 * 1_073_741_824,
                gpuCoreCount: 18
            ),
            at: Date()
        )

        let host = NSHostingView(
            rootView: GPUPanelView(viewModel: viewModel).frame(width: 420, height: 496)
        )
        let size = host.fittingSize
        XCTAssertLessThanOrEqual(size.width, 420.5)
        XCTAssertLessThanOrEqual(size.height, 496.5)
    }

    @MainActor
    private func waitUntil(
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
