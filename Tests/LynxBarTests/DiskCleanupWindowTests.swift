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

    func testClosingWindowReleasesCachedAnalyzeTreeAndScanLists() async throws {
        let mockHome = try makeTempDir("release-cache")
        let nestedFile = mockHome.appendingPathComponent("Projects/demo/blob.bin")
        try FileManager.default.createDirectory(
            at: nestedFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 0x33, count: 32_768).write(to: nestedFile)

        let fixture = makeStudioFixture(homeURL: mockHome)
        let controller = DiskCleanupWindowController(viewModel: fixture.viewModel)

        fixture.viewModel.scanAnalyze(at: mockHome)
        for _ in 0..<200 where fixture.viewModel.isScanningAnalyze {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(fixture.viewModel.analyzeTreeRoot)
        XCTAssertTrue(fixture.viewModel.hasScannedAnalyze)
        XCTAssertTrue(fixture.viewModel.hasCachedScanData)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))

        XCTAssertNil(fixture.viewModel.analyzeTreeRoot)
        XCTAssertTrue(fixture.viewModel.analyzeLargeFiles.isEmpty)
        XCTAssertTrue(fixture.viewModel.cleanItems.isEmpty)
        XCTAssertTrue(fixture.viewModel.purgeItems.isEmpty)
        XCTAssertTrue(fixture.viewModel.uninstallApps.isEmpty)
        XCTAssertFalse(fixture.viewModel.hasScannedAnalyze)
        XCTAssertFalse(fixture.viewModel.hasCachedScanData)
    }

    func testDrillingIntoTruncatedAnalyzeNodeTriggersFocusedScanAndBackReturns() async throws {
        let mockHome = try makeTempDir("drill-truncated")
        let packageFile = mockHome.appendingPathComponent("Demo.app/Contents/MacOS/exec.bin")
        try FileManager.default.createDirectory(
            at: packageFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 0x44, count: 16_384).write(to: packageFile)

        let fixture = makeStudioFixture(homeURL: mockHome)
        let vm = fixture.viewModel
        vm.scanAnalyze(at: mockHome)
        for _ in 0..<200 where vm.isScanningAnalyze {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let appNode = try XCTUnwrap(vm.analyzeVisibleTreeChildren.first { $0.name == "Demo.app" })
        XCTAssertTrue(appNode.hasUnloadedChildren)

        // Drilling into a truncated package node re-roots an on-demand scan so Contents/ becomes inspectable.
        vm.drillIntoAnalyzeNode(appNode)
        for _ in 0..<200 where vm.isScanningAnalyze {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.analyzeRootURL.lastPathComponent, "Demo.app")
        XCTAssertTrue(vm.analyzeVisibleTreeChildren.contains { $0.name == "Contents" })

        // Navigating back restores the previous root seamlessly.
        vm.navigateAnalyzeParent()
        for _ in 0..<200 where vm.isScanningAnalyze {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.analyzeRootURL, mockHome.standardizedFileURL.resolvingSymlinksInPath())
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

        // Verify all 4 modes host cleanly at 760x520 and minimum 680x460.
        for size in [NSSize(width: 760, height: 520), NSSize(width: 680, height: 460)] {
            for mode in DiskCleanupMode.allCases {
                vm.switchMode(to: mode, autoScan: false)
                let hosting = NSHostingView(
                    rootView: DiskCleanupView(viewModel: vm)
                        .frame(width: size.width, height: size.height)
                )
                hosting.frame = NSRect(origin: .zero, size: size)
                hosting.layoutSubtreeIfNeeded()
                XCTAssertEqual(hosting.frame.width, size.width)
                XCTAssertEqual(hosting.frame.height, size.height)
            }
        }
    }

    func testStudioViewModelStaleEvidenceRejectionFailedBatchSelectionPreservationAndLifecycleHardening() async throws {
        let mockHome = try makeTempDir("studio-state-machine")
        let derivedChild = mockHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/Proj/a.o")
        try FileManager.default.createDirectory(at: derivedChild.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 16_384).write(to: derivedChild)

        let probes = CleanToolProbeSnapshot(homebrewAvailable: true, homebrewCacheBytes: 32_768)
        let capacityCallbackCount = OSAllocatedUnfairLock(initialState: 0)
        let fixture = makeStudioFixture(
            homeURL: mockHome,
            probes: probes,
            commandExitCode: 1,
            onCapacityChanged: {
                capacityCallbackCount.withLock { $0 += 1 }
            }
        )
        let vm = fixture.viewModel

        // 1. Scan Clean -> select DerivedData -> prepare plan -> rescan Clean (bumps evidenceVersion!) -> confirm MUST reject!
        vm.scanClean()
        for _ in 0..<200 where vm.isScanningClean {
            try? await Task.sleep(for: .milliseconds(10))
        }
        vm.selectedCleanIDs = ["clean:xcode-derived-data"]
        vm.prepareCleanupFromCurrentSelection()
        for _ in 0..<100 where vm.pendingPlan == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(vm.pendingPlan)

        vm.scanClean()
        for _ in 0..<200 where vm.isScanningClean {
            try? await Task.sleep(for: .milliseconds(10))
        }

        vm.confirmAndExecutePendingPlan()
        for _ in 0..<100 where vm.isExecuting {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(vm.showExecutionOverlay, "Confirm failure must never leave execution overlay stuck open")
        XCTAssertFalse(vm.isExecuting)
        XCTAssertNotNil(vm.executionErrorMessage, "Stale evidence rejection must surface error banner")
        XCTAssertTrue(fixture.trashedURLs().isEmpty)
        XCTAssertEqual(capacityCallbackCount.withLock { $0 }, 0)

        // 2. All-failed command batch must NOT invoke onCapacityChanged and must keep failed ID selected.
        vm.selectedCleanIDs = ["clean:cmd-homebrew"]
        vm.prepareCleanupFromCurrentSelection()
        for _ in 0..<100 where vm.pendingPlan == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        vm.confirmAndExecutePendingPlan()
        for _ in 0..<200 where vm.isExecuting || vm.lastBatchResult == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.lastBatchResult?.completion, .failed)
        XCTAssertEqual(capacityCallbackCount.withLock { $0 }, 0, "Failed-only batch must not trigger onCapacityChanged")
        XCTAssertTrue(vm.selectedCleanIDs.contains("clean:cmd-homebrew"), "Failed task must remain selected")
        vm.dismissExecutionOverlay(rescan: false)

        // 3. Partial batch (DerivedData succeeds + Homebrew fails): clears ONLY succeeded ID, preserves failed ID, triggers onCapacityChanged.
        vm.selectedCleanIDs = ["clean:xcode-derived-data", "clean:cmd-homebrew"]
        vm.prepareCleanupFromCurrentSelection()
        for _ in 0..<100 where vm.pendingPlan == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        vm.confirmAndExecutePendingPlan()
        for _ in 0..<200 where vm.isExecuting || vm.lastBatchResult == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.lastBatchResult?.completion, .partial)
        XCTAssertFalse(vm.selectedCleanIDs.contains("clean:xcode-derived-data"), "Succeeded task ID must be cleared")
        XCTAssertTrue(vm.selectedCleanIDs.contains("clean:cmd-homebrew"), "Failed task ID must be preserved")
        XCTAssertEqual(capacityCallbackCount.withLock { $0 }, 1)

        // 4. cancelActiveWork resets overlay and cancels any pending plan in coordinator.
        vm.dismissExecutionOverlay(rescan: false)
        vm.selectedCleanIDs = ["clean:cmd-homebrew"]
        vm.prepareCleanupFromCurrentSelection()
        for _ in 0..<100 where vm.pendingPlan == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let cancelledPlanID = try XCTUnwrap(vm.pendingPlan?.id)
        vm.cancelActiveWork()
        XCTAssertNil(vm.pendingPlan)
        XCTAssertFalse(vm.showExecutionOverlay)
        XCTAssertFalse(vm.isExecuting)
        for _ in 0..<100 {
            let state = await fixture.coordinator.snapshot(for: cancelledPlanID)?.state
            if state == .cancelled { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let snapshotState = await fixture.coordinator.snapshot(for: cancelledPlanID)?.state
        XCTAssertEqual(snapshotState, .cancelled)
    }

    func testStudioViewModelUninstallSearchSyncResetToDefaultsPurgeClearAndEphemeralPurge() async throws {
        let mockHome = try makeTempDir("studio-sync")
        let appsDir = mockHome.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)

        func makeApp(_ folder: String, bundleID: String, displayName: String) throws -> URL {
            let bundle = appsDir.appendingPathComponent(folder, isDirectory: true)
            let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleIdentifier": bundleID,
                "CFBundleDisplayName": displayName,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            try Data(repeating: 0x22, count: 8_192).write(to: contents.appendingPathComponent("bin"))
            return bundle
        }

        let alphaBundle = try makeApp("AlphaTool.app", bundleID: "com.acme.alpha", displayName: "AlphaTool")
        let betaBundle = try makeApp("BetaTool.app", bundleID: "com.acme.beta", displayName: "BetaTool")

        let workspace = mockHome.appendingPathComponent("CodeWS", isDirectory: true)
        let project = workspace.appendingPathComponent("demo-js", isDirectory: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: project.appendingPathComponent("package.json"))
        try Data(repeating: 0x33, count: 4_096).write(to: project.appendingPathComponent("node_modules/pkg/index.js"))

        let fixture = makeStudioFixture(homeURL: mockHome)
        let vm = fixture.viewModel

        // 1. Uninstall search syncs selectedUninstallAppID and selectedUninstallURLs automatically.
        vm.scanUninstall()
        for _ in 0..<200 where vm.isScanningUninstall {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.uninstallApps.count, 2)
        XCTAssertEqual(vm.selectedUninstallApp?.bundleURL, alphaBundle)
        XCTAssertTrue(vm.selectedUninstallURLs.contains(alphaBundle))

        vm.uninstallSearchText = "Beta"
        XCTAssertEqual(vm.selectedUninstallApp?.bundleURL, betaBundle)
        XCTAssertTrue(vm.selectedUninstallURLs.contains(betaBundle))
        XCTAssertFalse(vm.selectedUninstallURLs.contains(alphaBundle))

        vm.uninstallSearchText = "NonExistentAppXYZ"
        XCTAssertNil(vm.selectedUninstallApp)
        XCTAssertTrue(vm.selectedUninstallURLs.isEmpty)

        vm.uninstallSearchText = ""
        XCTAssertEqual(vm.selectedUninstallApp?.bundleURL, alphaBundle)

        // Whitelisting an app removes it from uninstallApps and updates selection.
        vm.addToWhitelist(alphaBundle)
        XCTAssertEqual(vm.uninstallApps.map(\.bundleURL), [betaBundle])
        XCTAssertEqual(vm.selectedUninstallApp?.bundleURL, betaBundle)

        // Removing from whitelist invalidates cached scan flags.
        let whitelistedPath = try XCTUnwrap(vm.whitelistPaths.first)
        vm.switchMode(to: .analyze, autoScan: false)
        vm.removeFromWhitelist(whitelistedPath)
        XCTAssertFalse(vm.hasScannedUninstall)
        XCTAssertFalse(vm.hasScannedClean)
        XCTAssertFalse(vm.hasScannedPurge)

        // 2. scanPurgeEphemeral must NOT persist workspace roots into Settings / UserDefaults.
        vm.scanPurgeEphemeral(roots: [workspace])
        for _ in 0..<200 where vm.isScanningPurge {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.purgeItems.count, 1)
        XCTAssertTrue(fixture.settings.diskCleanupWorkspaceRoots.isEmpty, "Ephemeral QA purge must not pollute Settings")

        // 3. Settings.resetToDefaults clears workspaceRoots, purgeItems, and selectedPurgeIDs.
        vm.addWorkspaceRoot(workspace)
        for _ in 0..<200 where vm.isScanningPurge {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.purgeItems.count, 1)
        vm.selectedPurgeIDs = Set(vm.purgeItems.map(\.id))

        fixture.settings.resetToDefaults(syncLaunchAtLogin: false)
        XCTAssertTrue(vm.workspaceRoots.isEmpty)
        XCTAssertTrue(vm.purgeItems.isEmpty)
        XCTAssertTrue(vm.selectedPurgeIDs.isEmpty)
        XCTAssertFalse(vm.hasScannedPurge)
    }

    private func makeStudioFixture(
        homeURL: URL,
        probes: CleanToolProbeSnapshot = .empty,
        commandExitCode: Int32 = 0,
        onCapacityChanged: (@MainActor () -> Void)? = nil
    ) -> (
        viewModel: DiskCleanupStudioViewModel,
        coordinator: RemediationCoordinator,
        settings: LynxBar.Settings,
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
        let runner = WindowTestCommandRunner(probes: probes, exitCode: commandExitCode)
        let scanner = FastDiskScanner(maxConcurrency: 2)
        let catalog = CleanupCatalog(
            homeURL: homeURL,
            scanner: scanner,
            minimumCandidateBytes: 1
        )
        let coordinator = RemediationCoordinator()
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
            coordinator: coordinator,
            directoryPicker: WindowTestDirectoryPicker(),
            fileRevealer: FakeDiskCleanupFileRevealer(),
            settings: settings,
            runningBundleIDsProvider: { [] },
            freeSpaceProvider: { ("Macintosh HD", 100_000_000_000) },
            fullDiskAccessProvider: { true },
            onCapacityChanged: onCapacityChanged
        )
        return (vm, coordinator, settings, { trashedBox.withLock { $0 } })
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
    let exitCode: Int32

    func run(
        _ command: ManagedCleanupCommand,
        timeout: TimeInterval
    ) -> AsyncStream<ManagedCommandEvent> {
        let code = exitCode
        return AsyncStream { continuation in
            continuation.yield(.started(commandPreview: command.commandPreview))
            continuation.yield(.outputLine("Cleaned \(command.commandPreview)"))
            continuation.yield(.completed(exitCode: code, duration: 0.02))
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
