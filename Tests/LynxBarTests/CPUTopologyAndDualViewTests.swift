import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

/// 验证 Apple Silicon P/E 核拓扑校验与降级、已退出应用图标缓存以及 CPU 双分布视图渲染。
@MainActor
final class CPUTopologyAndDualViewTests: XCTestCase {
    /// `IODeviceTree` 小端字节序与 `\0` 结尾 ASCII 集群属性必须被精确解析，非法输入返回 `nil`。
    func testParseDeviceTreeCPUEntryHandlesLittleEndianDataAndStrings() throws {
        var coreSix: UInt32 = UInt32(6).littleEndian
        let idData = Data(bytes: &coreSix, count: MemoryLayout<UInt32>.size)
        let pData = Data([UInt8(ascii: "P"), 0])
        let parsedP = try XCTUnwrap(
            CPUProvider.parseDeviceTreeCPUEntry(logicalCPUID: idData, clusterType: pData)
        )
        XCTAssertEqual(parsedP.index, 6)
        XCTAssertEqual(parsedP.kind, .performance)

        let parsedE = try XCTUnwrap(
            CPUProvider.parseDeviceTreeCPUEntry(logicalCPUID: NSNumber(value: 0), clusterType: "E")
        )
        XCTAssertEqual(parsedE.index, 0)
        XCTAssertEqual(parsedE.kind, .efficiency)

        XCTAssertNil(CPUProvider.parseDeviceTreeCPUEntry(logicalCPUID: NSNumber(value: -1), clusterType: "P"))
        XCTAssertNil(CPUProvider.parseDeviceTreeCPUEntry(logicalCPUID: NSNumber(value: 1), clusterType: "X"))
        XCTAssertNil(CPUProvider.parseDeviceTreeCPUEntry(logicalCPUID: nil, clusterType: "P"))
    }

    /// 当 `IODeviceTree` 逐核映射与 `sysctl hw.perflevel*` 核数严格匹配时，按真实索引保留 E/P 顺序（不猜测顺序）。
    func testResolveTopologyPreservesVerifiedEfficiencyFirstClusterOrder() {
        let dtEntries: [(index: Int, kind: CPUCoreKind)] =
            (0..<6).map { ($0, .efficiency) } + (6..<12).map { ($0, .performance) }
        let topology = CPUProvider.resolveTopology(
            totalLogicalCores: 12,
            perfLevels: [("Performance", 6), ("Efficiency", 6)],
            deviceTreeEntries: dtEntries
        )

        XCTAssertTrue(topology.hasPerCoreClusterMapping)
        XCTAssertTrue(topology.hasHeterogeneousSummary)
        XCTAssertEqual(topology.performanceCoreCount, 6)
        XCTAssertEqual(topology.efficiencyCoreCount, 6)
        XCTAssertEqual(Array(topology.coreKindsByIndex.prefix(6)), Array(repeating: .efficiency, count: 6))
        XCTAssertEqual(Array(topology.coreKindsByIndex.suffix(6)), Array(repeating: .performance, count: 6))
    }

    /// 当 `IODeviceTree` 不可用或核数不匹配时，必须安全降级为统一核心矩阵，但仍保留可信的 `sysctl` P+E 核数摘要。
    func testResolveTopologyDegradesSafelyWhenDeviceTreeMissingOrMismatched() {
        let missingDT = CPUProvider.resolveTopology(
            totalLogicalCores: 12,
            perfLevels: [("Performance", 6), ("Efficiency", 6)],
            deviceTreeEntries: []
        )
        XCTAssertFalse(missingDT.hasPerCoreClusterMapping)
        XCTAssertTrue(missingDT.hasHeterogeneousSummary)
        XCTAssertTrue(missingDT.coreKindsByIndex.isEmpty)

        let mismatchedDT = CPUProvider.resolveTopology(
            totalLogicalCores: 12,
            perfLevels: [("Performance", 6), ("Efficiency", 6)],
            deviceTreeEntries: (0..<12).map { ($0, $0 < 8 ? .performance : .efficiency) }
        )
        XCTAssertFalse(mismatchedDT.hasPerCoreClusterMapping)
        XCTAssertTrue(mismatchedDT.coreKindsByIndex.isEmpty)

        let homogeneous = CPUProvider.resolveTopology(
            totalLogicalCores: 8,
            perfLevels: [("Performance", 8)],
            deviceTreeEntries: []
        )
        XCTAssertFalse(homogeneous.hasPerCoreClusterMapping)
        XCTAssertFalse(homogeneous.hasHeterogeneousSummary)
    }

    /// `ProcessIconCache.icon(forBundlePath:)` 必须缓存命中结果与负缓存 TTL，保证已退出应用列表不重复读盘。
    func testIconCacheCachesBundlePathWithNegativeTTL() {
        var loads = 0
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let image = NSImage(size: NSSize(width: 16, height: 16))
        let cache = ProcessIconCache(
            capacity: 4,
            now: { clock },
            bundlePathLoad: { path in
                loads += 1
                if path == "/Applications/Missing.app" {
                    return loads >= 2 ? image : nil
                }
                return image
            }
        )

        XCTAssertNotNil(cache.icon(forBundlePath: "/Applications/Xcode.app"))
        XCTAssertNotNil(cache.icon(forBundlePath: "/Applications/Xcode.app"))
        XCTAssertEqual(loads, 1)

        loads = 0
        XCTAssertNil(cache.icon(forBundlePath: "/Applications/Missing.app"))
        clock = clock.addingTimeInterval(ProcessIconCache.negativeCacheTTL - 1)
        XCTAssertNil(cache.icon(forBundlePath: "/Applications/Missing.app"))
        XCTAssertEqual(loads, 1)

        clock = clock.addingTimeInterval(2)
        XCTAssertNotNil(cache.icon(forBundlePath: "/Applications/Missing.app"))
        XCTAssertEqual(loads, 2)
    }

    /// `CPUPanelView` 在 `420×496` 容器下正常渲染，不发生布局异常。
    func testCPUPanelViewHostsCleanlyInsideCompactPanelSlot() {
        let suiteName = "com.swnb.LynxBarTests.cpuDualUI.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let store = MetricHistoryStore(fileURL: nil)
        let cpu = CPUViewModel(settings: settings, historyStore: store)
        let process = ProcessViewModel(settings: settings, historyStore: store)

        let view = CPUPanelView(
            viewModel: cpu,
            processViewModel: process,
            thermalSnapshot: ThermalSnapshot(publicState: .serious)
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 496)
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(host.bounds.width, 420)
        XCTAssertEqual(host.bounds.height, 496)
    }

    /// 回归锁：当 `perflevel` 声明的 P+E 核数之和与 `totalLogicalCores` 不等时，禁止展示矛盾的 `N cores · XP + YE` 摘要。
    func testMismatchedPerfLevelSumDisablesHeterogeneousSummary() {
        let mismatched = CPUProvider.resolveTopology(
            totalLogicalCores: 12,
            perfLevels: [
                (name: "Performance", logicalCores: 4),
                (name: "Efficiency", logicalCores: 4),
            ],
            deviceTreeEntries: []
        )
        XCTAssertFalse(mismatched.hasHeterogeneousSummary)
        XCTAssertFalse(mismatched.hasPerCoreClusterMapping)
    }
}
