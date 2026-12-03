import Foundation
import XCTest
@testable import LynxBar

@MainActor
final class DashboardSessionStateTests: XCTestCase {
    func testSessionStateRetainsLastContentSectionSubViewModesAndFallsBackWhenHidden() {
        let state = DashboardSessionState()
        let fullVisible: [DashboardSection] = [.overview, .cpu, .memory, .disk, .network, .gpu, .battery, .aiUsage]

        state.select(.disk)
        state.diskPanelMode = .activity
        state.memoryTrendMode = .swap
        state.memoryGrouping = .pids
        state.cpuDistributionMode = .live
        state.cpuLiveGrouping = .pids
        state.overviewTrend = .network
        state.overviewProcessMetric = .memory

        XCTAssertEqual(state.selectedSection, .disk)
        XCTAssertEqual(state.lastContentSection, .disk)
        XCTAssertEqual(state.preferredOpeningSection(visibleSections: fullVisible), .disk)

        // Switching to Settings preserves lastContentSection, and toggling Settings returns to .disk
        state.toggleSettings(visibleSections: fullVisible)
        XCTAssertEqual(state.selectedSection, .settings)
        XCTAssertEqual(state.lastContentSection, .disk)
        XCTAssertEqual(state.preferredOpeningSection(visibleSections: fullVisible), .disk)

        state.toggleSettings(visibleSections: fullVisible)
        XCTAssertEqual(state.selectedSection, .disk)

        // Hiding Disk from bottom bar causes preferredOpeningSection to fall back cleanly to .overview
        let withoutDisk = fullVisible.filter { $0 != .disk }
        XCTAssertEqual(state.preferredOpeningSection(visibleSections: withoutDisk), .overview)

        // Sub-view modes stay preserved across tab switches
        XCTAssertEqual(state.diskPanelMode, .activity)
        XCTAssertEqual(state.memoryTrendMode, .swap)
        XCTAssertEqual(state.memoryGrouping, .pids)
        XCTAssertEqual(state.cpuDistributionMode, .live)
        XCTAssertEqual(state.cpuLiveGrouping, .pids)
        XCTAssertEqual(state.overviewTrend, .network)
        XCTAssertEqual(state.overviewProcessMetric, .memory)
    }

    func testCommandNumberShortcutsSelectVisibleSectionsAndRejectOutOfRangeIndices() {
        let state = DashboardSessionState()
        let visible: [DashboardSection] = [.overview, .cpu, .memory, .disk]

        XCTAssertTrue(state.selectVisibleSection(atOneBasedIndex: 3, visibleSections: visible))
        XCTAssertEqual(state.selectedSection, .memory)

        XCTAssertTrue(state.selectVisibleSection(atOneBasedIndex: 1, visibleSections: visible))
        XCTAssertEqual(state.selectedSection, .overview)

        XCTAssertFalse(state.selectVisibleSection(atOneBasedIndex: 0, visibleSections: visible))
        XCTAssertFalse(state.selectVisibleSection(atOneBasedIndex: 5, visibleSections: visible))
        XCTAssertEqual(state.selectedSection, .overview)
    }
}
