import AppKit
import os
import SwiftUI
import XCTest
@testable import LynxBar

@MainActor
final class DiskCleanupWindowTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarStudioWin-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testDedicatedWindowUses760x520CompactDimensionsAndInjectedStudioViewModel() throws {
        let mockHome = try makeTempDir("window")
        let fixture = makeStudioFixture(homeURL: mockHome)
        let controller = DiskCleanupWindowController(
            viewModel: fixture.viewModel
        )
        let window = try XCTUnwrap(controller.window)
        let host = try XCTUnwrap(
            window.contentViewController as? NSHostingController<DiskCleanupView>
        )

        XCTAssertTrue(host.rootView.viewModel === fixture.viewModel)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size.width, 760)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size.height, 520)
        XCTAssertEqual(window.minSize, NSSize(width: 680, height: 460))
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertFalse(window.isReleasedWhenClosed)
    }

    func testClosingWindowCancelsAnActiveScan() throws {
        let mockHome = try makeTempDir("cancel")
        let fixture = makeStudioFixture(homeURL: mockHome)
        let controller = DiskCleanupWindowController(
            viewModel: fixture.viewModel
        )

        fixture.viewModel.scanAnalyze(at: mockHome)
        XCTAssertTrue(fixture.viewModel.isScanningAnalyze)

        controller.windowWillClose(
            Notification(name: NSWindow.willCloseNotification)
        )

        XCTAssertFalse(fixture.viewModel.isScanningAnalyze)
    }

    func testStudioViewModelConservativeSelectionWhitelistAndMixedExecutionFlow() async throws {
        let mockHome = try makeTempDir("studio-flow")
        let derivedChild = mockHome.appendingPathComponent(
            "Library/Developer/Xcode/DerivedData/MyApp/build.o"
        )
        let archiveChild = mockHome.appendingPathComponent(
            "Library/Developer/Xcode/Archives/Old/release.bin"
        )
        try FileManager.default.createDirectory(
            at: derivedChild.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: archiveChild.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 0x41, count: 16_384).write(to: derivedChild)
        try Data(repeating: 0x42, count: 16_384).write(to: archiveChild)

        let probes = CleanToolProbeSnapshot(
            homebrewAvailable: true,
            homebrewCacheBytes: 32_768,
            dockerBuilderReclaimableBytes: 65_536
        )

        var capacityRefreshed = false
        let fixture = makeStudioFixture(
            homeURL: mockHome,
            probes: probes,
            onCapacityChanged: { capacityRefreshed = true }
        )
        let vm = fixture.viewModel

        vm.scanClean()
        for _ in 0..<200 where vm.isScanningClean {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(vm.hasScannedClean)
        XCTAssertTrue(vm.selectedCleanIDs.isEmpty, "Default selection must stay conservative and empty")

        // Group "Select safe" selects DerivedData & Homebrew, NEVER Archives (caution) or Docker (review).
        vm.toggleSelectSafeItems(inGroup: .developerCaches)
        XCTAssertTrue(vm.selectedCleanIDs.contains("clean:xcode-derived-data"))
        XCTAssertTrue(vm.selectedCleanIDs.contains("clean:cmd-homebrew"))
        XCTAssertFalse(vm.selectedCleanIDs.contains("clean:xcode-archives"))
        XCTAssertFalse(vm.selectedCleanIDs.contains("clean:cmd-docker-builder"))
        XCTAssertTrue(vm.selectionSummary.hasManagedCommands)

        // Prepare confirmation plan -> requires .disruptive risk because Homebrew command is selected.
        vm.prepareCleanupFromCurrentSelection()
        for _ in 0..<100 where vm.pendingPlan == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let plan = try XCTUnwrap(vm.pendingPlan)
        XCTAssertEqual(plan.requiredRisk, .disruptive)
        XCTAssertEqual(plan.commandPreviews, ["brew cleanup -s"])

        // Confirm and execute -> streams logs, moves DerivedData children to Trash, triggers capacity refresh.
        vm.confirmAndExecutePendingPlan()
        for _ in 0..<200 where vm.isExecuting || vm.lastBatchResult == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let batch = try XCTUnwrap(vm.lastBatchResult)
        XCTAssertEqual(batch.completion, .succeeded)
        XCTAssertTrue(capacityRefreshed)
        XCTAssertNotNil(vm.capacityVerification)
        XCTAssertEqual(fixture.trashedURLs().map(\.lastPathComponent), ["MyApp"])

        // Whitelisting Archives removes it from the list and persists into Settings.
        let archivesURL = mockHome.appendingPathComponent("Library/Developer/Xcode/Archives")
        vm.addToWhitelist(archivesURL)
        XCTAssertFalse(vm.cleanItems.contains { $0.id == "clean:xcode-archives" })
        XCTAssertEqual(vm.whitelistPaths.count, 1)

        // Verify all 4 modes host cleanly at 760x520.
        for mode in DiskCleanupMode.allCases {
            vm.switchMode(to: mode, autoScan: false)
            let hosting = NSHostingView(
                rootView: DiskCleanupView(viewModel: vm)
                    .frame(width: 760, height: 520)
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 760, height: 520)
            hosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(hosting.frame.width, 760)
            XCTAssertEqual(hosting.frame.height, 520)
        }
    }

    private func makeStudioFixture(
        homeURL: URL,
        probes: CleanToolProbeSnapshot = .empty,
        onCapacityChanged: (@MainActor () -> Void)? = nil
    ) -> (
        viewModel: DiskCleanupStudioViewModel,
        trashedURLs: () -> [URL]
    ) {
        let suiteName = "LynxBarTests.StudioWindow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let settings = Settings(defaults: defaults)
        let trashedBox = OSAllocatedUnfairLock(initialState: [URL]())
        let fakeTrash = WindowTestTrashMover { url in
            trashedBox.withLock { $0.append(url) }
        }
        let runner = WindowTestCommandRunner(probes: probes)
        let scanner = FastDiskScanner(maxConcurrency: 2)
        let catalog = CleanupCatalog(
            homeURL: homeURL,
            scanner: scanner,
            minimumCandidateBytes: 1
        )
        let executor = DiskCleanupExecutor(
            reader: LocalDiskReadAdapter(homeURL: homeURL),
            trash: fakeTrash,
            ledger: SessionActionLedger(),
            commandRunner: runner,
            homeURL: homeURL,
            runningBundleIDsProvider: { [] }
        )

        let vm = DiskCleanupStudioViewModel(
            homeURL: homeURL,
            catalog: catalog,
            scanner: scanner,
            commandRunner: runner,
            uninstallInspector: AppUninstallInspector(
                applicationDirectories: [homeURL.appendingPathComponent("Applications", isDirectory: true)],
                homeURL: homeURL,
                scanner: scanner,
                runningBundleIDsProvider: { [] }
            ),
            executor: executor,
            coordinator: RemediationCoordinator(),
            directoryPicker: WindowTestDirectoryPicker(),
            fileRevealer: FakeDiskCleanupFileRevealer(),
            settings: settings,
            runningBundleIDsProvider: { [] },
            freeSpaceProvider: { ("Macintosh HD", 100_000_000_000) },
            fullDiskAccessProvider: { true },
            onCapacityChanged: onCapacityChanged
        )
        return (vm, { trashedBox.withLock { $0 } })
    }
}

@MainActor
private final class WindowTestDirectoryPicker: DiskCleanupDirectoryPicking {
    func chooseDirectory() async -> URL? {
        nil
    }
}

private struct WindowTestTrashMover: DiskTrashMoving {
    let onTrash: @Sendable (URL) -> Void

    func moveToTrash(_ url: URL) async throws -> URL {
        onTrash(url)
        return URL(fileURLWithPath: "/tmp/.Trash/\(url.lastPathComponent)")
    }
}

private struct WindowTestCommandRunner: CleanupCommandRunning {
    let probes: CleanToolProbeSnapshot

    func run(
        _ command: ManagedCleanupCommand,
        timeout: TimeInterval
    ) -> AsyncStream<ManagedCommandEvent> {
        AsyncStream { continuation in
            continuation.yield(.started(commandPreview: command.commandPreview))
            continuation.yield(.outputLine("Cleaned \(command.commandPreview)"))
            continuation.yield(.completed(exitCode: 0, duration: 0.02))
            continuation.finish()
        }
    }

    func probeDeveloperTools(
        homeURL: URL,
        scanner: FastDiskScanner
    ) async -> CleanToolProbeSnapshot {
        probes
    }
}
