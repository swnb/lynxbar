import Foundation
import XCTest
@testable import LynxBar

final class CleanupCatalogTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarCatalog-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func writeFile(at url: URL, byteCount: Int = 8_192, modifiedAt: Date? = nil) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 0x42, count: byteCount).write(to: url, options: .atomic)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
    }

    func testProtectedPathGuardRejectsSystemCredentialRootAndSymlinkEscapePaths() throws {
        let mockHome = try makeTempDir("home")
        let forbiddenPaths: [URL] = [
            URL(fileURLWithPath: "/"),
            URL(fileURLWithPath: "/System"),
            URL(fileURLWithPath: "/System/Library/CoreServices"),
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/Library"),
            URL(fileURLWithPath: "/Users"),
            URL(fileURLWithPath: "/usr"),
            URL(fileURLWithPath: "/bin"),
            URL(fileURLWithPath: "/sbin"),
            URL(fileURLWithPath: "/private"),
            mockHome,
            mockHome.appendingPathComponent("Library"),
            mockHome.appendingPathComponent("Desktop"),
            mockHome.appendingPathComponent("Documents"),
            mockHome.appendingPathComponent("Downloads"),
            mockHome.appendingPathComponent("Movies"),
            mockHome.appendingPathComponent("Music"),
            mockHome.appendingPathComponent("Pictures"),
            mockHome.appendingPathComponent(".ssh"),
            mockHome.appendingPathComponent(".ssh/id_ed25519"),
            mockHome.appendingPathComponent(".gnupg/pubring.kbx"),
            mockHome.appendingPathComponent(".aws/credentials"),
            mockHome.appendingPathComponent(".kube/config"),
            mockHome.appendingPathComponent(".claude/settings.json"),
            mockHome.appendingPathComponent(".codex/auth.json"),
            mockHome.appendingPathComponent(".gemini/oauth.json"),
            mockHome.appendingPathComponent("Library/Keychains/login.keychain-db"),
            mockHome.appendingPathComponent("Library/Mail/V10"),
            mockHome.appendingPathComponent("Library/Messages/chat.db"),
            mockHome.appendingPathComponent("Library/Photos/Photos Library.photoslibrary"),
            mockHome.appendingPathComponent("Library/Safari/Bookmarks.plist"),
        ]

        for path in forbiddenPaths {
            XCTAssertTrue(
                ProtectedPathGuard.isProtectedPath(path, homeURL: mockHome),
                "Expected protected guard to reject \(path.path)"
            )
        }

        // Create real files inside allowed and outside scopes to test symlink escapes.
        let workspace = mockHome.appendingPathComponent("Projects", isDirectory: true)
        let outside = try makeTempDir("outside")
        let outsideSecret = outside.appendingPathComponent("secret.txt")
        try writeFile(at: outsideSecret)

        let safeArtifact = workspace.appendingPathComponent("app/node_modules", isDirectory: true)
        try writeFile(at: safeArtifact.appendingPathComponent("pkg.js"))
        XCTAssertTrue(
            ProtectedPathGuard.validateForTrash(
                url: safeArtifact,
                scope: .projectArtifact(workspaceRoot: workspace),
                homeURL: mockHome
            )
        )

        // Direct symlink to outside file must fail.
        let directLink = workspace.appendingPathComponent("app/evil_link")
        try FileManager.default.createSymbolicLink(at: directLink, withDestinationURL: outsideSecret)
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: directLink,
                scope: .projectArtifact(workspaceRoot: workspace),
                homeURL: mockHome
            )
        )

        // Real file behind a symlinked ancestor escaping workspace must fail.
        let escapedParentLink = workspace.appendingPathComponent("escaped-parent")
        try FileManager.default.createSymbolicLink(at: escapedParentLink, withDestinationURL: outside)
        let escapedTarget = escapedParentLink.appendingPathComponent("secret.txt")
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: escapedTarget,
                scope: .projectArtifact(workspaceRoot: workspace),
                homeURL: mockHome
            )
        )

        // Credential file even if inside analyze root must fail.
        let sshKey = mockHome.appendingPathComponent(".ssh/id_ed25519")
        try writeFile(at: sshKey)
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: sshKey,
                scope: .analyzeSelection(scanRoot: mockHome),
                homeURL: mockHome
            )
        )
    }

    func testManagedCleanupCommandOllamaValidationRejectsUnsafeArguments() {
        XCTAssertEqual(
            ManagedCleanupCommand.validatedOllamaModelName("llama3.2:latest"),
            "llama3.2:latest"
        )
        XCTAssertEqual(
            ManagedCleanupCommand.validatedOllamaModelName("registry.local/org/qwen2.5-coder:7b"),
            "registry.local/org/qwen2.5-coder:7b"
        )
        XCTAssertNil(ManagedCleanupCommand.validatedOllamaModelName(""))
        XCTAssertNil(ManagedCleanupCommand.validatedOllamaModelName("-rf"))
        XCTAssertNil(ManagedCleanupCommand.validatedOllamaModelName("--all"))
        XCTAssertNil(ManagedCleanupCommand.validatedOllamaModelName("llama3; rm -rf /"))
        XCTAssertNil(ManagedCleanupCommand.validatedOllamaModelName("model with space"))
        XCTAssertNil(ManagedCleanupCommand.validatedOllamaModelName("../escape"))
    }

    func testCleanDiscoveryFindsCachesToolsAndAppliesWhitelistAndRunningFilter() async throws {
        let mockHome = try makeTempDir("clean-home")

        try writeFile(
            at: mockHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/MyApp/index.db"),
            byteCount: 32_768
        )
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Developer/Xcode/Archives/2026/App.xcarchive/bin"),
            byteCount: 32_768
        )
        let chromeCache = mockHome.appendingPathComponent("Library/Caches/Google/Chrome", isDirectory: true)
        try writeFile(at: chromeCache.appendingPathComponent("Default/cache.dat"), byteCount: 32_768)
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Caches/com.example.IdleApp/blob.dat"),
            byteCount: 32_768
        )
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Caches/com.example.RunningApp/blob.dat"),
            byteCount: 32_768
        )
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Caches/com.apple.Safari/cache.db"),
            byteCount: 32_768
        )
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Logs/ThirdPartyTool/run.log"),
            byteCount: 16_384
        )
        try writeFile(
            at: mockHome.appendingPathComponent(".cache/huggingface/hub/model.safetensors"),
            byteCount: 65_536
        )

        let probes = CleanToolProbeSnapshot(
            unavailableSimulatorCount: 2,
            unavailableSimulatorBytes: 500_000_000,
            homebrewAvailable: true,
            homebrewCacheBytes: 120_000_000,
            dockerBuilderReclaimableBytes: 250_000_000,
            ollamaModels: [OllamaModelProbeEntry(name: "qwen2.5:7b", bytes: 4_000_000_000)],
            localSnapshotTimestamps: ["2026-12-04-100000", "2026-12-04-110000"]
        )

        let catalog = CleanupCatalog(
            homeURL: mockHome,
            scanner: FastDiskScanner(maxConcurrency: 2),
            minimumCandidateBytes: 1
        )
        let result = await catalog.discoverCleanCandidates(
            whitelistPaths: [chromeCache.path],
            runningBundleIDs: ["com.example.RunningApp"],
            toolProbes: probes
        )

        let ids = Set(result.items.map(\.id))
        XCTAssertTrue(ids.contains("clean:xcode-derived-data"))
        XCTAssertTrue(ids.contains("clean:xcode-archives"))
        XCTAssertTrue(ids.contains("clean:cache:com.example.IdleApp"))
        XCTAssertTrue(ids.contains("clean:user-logs"))
        XCTAssertTrue(ids.contains("clean:huggingface-hub"))
        XCTAssertTrue(ids.contains("clean:cmd-simctl-unavailable"))
        XCTAssertTrue(ids.contains("clean:cmd-homebrew"))
        XCTAssertTrue(ids.contains("clean:cmd-docker-builder"))
        XCTAssertTrue(ids.contains("clean:ollama:qwen2.5:7b"))
        XCTAssertTrue(ids.contains("clean:info-trash-snapshots"))

        // Whitelisted Chrome, running app cache, and Apple Safari cache must be excluded.
        XCTAssertFalse(ids.contains("clean:chrome-cache"))
        XCTAssertFalse(ids.contains("clean:cache:com.example.RunningApp"))
        XCTAssertFalse(ids.contains("clean:cache:com.apple.Safari"))
        XCTAssertGreaterThanOrEqual(result.whitelistedSkippedCount, 1)

        // Risk / bulk-selection discipline: caution and review items are NEVER eligible for bulk safe select.
        let derived = try XCTUnwrap(result.items.first { $0.id == "clean:xcode-derived-data" })
        XCTAssertTrue(derived.isEligibleForBulkSafeSelect)

        let archives = try XCTUnwrap(result.items.first { $0.id == "clean:xcode-archives" })
        XCTAssertEqual(archives.risk, .cautionData)
        XCTAssertFalse(archives.isEligibleForBulkSafeSelect)

        let docker = try XCTUnwrap(result.items.first { $0.id == "clean:cmd-docker-builder" })
        XCTAssertEqual(docker.risk, .reviewRequired)
        XCTAssertFalse(docker.isEligibleForBulkSafeSelect)

        let ollama = try XCTUnwrap(result.items.first { $0.id == "clean:ollama:qwen2.5:7b" })
        XCTAssertEqual(ollama.risk, .cautionData)
        XCTAssertFalse(ollama.isEligibleForBulkSafeSelect)

        let snapshots = try XCTUnwrap(result.items.first { $0.id == "clean:info-trash-snapshots" })
        XCTAssertFalse(snapshots.isSelectable)
        XCTAssertEqual(snapshots.itemCount, 2)
    }

    func testPurgeDiscoveryPrunesNestedDependenciesAndProtectsActiveProjects() async throws {
        let mockHome = try makeTempDir("purge-home")
        let workspace = mockHome.appendingPathComponent("Projects", isDirectory: true)
        let now = Date()
        let dormantDate = now.addingTimeInterval(-30 * 86_400)
        let activeDate = now.addingTimeInterval(-2 * 86_400)

        // 1. Dormant JS project with nested package inside node_modules (must be pruned, not duplicated!)
        let oldWeb = workspace.appendingPathComponent("old-web-app", isDirectory: true)
        try writeFile(at: oldWeb.appendingPathComponent("package.json"), byteCount: 128, modifiedAt: dormantDate)
        try writeFile(at: oldWeb.appendingPathComponent("src/index.ts"), byteCount: 256, modifiedAt: dormantDate)
        try writeFile(
            at: oldWeb.appendingPathComponent("node_modules/sub-dep/package.json"),
            byteCount: 128,
            modifiedAt: dormantDate
        )
        try writeFile(
            at: oldWeb.appendingPathComponent("node_modules/sub-dep/node_modules/deep.js"),
            byteCount: 16_384,
            modifiedAt: dormantDate
        )
        try writeFile(
            at: oldWeb.appendingPathComponent(".next/cache/chunk.js"),
            byteCount: 16_384,
            modifiedAt: dormantDate
        )

        // 2. Active Rust project modified 2 days ago (must be marked protected active!)
        let activeRust = workspace.appendingPathComponent("active-rust", isDirectory: true)
        try writeFile(at: activeRust.appendingPathComponent("Cargo.toml"), byteCount: 128, modifiedAt: dormantDate)
        try writeFile(at: activeRust.appendingPathComponent("src/main.rs"), byteCount: 256, modifiedAt: activeDate)
        try writeFile(
            at: activeRust.appendingPathComponent("target/debug/bin"),
            byteCount: 32_768,
            modifiedAt: activeDate
        )

        // 3. Whitelisted Swift project (must be skipped!)
        let skippedSwift = workspace.appendingPathComponent("whitelisted-swift", isDirectory: true)
        try writeFile(at: skippedSwift.appendingPathComponent("Package.swift"), byteCount: 128, modifiedAt: dormantDate)
        try writeFile(
            at: skippedSwift.appendingPathComponent(".build/debug/app"),
            byteCount: 16_384,
            modifiedAt: dormantDate
        )

        let catalog = CleanupCatalog(
            homeURL: mockHome,
            scanner: FastDiskScanner(maxConcurrency: 2),
            minimumCandidateBytes: 1
        )
        let result = await catalog.discoverProjectArtifacts(
            workspaceRoots: [workspace],
            whitelistPaths: [skippedSwift.path],
            activeThresholdDays: 7,
            now: now
        )

        XCTAssertEqual(result.items.count, 2, "Nested node_modules sub-dep must be pruned and whitelisted project skipped")
        XCTAssertEqual(result.whitelistedSkippedCount, 1)

        let webItem = try XCTUnwrap(result.items.first { $0.title == "old-web-app" })
        XCTAssertFalse(webItem.isProtectedActive)
        XCTAssertTrue(webItem.isEligibleForBulkSafeSelect)
        XCTAssertEqual(webItem.subtitle, ".next · node_modules")
        XCTAssertEqual(webItem.relatedURLs.count, 2)

        let rustItem = try XCTUnwrap(result.items.first { $0.title == "active-rust" })
        XCTAssertTrue(rustItem.isProtectedActive)
        XCTAssertFalse(rustItem.isEligibleForBulkSafeSelect)
        XCTAssertEqual(rustItem.subtitle, "target")
    }

    @MainActor
    func testSettingsCleanupWhitelistAndWorkspaceRootsNormalizeAndPersist() {
        let suiteName = "LynxBarTests.CleanupSettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        settings.diskCleanupWhitelistPaths = ["  ~/Library/Caches/Foo  ", "~/Library/Caches/foo/", ""]
        settings.diskCleanupWorkspaceRoots = ["/tmp/projects/", "/tmp/projects", "/tmp/code"]

        XCTAssertEqual(settings.diskCleanupWhitelistPaths.count, 1)
        XCTAssertEqual(settings.diskCleanupWorkspaceRoots, ["/tmp/projects", "/tmp/code"])

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.diskCleanupWhitelistPaths, settings.diskCleanupWhitelistPaths)
        XCTAssertEqual(reloaded.diskCleanupWorkspaceRoots, ["/tmp/projects", "/tmp/code"])
    }

    func testProtectedPathGuardRejectsSymlinkedScopeBasesNewProtectedPathsAndStrictUninstallScope() throws {
        let mockHome = try makeTempDir("hardened-guard")
        let extraProtected: [URL] = [
            mockHome.appendingPathComponent("Library/Group Containers"),
            mockHome.appendingPathComponent("Library/Accounts/Accounts4.sqlite"),
            mockHome.appendingPathComponent("Library/Cookies/Cookies.binarycookies"),
            mockHome.appendingPathComponent("Library/Passwords/db"),
            mockHome.appendingPathComponent("Library/Application Support/AddressBook/Sources"),
            mockHome.appendingPathComponent("Library/Application Support/MobileSync/Backup"),
            mockHome.appendingPathComponent("Library/Application Support/CloudDocs/session"),
            URL(fileURLWithPath: "/Library/Keychains/System.keychain"),
            URL(fileURLWithPath: "/Library/Security/PolicyBanner.rtf"),
            URL(fileURLWithPath: "/Library/LaunchDaemons/com.example.plist"),
            URL(fileURLWithPath: "/Library/LaunchAgents/com.example.plist"),
            URL(fileURLWithPath: "/Library/Extensions/Driver.kext"),
            URL(fileURLWithPath: "/Library/Application Support/com.apple.TCC/TCC.db"),
            URL(fileURLWithPath: "/private/var/db/dslocal"),
            URL(fileURLWithPath: "/private/var/vm/swapfile0"),
            URL(fileURLWithPath: "/private/var/root/.profile"),
            URL(fileURLWithPath: "/private/var/protected/data"),
            URL(fileURLWithPath: "/Users/otheruser/Documents/private.txt"),
        ]
        for url in extraProtected {
            XCTAssertTrue(
                ProtectedPathGuard.isProtectedPath(url, homeURL: mockHome),
                "Expected protected guard to reject \(url.path)"
            )
        }

        // Other-user home guard still allows current user's own non-protected paths.
        let aliceHome = URL(fileURLWithPath: "/Users/alice", isDirectory: true)
        XCTAssertFalse(
            ProtectedPathGuard.isProtectedPath(
                URL(fileURLWithPath: "/Users/alice/Downloads/archive.zip"),
                homeURL: aliceHome
            )
        )
        XCTAssertTrue(
            ProtectedPathGuard.isProtectedPath(
                URL(fileURLWithPath: "/Users/alice2/Downloads/archive.zip"),
                homeURL: aliceHome
            )
        )

        // Abbreviated path helper handles home root itself and descendants.
        XCTAssertEqual(ProtectedPathGuard.abbreviatedPath(mockHome.path, homeURL: mockHome), "~")
        XCTAssertEqual(
            ProtectedPathGuard.abbreviatedPath(
                mockHome.appendingPathComponent("Library/Caches").path,
                homeURL: mockHome
            ),
            "~/Library/Caches"
        )

        // Symlinked scope bases must be rejected (never silently followed via realpath).
        let realWorkspace = mockHome.appendingPathComponent("RealWorkspace", isDirectory: true)
        let artifact = realWorkspace.appendingPathComponent("proj/node_modules", isDirectory: true)
        try writeFile(at: artifact.appendingPathComponent("pkg.js"))

        let symlinkedWorkspace = mockHome.appendingPathComponent("LinkedWorkspace")
        try FileManager.default.createSymbolicLink(at: symlinkedWorkspace, withDestinationURL: realWorkspace)

        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: artifact,
                scope: .projectArtifact(workspaceRoot: symlinkedWorkspace),
                homeURL: mockHome
            ),
            "Symlinked workspaceRoot must be rejected"
        )
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: artifact,
                scope: .analyzeSelection(scanRoot: symlinkedWorkspace),
                homeURL: mockHome
            ),
            "Symlinked analyze scanRoot must be rejected"
        )
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: artifact,
                scope: .catalogRule(allowedParents: [symlinkedWorkspace]),
                homeURL: mockHome
            ),
            "Symlinked catalog allowedParent must be rejected"
        )

        // Internal symlink ancestor pointing elsewhere inside the same scope must also be rejected.
        let internalLink = realWorkspace.appendingPathComponent("proj-alias")
        try FileManager.default.createSymbolicLink(
            at: internalLink,
            withDestinationURL: realWorkspace.appendingPathComponent("proj", isDirectory: true)
        )
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: internalLink.appendingPathComponent("node_modules"),
                scope: .projectArtifact(workspaceRoot: realWorkspace),
                homeURL: mockHome
            ),
            "Target traversed via an internal symlink ancestor must be rejected"
        )

        // Strict .appUninstall scope binding: rejects unrelated ~/Library items, generic names, and traversal bundleIDs.
        let appsDir = mockHome.appendingPathComponent("Applications", isDirectory: true)
        let appBundle = appsDir.appendingPathComponent("WidgetTool.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)

        let ownPrefs = mockHome.appendingPathComponent("Library/Preferences/com.acme.widgettool.plist")
        let otherPrefs = mockHome.appendingPathComponent("Library/Preferences/com.other.secret.plist")
        let ownSupport = mockHome.appendingPathComponent("Library/Application Support/WidgetTool", isDirectory: true)
        let googleSupport = mockHome.appendingPathComponent("Library/Application Support/Google", isDirectory: true)
        try writeFile(at: ownPrefs)
        try writeFile(at: otherPrefs)
        try writeFile(at: ownSupport.appendingPathComponent("data.db"))
        try writeFile(at: googleSupport.appendingPathComponent("chrome.db"))

        let validScope = TrashValidationScope.appUninstall(
            bundleURL: appBundle,
            bundleID: "com.acme.widgettool",
            appDisplayName: "WidgetTool"
        )
        XCTAssertTrue(ProtectedPathGuard.validateForTrash(url: appBundle, scope: validScope, homeURL: mockHome))
        XCTAssertTrue(ProtectedPathGuard.validateForTrash(url: ownPrefs, scope: validScope, homeURL: mockHome))
        XCTAssertTrue(ProtectedPathGuard.validateForTrash(url: ownSupport, scope: validScope, homeURL: mockHome))
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(url: otherPrefs, scope: validScope, homeURL: mockHome),
            "Unrelated ~/Library/Preferences plist must never validate under another app's uninstall scope"
        )
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: googleSupport,
                scope: .appUninstall(bundleURL: appBundle, bundleID: "com.acme.widgettool", appDisplayName: "Google"),
                homeURL: mockHome
            ),
            "Generic display names like Google must never match ~/Library/Application Support"
        )
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: ownPrefs,
                scope: .appUninstall(bundleURL: appBundle, bundleID: "../../.ssh", appDisplayName: "WidgetTool"),
                homeURL: mockHome
            ),
            "Traversal CFBundleIdentifier must be rejected"
        )
        XCTAssertFalse(
            ProtectedPathGuard.validateForTrash(
                url: appBundle,
                scope: .appUninstall(bundleURL: appBundle, bundleID: "com.apple.Safari", appDisplayName: "Safari"),
                homeURL: mockHome
            ),
            "Apple bundle identifier must be rejected"
        )
    }

    func testCleanDiscoveryDeduplicatesYarnMatchesRunningAppNamesAndPurgeDetectsDeepActiveSources() async throws {
        let mockHome = try makeTempDir("catalog-hardening")
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Caches/Yarn/v6/pkg.tgz"),
            byteCount: 16_384
        )
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Caches/Slack/cache.dat"),
            byteCount: 16_384
        )
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Application Support/Cursor/Cache/entry.dat"),
            byteCount: 16_384
        )
        try writeFile(
            at: mockHome.appendingPathComponent("Library/Caches/IdleHelper/cache.dat"),
            byteCount: 16_384
        )

        let catalog = CleanupCatalog(
            homeURL: mockHome,
            scanner: FastDiskScanner(maxConcurrency: 2),
            minimumCandidateBytes: 1
        )
        let probes = CleanToolProbeSnapshot(yarnAvailable: true)
        let cleanResult = await catalog.discoverCleanCandidates(
            runningBundleIDs: [],
            runningAppNames: ["Slack", "Cursor"],
            toolProbes: probes
        )
        let cleanIDs = cleanResult.items.map(\.id)
        XCTAssertTrue(cleanIDs.contains("clean:yarn-cache"))
        XCTAssertFalse(cleanIDs.contains("clean:cache:Yarn"), "Yarn must not be duplicated in generic caches")
        XCTAssertFalse(cleanIDs.contains("clean:cache:Slack"), "Running app name must filter generic cache")
        XCTAssertFalse(cleanIDs.contains("clean:cursor-cache"), "Running app name must filter browser/editor rule")
        XCTAssertTrue(cleanIDs.contains("clean:cache:IdleHelper"))

        // Deep Java/Gradle source tree (depth 6) modified 1 day ago must still be flagged as active (<7d).
        let workspace = mockHome.appendingPathComponent("JavaProjects", isDirectory: true)
        let now = Date()
        let dormantDate = now.addingTimeInterval(-30 * 86_400)
        let recentDate = now.addingTimeInterval(-1 * 86_400)
        let gradleProj = workspace.appendingPathComponent("enterprise-service", isDirectory: true)
        try writeFile(at: gradleProj.appendingPathComponent("build.gradle"), byteCount: 128, modifiedAt: dormantDate)
        try writeFile(at: gradleProj.appendingPathComponent("build/classes/Main.class"), byteCount: 8_192, modifiedAt: dormantDate)
        try writeFile(
            at: gradleProj.appendingPathComponent("src/main/java/com/acme/service/Main.java"),
            byteCount: 256,
            modifiedAt: recentDate
        )

        let purgeResult = await catalog.discoverProjectArtifacts(
            workspaceRoots: [workspace],
            activeThresholdDays: 7,
            now: now
        )
        let serviceItem = try XCTUnwrap(purgeResult.items.first { $0.title == "enterprise-service" })
        XCTAssertTrue(
            serviceItem.isProtectedActive,
            "Source modification at depth 6 must protect active project from bulk dormant selection"
        )
        XCTAssertFalse(serviceItem.isEligibleForBulkSafeSelect)
    }
}
