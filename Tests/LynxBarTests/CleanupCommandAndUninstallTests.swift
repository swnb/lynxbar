import Foundation
import os
import XCTest
@testable import LynxBar

final class CleanupCommandAndUninstallTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarCmdUnin-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func writeExecutableScript(
        in dir: URL,
        name: String,
        body: String,
        permissions: Int = 0o755
    ) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let content = "#!/bin/sh\n" + body + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        return url
    }

    private func writeMockApp(
        in appsDir: URL,
        folderName: String,
        bundleID: String,
        displayName: String,
        version: String = "1.2.3",
        payloadBytes: Int = 16_384
    ) throws -> URL {
        let bundleURL = appsDir.appendingPathComponent(folderName, isDirectory: true)
        let contentsDir = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleDisplayName": displayName,
            "CFBundleShortVersionString": version,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))
        try Data(repeating: 0x11, count: payloadBytes)
            .write(to: contentsDir.appendingPathComponent("app.bin"))
        return bundleURL
    }

    // MARK: - TrustedExecutableResolver & CleanupCommandRunner

    func testTrustedExecutableResolverRejectsWorldWritableAndShellBinaries() throws {
        let binDir = try makeTempDir("bins")
        _ = try writeExecutableScript(in: binDir, name: "brew", body: "echo ok", permissions: 0o755)
        _ = try writeExecutableScript(in: binDir, name: "npm", body: "echo unsafe", permissions: 0o777)
        _ = try writeExecutableScript(in: binDir, name: "sh", body: "echo shell", permissions: 0o755)

        let resolver = TrustedExecutableResolver(searchDirectories: [binDir.path])
        XCTAssertNotNil(resolver.resolve("brew"))
        XCTAssertNil(resolver.resolve("npm"), "World-writable binary must be rejected")
        XCTAssertNil(resolver.resolve("sh"), "Shell binaries must be rejected")
        XCTAssertNil(resolver.resolve("zsh"))
        XCTAssertNil(resolver.resolve("../brew"))
        XCTAssertNil(resolver.resolve("/usr/bin/true"))
    }

    func testCleanupCommandRunnerStreamsANSIStrippedLinesAndHandlesTimeoutAndCancel() async throws {
        let binDir = try makeTempDir("runner-bins")
        _ = try writeExecutableScript(
            in: binDir,
            name: "brew",
            body: """
            printf '\\033[32mArgs: %s %s\\033[0m\\n' "$1" "$2"
            echo "Removing cached bottles..."
            echo "Done"
            """
        )
        _ = try writeExecutableScript(
            in: binDir,
            name: "npm",
            body: """
            echo "starting slow npm"
            sleep 10
            echo "never reached"
            """
        )

        let runner = CleanupCommandRunner(resolver: TrustedExecutableResolver(searchDirectories: [binDir.path]))

        // 1. Streaming stdout with ANSI stripping and exact fixed arguments
        var lines: [String] = []
        var exitCode: Int32?
        for await event in runner.run(.homebrewCleanup, timeout: 5) {
            switch event {
            case .outputLine(let line):
                lines.append(line)
            case .completed(let code, _):
                exitCode = code
            default:
                break
            }
        }
        XCTAssertEqual(exitCode, 0)
        XCTAssertEqual(lines, ["Args: cleanup -s", "Removing cached bottles...", "Done"])

        // 2. Timeout terminates hung child cleanly via SIGTERM
        var timedOut = false
        for await event in runner.run(.npmCacheClean, timeout: 0.3) {
            if case .timedOut = event {
                timedOut = true
            }
        }
        XCTAssertTrue(timedOut, "Slow command must time out and terminate child process")

        // 3. Cancellation aborts stream immediately without hanging
        let cancelTask = Task {
            for await event in runner.run(.npmCacheClean, timeout: 10) {
                if case .outputLine = event {
                    break
                }
            }
        }
        await cancelTask.value

        // 4. Invalid Ollama model name & missing binary report .unavailable
        var invalidUnavailable = false
        for await event in runner.run(.ollamaRemoveModel("-rf"), timeout: 2) {
            if case .unavailable = event { invalidUnavailable = true }
        }
        XCTAssertTrue(invalidUnavailable)

        var missingUnavailable = false
        for await event in runner.run(.yarnCacheClean, timeout: 2) {
            if case .unavailable = event { missingUnavailable = true }
        }
        XCTAssertTrue(missingUnavailable)
    }

    func testProbeOutputParsersDecodeSimctlDockerOllamaAndSnapshots() async {
        let simctlJSON = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-17-0": [
              {"name": "iPhone 15", "dataPathSize": 400000000},
              {"name": "iPhone 15 Pro", "dataPathSize": 600000000}
            ]
          }
        }
        """
        let simctl = await CleanupCommandRunner.parseUnavailableSimulatorsJSON(simctlJSON)
        XCTAssertEqual(simctl.count, 2)
        XCTAssertEqual(simctl.bytes, 1_000_000_000)

        let dockerOut = """
        Images\t1.5GB (40%)
        Containers\t0B
        Local Volumes\t200MB (10%)
        Build Cache\t2.4GB
        """
        let docker = CleanupCommandRunner.parseDockerSystemDF(dockerOut)
        XCTAssertEqual(docker.imagesBytes, 1_500_000_000)
        XCTAssertEqual(docker.builderBytes, 2_400_000_000)

        let ollamaOut = """
        NAME                ID              SIZE      MODIFIED
        llama3.2:latest     a80c4f17acd5    2.0 GB    2 weeks ago
        qwen2.5-coder:7b    b90d5e28bde6    4.7 GB    3 days ago
        """
        let ollama = CleanupCommandRunner.parseOllamaList(ollamaOut)
        XCTAssertEqual(ollama.map(\.name), ["llama3.2:latest", "qwen2.5-coder:7b"])
        XCTAssertEqual(ollama.first?.bytes, 2_000_000_000)

        let snapshotsOut = """
        Snapshots for disk /:
        com.apple.TimeMachine.2026-12-04-090000.local
        com.apple.TimeMachine.2026-12-04-100000.local
        """
        let snapshots = CleanupCommandRunner.parseLocalSnapshots(snapshotsOut)
        XCTAssertEqual(snapshots, ["2026-12-04-090000", "2026-12-04-100000"])
    }

    // MARK: - AppUninstallInspector

    func testAppUninstallInspectorMapsExactBundleIDSkipsAppleAndFlagsRunningApps() async throws {
        let mockHome = try makeTempDir("uninstall-home")
        let appsDir = mockHome.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)

        _ = try writeMockApp(
            in: appsDir,
            folderName: "SparkleTool.app",
            bundleID: "com.acme.sparkletool",
            displayName: "SparkleTool",
            payloadBytes: 32_768
        )
        _ = try writeMockApp(
            in: appsDir,
            folderName: "RunningChat.app",
            bundleID: "com.acme.runningchat",
            displayName: "RunningChat",
            payloadBytes: 16_384
        )
        _ = try writeMockApp(
            in: appsDir,
            folderName: "AppleHelper.app",
            bundleID: "com.apple.helper",
            displayName: "AppleHelper"
        )
        _ = try writeMockApp(
            in: appsDir,
            folderName: "LynxBar.app",
            bundleID: "com.swnb.LynxBar",
            displayName: "LynxBar"
        )

        // Exact related items for SparkleTool
        let supportDir = mockHome.appendingPathComponent("Library/Application Support/SparkleTool", isDirectory: true)
        let cacheDir = mockHome.appendingPathComponent("Library/Caches/com.acme.sparkletool", isDirectory: true)
        let prefsFile = mockHome.appendingPathComponent("Library/Preferences/com.acme.sparkletool.plist")
        // Unrelated substring-similar preference that must NEVER match!
        let unrelatedPrefs = mockHome.appendingPathComponent("Library/Preferences/com.acme.sparkletool.extra.plist")

        for url in [
            supportDir.appendingPathComponent("db.sqlite"),
            cacheDir.appendingPathComponent("thumb.bin"),
            prefsFile,
            unrelatedPrefs,
        ] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x22, count: 8_192).write(to: url)
        }

        let inspector = AppUninstallInspector(
            applicationDirectories: [appsDir],
            homeURL: mockHome,
            scanner: FastDiskScanner(maxConcurrency: 2),
            runningBundleIDsProvider: { ["com.acme.runningchat"] }
        )

        let apps = await inspector.discoverInstalledApps()
        XCTAssertEqual(apps.map(\.bundleID), ["com.acme.sparkletool", "com.acme.runningchat"])

        let sparkle = try XCTUnwrap(apps.first { $0.bundleID == "com.acme.sparkletool" })
        XCTAssertFalse(sparkle.isRunning)
        XCTAssertEqual(sparkle.relatedItems.count, 3)
        XCTAssertFalse(
            sparkle.relatedItems.contains { $0.url.lastPathComponent == "com.acme.sparkletool.extra.plist" },
            "Fuzzy substring plist matches must never be included"
        )

        let running = try XCTUnwrap(apps.first { $0.bundleID == "com.acme.runningchat" })
        XCTAssertTrue(running.isRunning)
    }

    // MARK: - DiskCleanupExecutor V2 Studio Batch

    func testStudioBatchEnforcesPermitRiskDirectoryContentsOnlyAndRunningAppGuard() async throws {
        let mockHome = try makeTempDir("studio-exec-home")
        let cacheDir = mockHome.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        let childA = cacheDir.appendingPathComponent("BuildA", isDirectory: true)
        let childB = cacheDir.appendingPathComponent("BuildB", isDirectory: true)
        try FileManager.default.createDirectory(at: childA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: childB, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 4_096).write(to: childA.appendingPathComponent("a.o"))
        try Data(repeating: 0x33, count: 4_096).write(to: childB.appendingPathComponent("b.o"))

        let appsDir = mockHome.appendingPathComponent("Applications", isDirectory: true)
        let runningBundle = try writeMockApp(
            in: appsDir,
            folderName: "BusyApp.app",
            bundleID: "com.acme.busy",
            displayName: "BusyApp"
        )

        let trashedCollector = OSAllocatedUnfairLock(initialState: [URL]())
        let fakeTrash = RecordingTrashMover { url in
            trashedCollector.withLock { $0.append(url) }
        }
        let mockCmdRunner = StubCommandRunner(lines: ["Pruned 1.2 GB"], exitCode: 0)
        let ledger = SessionActionLedger()
        let coordinator = RemediationCoordinator()
        let executor = DiskCleanupExecutor(
            reader: LocalDiskReadAdapter(homeURL: mockHome),
            trash: fakeTrash,
            ledger: ledger,
            commandRunner: mockCmdRunner,
            homeURL: mockHome,
            runningBundleIDsProvider: { ["com.acme.busy"] }
        )

        let trashTask = StudioCleanupTask(
            id: "task-derived",
            title: "Xcode DerivedData",
            estimatedBytes: 8_192,
            action: .moveToTrash([
                StudioTrashTarget(
                    url: cacheDir,
                    scope: .catalogRule(allowedParents: [mockHome.appendingPathComponent("Library/Developer/Xcode")]),
                    kind: .directoryContentsOnly
                )
            ])
        )
        let runningTask = StudioCleanupTask(
            id: "task-running-app",
            title: "BusyApp",
            estimatedBytes: 16_384,
            action: .moveToTrash([
                StudioTrashTarget(
                    url: runningBundle,
                    scope: .appUninstall(
                        bundleURL: runningBundle,
                        bundleID: "com.acme.busy",
                        appDisplayName: "BusyApp"
                    ),
                    kind: .appBundleAndLeftovers
                )
            ]),
            runningBundleIDToGuard: "com.acme.busy"
        )
        let cmdTask = StudioCleanupTask(
            id: "task-brew",
            title: "Homebrew",
            estimatedBytes: 50_000,
            action: .managedCommand(.homebrewCleanup)
        )

        // 1. Mixed batch with managed command MUST reject .recoverable permit!
        let wrongEvidence = UUID()
        let wrongSelection = UUID()
        let wrongPrepared = await coordinator.prepare(
            kind: .diskReclamation,
            evidenceVersion: wrongEvidence,
            selectionID: wrongSelection,
            risk: .recoverable
        )
        let wrongPermit = try await coordinator.confirm(
            preparedID: wrongPrepared.id,
            evidenceVersion: wrongEvidence,
            selectionID: wrongSelection,
            risk: .recoverable
        )
        let wrongPlan = PreparedStudioCleanupPlan(
            remediation: wrongPrepared,
            mode: .clean,
            tasks: [trashTask, cmdTask],
            estimatedTrashBytes: 8_192,
            estimatedCommandBytes: 50_000
        )
        do {
            _ = try await executor.executeStudioBatch(plan: wrongPlan, permit: wrongPermit)
            XCTFail("Expected invalidExecutionPermit when managed command uses .recoverable risk")
        } catch let error as DiskCleanupError {
            XCTAssertEqual(error, .invalidExecutionPermit)
        }

        // 2. Properly prepared .disruptive batch executes Trash children, skips running app, and streams command output!
        let evidence = UUID()
        let selection = UUID()
        let prepared = await coordinator.prepare(
            kind: .diskReclamation,
            evidenceVersion: evidence,
            selectionID: selection,
            risk: .disruptive
        )
        let permit = try await coordinator.confirm(
            preparedID: prepared.id,
            evidenceVersion: evidence,
            selectionID: selection,
            risk: .disruptive
        )
        let plan = PreparedStudioCleanupPlan(
            remediation: prepared,
            mode: .clean,
            tasks: [trashTask, runningTask, cmdTask],
            estimatedTrashBytes: 24_576,
            estimatedCommandBytes: 50_000
        )

        let streamedEvents = OSAllocatedUnfairLock(initialState: [StudioTaskExecutionEvent]())
        let batchResult = try await executor.executeStudioBatch(plan: plan, permit: permit) { event in
            streamedEvents.withLock { $0.append(event) }
        }

        // Parent DerivedData directory shell must NOT be trashed; only BuildA & BuildB children!
        let trashedNames = Set(trashedCollector.withLock { $0.map(\.lastPathComponent) })
        XCTAssertEqual(trashedNames, ["BuildA", "BuildB"])
        XCTAssertFalse(trashedNames.contains("DerivedData"))
        XCTAssertFalse(trashedNames.contains("BusyApp.app"))

        XCTAssertEqual(batchResult.items.count, 3)
        XCTAssertEqual(batchResult.items[0].outcome, .succeeded)
        XCTAssertEqual(batchResult.items[0].trashedCount, 2)
        XCTAssertEqual(batchResult.items[1].outcome, .skippedRunning)
        XCTAssertEqual(batchResult.items[2].outcome, .succeeded)
        XCTAssertEqual(batchResult.items[2].exitCode, 0)
        XCTAssertEqual(batchResult.items[2].logLines, ["Pruned 1.2 GB"])

        let events = streamedEvents.withLock { $0 }
        XCTAssertTrue(events.contains(.commandOutput(taskID: "task-brew", line: "Pruned 1.2 GB")))

        let ledgerEntries = await ledger.entries(for: plan.id)
        XCTAssertEqual(ledgerEntries.count, 3)

        // 3. Replaying the same plan ID must throw .alreadyExecuted.
        do {
            _ = try await executor.executeStudioBatch(plan: plan, permit: permit)
            XCTFail("Re-executing consumed plan must throw alreadyExecuted")
        } catch let error as DiskCleanupError {
            XCTAssertEqual(error, .alreadyExecuted)
        }
    }

    func testTrustedExecutableResolverRejectsUntrustedPATHAndAllowsGroupWritableHomebrewDir() throws {
        let root = try makeTempDir("path-hardening")
        let worldWritableDir = root.appendingPathComponent("world-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: worldWritableDir, withIntermediateDirectories: true)
        _ = try writeExecutableScript(in: worldWritableDir, name: "brew", body: "echo hijacked", permissions: 0o755)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: worldWritableDir.path)

        let groupWritableDir = root.appendingPathComponent("homebrew-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: groupWritableDir, withIntermediateDirectories: true)
        _ = try writeExecutableScript(in: groupWritableDir, name: "uv", body: "echo ok", permissions: 0o755)
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: groupWritableDir.path)

        let prodResolver = TrustedExecutableResolver(
            searchDirectories: nil,
            homeURL: root,
            pathEnvironment: ".:/tmp:\(worldWritableDir.path):\(groupWritableDir.path)"
        )
        XCTAssertFalse(prodResolver.searchDirectories.contains("."))
        XCTAssertFalse(prodResolver.searchDirectories.contains("/tmp"))
        XCTAssertFalse(prodResolver.searchDirectories.contains(worldWritableDir.path))
        XCTAssertTrue(prodResolver.searchDirectories.contains(groupWritableDir.path))
        XCTAssertEqual(prodResolver.resolve("uv")?.deletingLastPathComponent().path, groupWritableDir.path)

        // Even explicit searchDirectories injection rejects a world-writable directory itself.
        let injectedWorldResolver = TrustedExecutableResolver(searchDirectories: [worldWritableDir.path])
        XCTAssertNil(injectedWorldResolver.resolve("brew"))
    }

    func testCommandRunnerHandlesPreLaunchCancelReadOnlyCancelSpacelessOllamaAndCharsetANSI() async throws {
        let binDir = try makeTempDir("runner-hardening")
        let markerURL = binDir.appendingPathComponent("ran.marker")
        _ = try writeExecutableScript(
            in: binDir,
            name: "ollama",
            body: """
            echo ran > "\(markerURL.path)"
            sleep 10
            """
        )
        _ = try writeExecutableScript(
            in: binDir,
            name: "npm",
            body: """
            sleep 10
            """
        )

        // 1. Pre-cancelled read-only probe never launches child binary.
        let runner = CleanupCommandRunner(resolver: TrustedExecutableResolver(searchDirectories: [binDir.path]))
        let preCancelledTask = Task { () -> [OllamaModelProbeEntry] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await runner.probeOllamaModels()
        }
        let preCancelledModels = await preCancelledTask.value
        XCTAssertTrue(preCancelledModels.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))

        // 2. Cancelling an in-flight read-only probe with an explicit grandchild aborts promptly instead of waiting 10s.
        _ = try writeExecutableScript(
            in: binDir,
            name: "docker",
            body: """
            sleep 10 &
            CHILD_PID=$!
            wait "$CHILD_PID"
            """
        )
        let startedAt = ProcessInfo.processInfo.systemUptime
        let probeTask = Task {
            await runner.probeOllamaModels()
        }
        try? await Task.sleep(for: .milliseconds(120))
        probeTask.cancel()
        let cancelledModels = await probeTask.value
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        XCTAssertTrue(cancelledModels.isEmpty)
        XCTAssertLessThan(elapsed, 2.0, "Task cancellation must terminate read-only probe immediately")

        let grandchildStart = ProcessInfo.processInfo.systemUptime
        let grandchildProbeTask = Task {
            await runner.probeDockerDiskUsage()
        }
        try? await Task.sleep(for: .milliseconds(150))
        grandchildProbeTask.cancel()
        let cancelledDocker = await grandchildProbeTask.value
        let grandchildElapsed = ProcessInfo.processInfo.systemUptime - grandchildStart
        XCTAssertEqual(cancelledDocker.builderBytes, 0)
        XCTAssertEqual(cancelledDocker.imagesBytes, 0)
        XCTAssertLessThan(
            grandchildElapsed,
            2.0,
            "Task cancellation must terminate probe grandchildren holding stdout open"
        )

        // 3. Repeated rapid pre-launch/mid-launch cancellation of run() never crashes on suspended timer.
        for _ in 0..<5 {
            let rapid = Task {
                for await _ in runner.run(.npmCacheClean, timeout: 10) {}
            }
            rapid.cancel()
            await rapid.value
        }

        // 4. Space-less Ollama sizes, untrimmed model arguments, and 3-byte charset ANSI sequences.
        let spacelessOllama = """
        NAME                ID              SIZE     MODIFIED
        llama3.2:latest     a80c4f17acd5    2.0GB    2 weeks ago
        qwen2.5:7b          b90d5e28bde6    4.7 GB   3 days ago
        """
        let parsed = CleanupCommandRunner.parseOllamaList(spacelessOllama)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].bytes, 2_000_000_000)
        XCTAssertEqual(parsed[1].bytes, 4_700_000_000)

        XCTAssertEqual(
            ManagedCleanupCommand.ollamaRemoveModel("  llama3.2:latest \n").arguments,
            ["rm", "llama3.2:latest"]
        )
        XCTAssertEqual(
            CleanupCommandRunner.stripANSI("\u{1B}(BHello\u{1B})0 World"),
            "Hello World"
        )
    }

    func testAppUninstallInspectorRejectsTraversalBundleIDsAndGenericNames() async throws {
        let mockHome = try makeTempDir("uninstall-hardening")
        let appsDir = mockHome.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)

        _ = try writeMockApp(
            in: appsDir,
            folderName: "Evil.app",
            bundleID: "../../.ssh",
            displayName: "Evil"
        )
        _ = try writeMockApp(
            in: appsDir,
            folderName: "NotesHelper.app",
            bundleID: "com.acme.noteshelper",
            displayName: "MobileSync"
        )

        let mobileSync = mockHome.appendingPathComponent("Library/Application Support/MobileSync/backup.db")
        try FileManager.default.createDirectory(
            at: mobileSync.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 0x55, count: 4_096).write(to: mobileSync)

        let inspector = AppUninstallInspector(
            applicationDirectories: [appsDir],
            homeURL: mockHome,
            scanner: FastDiskScanner(maxConcurrency: 2),
            runningBundleIDsProvider: { [] }
        )
        let apps = await inspector.discoverInstalledApps()
        XCTAssertEqual(apps.map(\.bundleID), ["com.acme.noteshelper"], "Traversal bundleID app must be skipped")
        XCTAssertTrue(
            try XCTUnwrap(apps.first).relatedItems.isEmpty,
            "Generic/protected displayName MobileSync must never match ~/Library/Application Support/MobileSync"
        )
    }

    func testExecutorDirectoryContentsOnlyGuardsAgainstSymlinkSwapAndReportsStopCancellation() async throws {
        let mockHome = try makeTempDir("exec-toctou")
        let cacheDir = mockHome.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        let childA = cacheDir.appendingPathComponent("Alpha", isDirectory: true)
        let childB = cacheDir.appendingPathComponent("Beta", isDirectory: true)
        let outsideDir = try makeTempDir("outside-victim")
        let victimA = outsideDir.appendingPathComponent("Alpha", isDirectory: true)
        let victimB = outsideDir.appendingPathComponent("Beta", isDirectory: true)
        for dir in [childA, childB, victimA, victimB] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 0x10, count: 1_024).write(to: dir.appendingPathComponent("data.bin"))
        }

        // Swap DerivedData -> symlink(outsideDir) right after the first child is trashed!
        let movedBackup = mockHome.appendingPathComponent("DerivedDataBackup", isDirectory: true)
        let trashedLog = OSAllocatedUnfairLock(initialState: [URL]())
        let swappedFlag = OSAllocatedUnfairLock(initialState: false)
        let swappingTrash = RecordingTrashMover { url in
            trashedLog.withLock { $0.append(url) }
            let shouldSwap = swappedFlag.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldSwap {
                try? FileManager.default.moveItem(at: cacheDir, to: movedBackup)
                try? FileManager.default.createSymbolicLink(at: cacheDir, withDestinationURL: outsideDir)
            }
        }

        let coordinator = RemediationCoordinator()
        let executor = DiskCleanupExecutor(
            reader: LocalDiskReadAdapter(homeURL: mockHome),
            trash: swappingTrash,
            ledger: SessionActionLedger(),
            commandRunner: StubCommandRunner(lines: [], exitCode: 0),
            homeURL: mockHome,
            runningBundleIDsProvider: { [] }
        )

        let swapTask = StudioCleanupTask(
            id: "task-toctou",
            title: "DerivedData",
            estimatedBytes: 4_096,
            action: .moveToTrash([
                StudioTrashTarget(
                    url: cacheDir,
                    scope: .catalogRule(allowedParents: [mockHome.appendingPathComponent("Library/Developer/Xcode")]),
                    kind: .directoryContentsOnly
                )
            ])
        )
        let evidence = UUID()
        let selection = UUID()
        let prepared = await coordinator.prepare(
            kind: .diskReclamation,
            evidenceVersion: evidence,
            selectionID: selection,
            risk: .recoverable
        )
        let permit = try await coordinator.confirm(
            preparedID: prepared.id,
            evidenceVersion: evidence,
            selectionID: selection,
            risk: .recoverable
        )
        let plan = PreparedStudioCleanupPlan(
            remediation: prepared,
            mode: .clean,
            tasks: [swapTask],
            estimatedTrashBytes: 4_096,
            estimatedCommandBytes: 0
        )

        let swapResult = try await executor.executeStudioBatch(plan: plan, permit: permit)
        XCTAssertEqual(swapResult.items.first?.outcome, .partial, "TOCTOU symlink swap mid-loop must abort as .partial")
        XCTAssertEqual(swapResult.items.first?.trashedCount, 1)
        XCTAssertEqual(trashedLog.withLock { $0.count }, 1, "Second child behind swapped symlink must NEVER be trashed")

        // Stop cancellation during a running managed command must report .cancelled (never .failed).
        let binDir = try makeTempDir("exec-cancel-bins")
        _ = try writeExecutableScript(in: binDir, name: "npm", body: "echo start; sleep 10")
        let realRunner = CleanupCommandRunner(resolver: TrustedExecutableResolver(searchDirectories: [binDir.path]))
        let cancelExecutor = DiskCleanupExecutor(
            reader: LocalDiskReadAdapter(homeURL: mockHome),
            trash: RecordingTrashMover { _ in },
            ledger: SessionActionLedger(),
            commandRunner: realRunner,
            homeURL: mockHome,
            runningBundleIDsProvider: { [] }
        )
        let cmdEvidence = UUID()
        let cmdSelection = UUID()
        let cmdPrepared = await coordinator.prepare(
            kind: .diskReclamation,
            evidenceVersion: cmdEvidence,
            selectionID: cmdSelection,
            risk: .disruptive
        )
        let cmdPermit = try await coordinator.confirm(
            preparedID: cmdPrepared.id,
            evidenceVersion: cmdEvidence,
            selectionID: cmdSelection,
            risk: .disruptive
        )
        let cmdPlan = PreparedStudioCleanupPlan(
            remediation: cmdPrepared,
            mode: .clean,
            tasks: [
                StudioCleanupTask(
                    id: "task-slow-npm",
                    title: "npm Cache",
                    estimatedBytes: 1_024,
                    action: .managedCommand(.npmCacheClean)
                )
            ],
            estimatedTrashBytes: 0,
            estimatedCommandBytes: 1_024
        )

        let runTask = Task {
            try await cancelExecutor.executeStudioBatch(plan: cmdPlan, permit: cmdPermit)
        }
        try? await Task.sleep(for: .milliseconds(150))
        runTask.cancel()
        let cancelBatch = try await runTask.value
        XCTAssertEqual(cancelBatch.items.first?.outcome, .cancelled)
        XCTAssertEqual(cancelBatch.completion, .cancelled)

        // Stop cancellation inside directoryContentsOnly inner loop must report .partial (never .succeeded).
        let cancelCacheDir = mockHome.appendingPathComponent("Library/Caches/CancelTarget", isDirectory: true)
        for name in ["One", "Two"] {
            let dir = cancelCacheDir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 0x01, count: 512).write(to: dir.appendingPathComponent("f.bin"))
        }
        let taskHandleBox = OSAllocatedUnfairLock<Task<StudioCleanupBatchResult, Error>?>(initialState: nil)
        let cancellingTrash = RecordingTrashMover { _ in
            taskHandleBox.withLock { $0 }?.cancel()
        }
        let cancelDirExecutor = DiskCleanupExecutor(
            reader: LocalDiskReadAdapter(homeURL: mockHome),
            trash: cancellingTrash,
            ledger: SessionActionLedger(),
            commandRunner: StubCommandRunner(lines: [], exitCode: 0),
            homeURL: mockHome,
            runningBundleIDsProvider: { [] }
        )
        let dirEv = UUID()
        let dirSel = UUID()
        let dirPrep = await coordinator.prepare(
            kind: .diskReclamation,
            evidenceVersion: dirEv,
            selectionID: dirSel,
            risk: .recoverable
        )
        let dirPermit = try await coordinator.confirm(
            preparedID: dirPrep.id,
            evidenceVersion: dirEv,
            selectionID: dirSel,
            risk: .recoverable
        )
        let dirPlan = PreparedStudioCleanupPlan(
            remediation: dirPrep,
            mode: .clean,
            tasks: [
                StudioCleanupTask(
                    id: "task-cancel-dir",
                    title: "CancelTarget",
                    estimatedBytes: 2_048,
                    action: .moveToTrash([
                        StudioTrashTarget(
                            url: cancelCacheDir,
                            scope: .catalogRule(allowedParents: [mockHome.appendingPathComponent("Library/Caches")]),
                            kind: .directoryContentsOnly
                        )
                    ])
                )
            ],
            estimatedTrashBytes: 2_048,
            estimatedCommandBytes: 0
        )
        let dirRunTask = Task {
            try await cancelDirExecutor.executeStudioBatch(plan: dirPlan, permit: dirPermit)
        }
        taskHandleBox.withLock { $0 = dirRunTask }
        let dirCancelResult = try await dirRunTask.value
        XCTAssertEqual(dirCancelResult.items.first?.outcome, .partial)
        XCTAssertEqual(dirCancelResult.items.first?.trashedCount, 1)
    }
}

private struct RecordingTrashMover: DiskTrashMoving {
    let onTrash: @Sendable (URL) -> Void

    func moveToTrash(_ url: URL) async throws -> URL {
        onTrash(url)
        return URL(fileURLWithPath: "/tmp/.Trash/\(url.lastPathComponent)")
    }
}

private struct StubCommandRunner: CleanupCommandRunning {
    let lines: [String]
    let exitCode: Int32

    func run(
        _ command: ManagedCleanupCommand,
        timeout: TimeInterval
    ) -> AsyncStream<ManagedCommandEvent> {
        let lines = self.lines
        let exitCode = self.exitCode
        return AsyncStream { continuation in
            continuation.yield(.started(commandPreview: command.commandPreview))
            for line in lines {
                continuation.yield(.outputLine(line))
            }
            continuation.yield(.completed(exitCode: exitCode, duration: 0.05))
            continuation.finish()
        }
    }

    func probeDeveloperTools(
        homeURL: URL,
        scanner: FastDiskScanner
    ) async -> CleanToolProbeSnapshot {
        .empty
    }
}
