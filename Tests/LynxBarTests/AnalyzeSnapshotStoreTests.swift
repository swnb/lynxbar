import Foundation
import os
import XCTest
@testable import LynxBar

final class AnalyzeSnapshotStoreTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarAnalyzeSnap-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeSampleSnapshot(
        rootPath: String,
        rootName: String,
        identity: DiskFileIdentity = DiskFileIdentity(deviceID: 10, inode: 200),
        capturedAt: Date = Date(timeIntervalSinceReferenceDate: 750_000_000.125),
        capturedWithFullDiskAccess: Bool = true,
        schemaVersion: Int = AnalyzeDiskSnapshot.currentSchemaVersion,
        extraChildrenCount: Int = 0
    ) -> AnalyzeDiskSnapshot {
        let childPrefix = rootPath == "/" ? "" : rootPath
        let exactModDate = Date(timeIntervalSinceReferenceDate: 749_999_123.75)

        var children: [SpaceTreeNode] = [
            SpaceTreeNode(
                id: "\(childPrefix)/Apps",
                name: "Apps",
                isDirectory: true,
                allocatedBytes: 600_000,
                logicalBytes: 580_000,
                itemCount: 12,
                modifiedAt: exactModDate,
                children: [
                    SpaceTreeNode(
                        id: "\(childPrefix)/Apps/Demo.app",
                        name: "Demo.app",
                        isDirectory: true,
                        allocatedBytes: 450_000,
                        logicalBytes: 440_000,
                        itemCount: 9,
                        modifiedAt: exactModDate,
                        children: [],
                        inaccessibleDirectoryCount: 1,
                        hasUnloadedChildren: true
                    ),
                ],
                inaccessibleDirectoryCount: 1,
                hasUnloadedChildren: false
            ),
            SpaceTreeNode(
                id: "\(childPrefix)/archive.dmg",
                name: "archive.dmg",
                isDirectory: false,
                allocatedBytes: 250_000,
                logicalBytes: 245_000,
                itemCount: 1,
                modifiedAt: exactModDate,
                children: [],
                inaccessibleDirectoryCount: 0,
                hasUnloadedChildren: false
            ),
        ]

        if extraChildrenCount > 0 {
            for index in 0..<extraChildrenCount {
                let name = String(format: "payload-%04d-segment.dat", index)
                children.append(SpaceTreeNode(
                    id: "\(childPrefix)/\(name)",
                    name: name,
                    isDirectory: false,
                    allocatedBytes: UInt64(4_096 + index),
                    logicalBytes: UInt64(3_000 + index),
                    itemCount: 1,
                    modifiedAt: exactModDate,
                    children: [],
                    inaccessibleDirectoryCount: 0,
                    hasUnloadedChildren: false
                ))
            }
        }

        let rootNode = SpaceTreeNode(
            id: rootPath,
            name: rootName,
            isDirectory: true,
            allocatedBytes: 850_000,
            logicalBytes: 825_000,
            itemCount: 14 + extraChildrenCount,
            modifiedAt: exactModDate,
            children: children,
            inaccessibleDirectoryCount: 1,
            hasUnloadedChildren: false
        )

        let nestedLargePath = "\(childPrefix)/Apps/Demo.app/Contents/big.iso"
        let directLargePath = "\(childPrefix)/archive.dmg"
        let largeFiles = [
            FastLargeFileEntry(
                id: nestedLargePath,
                url: URL(fileURLWithPath: nestedLargePath, isDirectory: false),
                name: "big.iso",
                parentPath: "\(childPrefix)/Apps/Demo.app/Contents",
                allocatedBytes: 400_000,
                logicalBytes: 399_000,
                modifiedAt: exactModDate,
                isOldAndLarge: true
            ),
            FastLargeFileEntry(
                id: directLargePath,
                url: URL(fileURLWithPath: directLargePath, isDirectory: false),
                name: "archive.dmg",
                parentPath: rootPath,
                allocatedBytes: 250_000,
                logicalBytes: 245_000,
                modifiedAt: exactModDate,
                isOldAndLarge: false
            ),
        ]

        let result = FastTreeScanResult(
            rootNode: rootNode,
            largeFiles: largeFiles,
            scannedItems: 14 + extraChildrenCount,
            inaccessibleDirectoryCount: 1,
            skippedDatalessCount: 2,
            duration: 1.25
        )
        return AnalyzeDiskSnapshot(
            schemaVersion: schemaVersion,
            rootPath: rootPath,
            rootDeviceID: identity.deviceID,
            rootInode: identity.inode,
            capturedAt: capturedAt,
            capturedWithFullDiskAccess: capturedWithFullDiskAccess,
            fsEventID: nil,
            result: result
        )
    }

    func testRoundTripPreservesNestedPathsSlashRootLargeFilesUnloadedFlagsAndExactDates() async throws {
        let cacheDir = try makeTempDir("roundtrip")
        let nestedIdentity = DiskFileIdentity(deviceID: 11, inode: 1001)
        let slashIdentity = DiskFileIdentity(deviceID: 11, inode: 2)
        let identities: [String: DiskFileIdentity] = [
            "/Users/demo": nestedIdentity,
            "/": slashIdentity,
        ]
        let store = AnalyzeSnapshotStore(
            directoryURL: cacheDir,
            rootIdentityReader: { identities[$0] }
        )

        let now = Date(timeIntervalSinceReferenceDate: 750_000_060)
        let nestedSnapshot = makeSampleSnapshot(
            rootPath: "/Users/demo",
            rootName: "demo",
            identity: nestedIdentity,
            capturedAt: now.addingTimeInterval(-30)
        )
        let slashSnapshot = makeSampleSnapshot(
            rootPath: "/",
            rootName: "/",
            identity: slashIdentity,
            capturedAt: now.addingTimeInterval(-15)
        )

        await store.save(nestedSnapshot, now: now)
        await store.save(slashSnapshot, now: now)

        let loadedNestedRaw = await store.load(forRootPath: "/Users/demo", maxAge: AnalyzeSnapshotStore.defaultMaxAge, now: now)
        let loadedNested = try XCTUnwrap(loadedNestedRaw)
        XCTAssertEqual(loadedNested.snapshot, nestedSnapshot)
        XCTAssertFalse(loadedNested.isPossiblyStale)

        let loadedSlashRaw = await store.load(forRootPath: "/", maxAge: AnalyzeSnapshotStore.defaultMaxAge, now: now)
        let loadedSlash = try XCTUnwrap(loadedSlashRaw)
        XCTAssertEqual(loadedSlash.snapshot, slashSnapshot)
        XCTAssertEqual(loadedSlash.snapshot.result.largeFiles.last?.parentPath, "/")
        XCTAssertFalse(loadedSlash.isPossiblyStale)

        // Verify live lstat directory identity helper rejects regular files, symlinks, and missing paths.
        let probeDir = try makeTempDir("identity")
        let regularFile = probeDir.appendingPathComponent("file.txt")
        try Data("hello".utf8).write(to: regularFile)
        let symlink = probeDir.appendingPathComponent("dir-link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: probeDir)
        let missing = probeDir.appendingPathComponent("missing")

        XCTAssertNotNil(AnalyzeSnapshotStore.readDirectoryIdentity(at: probeDir.path))
        XCTAssertNil(AnalyzeSnapshotStore.readDirectoryIdentity(at: regularFile.path))
        XCTAssertNil(AnalyzeSnapshotStore.readDirectoryIdentity(at: symlink.path))
        XCTAssertNil(AnalyzeSnapshotStore.readDirectoryIdentity(at: missing.path))
    }

    func testLRUMaxEntriesTotalBytesSingleFileCapAndTTLHardBounds() async throws {
        let baseNow = Date(timeIntervalSinceReferenceDate: 760_000_000)

        // 1. maxEntries = 3 LRU eviction respects load() mtime touch.
        let lruDir = try makeTempDir("lru")
        let identity = DiskFileIdentity(deviceID: 7, inode: 77)
        let lruStore = AnalyzeSnapshotStore(
            directoryURL: lruDir,
            maxEntries: 3,
            rootIdentityReader: { _ in identity }
        )

        let s1 = makeSampleSnapshot(rootPath: "/r1", rootName: "r1", identity: identity, capturedAt: baseNow)
        let s2 = makeSampleSnapshot(rootPath: "/r2", rootName: "r2", identity: identity, capturedAt: baseNow.addingTimeInterval(10))
        let s3 = makeSampleSnapshot(rootPath: "/r3", rootName: "r3", identity: identity, capturedAt: baseNow.addingTimeInterval(20))
        let s4 = makeSampleSnapshot(rootPath: "/r4", rootName: "r4", identity: identity, capturedAt: baseNow.addingTimeInterval(40))

        await lruStore.save(s1, now: baseNow)
        await lruStore.save(s2, now: baseNow.addingTimeInterval(10))
        await lruStore.save(s3, now: baseNow.addingTimeInterval(20))
        let statsBefore = await lruStore.storageStats()
        XCTAssertEqual(statsBefore.fileCount, 3)

        // Touch r1 via load at t+30 so r2 becomes the oldest entry.
        let touched = await lruStore.load(forRootPath: "/r1", maxAge: 86_400, now: baseNow.addingTimeInterval(30))
        XCTAssertNotNil(touched)

        // Saving r4 must evict r2 (oldest mtime), keeping r1, r3, r4.
        await lruStore.save(s4, now: baseNow.addingTimeInterval(40))
        let statsAfter = await lruStore.storageStats()
        XCTAssertEqual(statsAfter.fileCount, 3)
        let r2After = await lruStore.load(forRootPath: "/r2", maxAge: 86_400, now: baseNow.addingTimeInterval(50))
        let r1After = await lruStore.load(forRootPath: "/r1", maxAge: 86_400, now: baseNow.addingTimeInterval(50))
        let r3After = await lruStore.load(forRootPath: "/r3", maxAge: 86_400, now: baseNow.addingTimeInterval(50))
        let r4After = await lruStore.load(forRootPath: "/r4", maxAge: 86_400, now: baseNow.addingTimeInterval(50))
        XCTAssertNil(r2After)
        XCTAssertNotNil(r1After)
        XCTAssertNotNil(r3After)
        XCTAssertNotNil(r4After)

        // 2. maxTotalBytes eviction keeps total bytes strictly <= cap.
        let probeDir = try makeTempDir("measure-size")
        let probeStore = AnalyzeSnapshotStore(directoryURL: probeDir, rootIdentityReader: { _ in identity })
        let mediumSnap = makeSampleSnapshot(rootPath: "/m1", rootName: "m1", identity: identity, capturedAt: baseNow, extraChildrenCount: 80)
        await probeStore.save(mediumSnap, now: baseNow)
        let singleSize = await probeStore.storageStats().totalBytes
        XCTAssertGreaterThan(singleSize, 100)

        let totalCapDir = try makeTempDir("total-cap")
        let totalCap = singleSize + max(1, singleSize / 2)
        let totalCapStore = AnalyzeSnapshotStore(
            directoryURL: totalCapDir,
            maxEntries: 5,
            maxSingleFileBytes: singleSize * 2,
            maxTotalBytes: totalCap,
            rootIdentityReader: { _ in identity }
        )
        await totalCapStore.save(
            makeSampleSnapshot(rootPath: "/t1", rootName: "t1", identity: identity, capturedAt: baseNow, extraChildrenCount: 80),
            now: baseNow
        )
        await totalCapStore.save(
            makeSampleSnapshot(rootPath: "/t2", rootName: "t2", identity: identity, capturedAt: baseNow.addingTimeInterval(10), extraChildrenCount: 80),
            now: baseNow.addingTimeInterval(10)
        )
        let capStats = await totalCapStore.storageStats()
        XCTAssertEqual(capStats.fileCount, 1)
        XCTAssertLessThanOrEqual(capStats.totalBytes, totalCap)
        let t1Loaded = await totalCapStore.load(forRootPath: "/t1", maxAge: 86_400, now: baseNow.addingTimeInterval(20))
        let t2Loaded = await totalCapStore.load(forRootPath: "/t2", maxAge: 86_400, now: baseNow.addingTimeInterval(20))
        XCTAssertNil(t1Loaded)
        XCTAssertNotNil(t2Loaded)

        // 3. maxSingleFileBytes refuses oversized snapshot and removes any prior file for that root.
        let singleCapDir = try makeTempDir("single-cap")
        let smallSize = statsBefore.totalBytes / 3
        let singleCapLimit = max(smallSize + 128, singleSize - 10)
        let singleCapStore = AnalyzeSnapshotStore(
            directoryURL: singleCapDir,
            maxEntries: 3,
            maxSingleFileBytes: singleCapLimit,
            maxTotalBytes: singleCapLimit * 4,
            rootIdentityReader: { _ in identity }
        )
        await singleCapStore.save(
            makeSampleSnapshot(rootPath: "/cap-root", rootName: "cap-root", identity: identity, capturedAt: baseNow),
            now: baseNow
        )
        let singleCapStatsBefore = await singleCapStore.storageStats()
        XCTAssertEqual(singleCapStatsBefore.fileCount, 1)

        await singleCapStore.save(
            makeSampleSnapshot(rootPath: "/cap-root", rootName: "cap-root", identity: identity, capturedAt: baseNow.addingTimeInterval(5), extraChildrenCount: 250),
            now: baseNow.addingTimeInterval(5)
        )
        let singleCapStatsAfter = await singleCapStore.storageStats()
        XCTAssertEqual(singleCapStatsAfter.fileCount, 0)
        let capRootLoaded = await singleCapStore.load(forRootPath: "/cap-root", maxAge: 86_400, now: baseNow.addingTimeInterval(10))
        XCTAssertNil(capRootLoaded)

        // 4. Expired and far-future snapshots are rejected and deleted on load.
        let ttlDir = try makeTempDir("ttl")
        let ttlStore = AnalyzeSnapshotStore(
            directoryURL: ttlDir,
            maxAge: 3_600,
            rootIdentityReader: { _ in identity }
        )
        await ttlStore.save(
            makeSampleSnapshot(rootPath: "/exp", rootName: "exp", identity: identity, capturedAt: baseNow),
            now: baseNow
        )
        let ttlStatsBefore = await ttlStore.storageStats()
        XCTAssertEqual(ttlStatsBefore.fileCount, 1)
        let expired = await ttlStore.load(forRootPath: "/exp", maxAge: 3_600, now: baseNow.addingTimeInterval(3_601))
        XCTAssertNil(expired)
        let ttlStatsAfterExpired = await ttlStore.storageStats()
        XCTAssertEqual(ttlStatsAfterExpired.fileCount, 0)

        await ttlStore.save(
            makeSampleSnapshot(rootPath: "/future", rootName: "future", identity: identity, capturedAt: baseNow.addingTimeInterval(600)),
            now: baseNow
        )
        let futureLoaded = await ttlStore.load(forRootPath: "/future", maxAge: 3_600, now: baseNow)
        XCTAssertNil(futureLoaded)
        let ttlStatsAfterFuture = await ttlStore.storageStats()
        XCTAssertEqual(ttlStatsAfterFuture.fileCount, 0)
    }

    func testIdentityMismatchCorruptFileAndWrongSchemaCleanUpOnDisk() async throws {
        let cacheDir = try makeTempDir("invalid")
        let currentIdentity = OSAllocatedUnfairLock(initialState: DiskFileIdentity(deviceID: 1, inode: 100))
        let store = AnalyzeSnapshotStore(
            directoryURL: cacheDir,
            rootIdentityReader: { _ in currentIdentity.withLock { $0 } }
        )
        let now = Date(timeIntervalSinceReferenceDate: 760_000_000)

        // 1. Inode change invalidates and deletes file.
        let snap = makeSampleSnapshot(
            rootPath: "/Users/test",
            rootName: "test",
            identity: DiskFileIdentity(deviceID: 1, inode: 100),
            capturedAt: now
        )
        await store.save(snap, now: now)
        let stats1 = await store.storageStats()
        XCTAssertEqual(stats1.fileCount, 1)

        currentIdentity.withLock { $0 = DiskFileIdentity(deviceID: 1, inode: 999) }
        let mismatchLoad = await store.load(forRootPath: "/Users/test", maxAge: 86_400, now: now)
        XCTAssertNil(mismatchLoad)
        let stats2 = await store.storageStats()
        XCTAssertEqual(stats2.fileCount, 0)

        // 2. Corrupt compressed bytes are deleted on load.
        currentIdentity.withLock { $0 = DiskFileIdentity(deviceID: 1, inode: 100) }
        await store.save(snap, now: now)
        let files = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "lzfse" }
        let fileURL = try XCTUnwrap(files.first)
        try Data("not-valid-lzfse-payload".utf8).write(to: fileURL, options: .atomic)

        let corruptLoad = await store.load(forRootPath: "/Users/test", maxAge: 86_400, now: now)
        XCTAssertNil(corruptLoad)
        let stats3 = await store.storageStats()
        XCTAssertEqual(stats3.fileCount, 0)

        // 3. Incompatible schemaVersion is deleted on load.
        let badSchemaSnap = makeSampleSnapshot(
            rootPath: "/Users/test",
            rootName: "test",
            identity: DiskFileIdentity(deviceID: 1, inode: 100),
            capturedAt: now,
            schemaVersion: AnalyzeDiskSnapshot.currentSchemaVersion + 1
        )
        await store.save(badSchemaSnap, now: now)
        let stats4 = await store.storageStats()
        XCTAssertEqual(stats4.fileCount, 1)
        let badSchemaLoad = await store.load(forRootPath: "/Users/test", maxAge: 86_400, now: now)
        XCTAssertNil(badSchemaLoad)
        let stats5 = await store.storageStats()
        XCTAssertEqual(stats5.fileCount, 0)
    }

    func testMarkDiskMutatedFlagsOlderSnapshotsStaleAcrossStoreInstancesAndStaysMonotonic() async throws {
        let cacheDir = try makeTempDir("stale")
        let identity = DiskFileIdentity(deviceID: 2, inode: 222)
        let t0 = Date(timeIntervalSinceReferenceDate: 760_000_000)

        let writerStore = AnalyzeSnapshotStore(
            directoryURL: cacheDir,
            rootIdentityReader: { _ in identity }
        )
        let oldSnap = makeSampleSnapshot(rootPath: "/Users/a", rootName: "a", identity: identity, capturedAt: t0)
        await writerStore.save(oldSnap, now: t0)

        let initialLoadRaw = await writerStore.load(forRootPath: "/Users/a", maxAge: 86_400, now: t0.addingTimeInterval(5))
        let initialLoad = try XCTUnwrap(initialLoadRaw)
        XCTAssertFalse(initialLoad.isPossiblyStale)

        await writerStore.markDiskMutated(at: t0.addingTimeInterval(20))
        // Earlier timestamp must not roll back the monotonic marker.
        await writerStore.markDiskMutated(at: t0.addingTimeInterval(5))

        // Fresh store instance reads persisted mutation-marker.plist on first load.
        let readerStore = AnalyzeSnapshotStore(
            directoryURL: cacheDir,
            rootIdentityReader: { _ in identity }
        )
        let staleLoadRaw = await readerStore.load(forRootPath: "/Users/a", maxAge: 86_400, now: t0.addingTimeInterval(25))
        let staleLoad = try XCTUnwrap(staleLoadRaw)
        XCTAssertTrue(staleLoad.isPossiblyStale)

        // Newer snapshot captured after the mutation is fresh again.
        let freshSnap = makeSampleSnapshot(
            rootPath: "/Users/a",
            rootName: "a",
            identity: identity,
            capturedAt: t0.addingTimeInterval(30)
        )
        await readerStore.save(freshSnap, now: t0.addingTimeInterval(30))
        let freshLoadRaw = await readerStore.load(forRootPath: "/Users/a", maxAge: 86_400, now: t0.addingTimeInterval(35))
        let freshLoad = try XCTUnwrap(freshLoadRaw)
        XCTAssertFalse(freshLoad.isPossiblyStale)
    }

    func testSpaceTreeNodePruningPreservesUnloadedRollupsReSortsDeduplicatesNestedAndFiltersLargeFiles() {
        let alphaBig = SpaceTreeNode(
            id: "/root/alpha/big.bin",
            name: "big.bin",
            isDirectory: false,
            allocatedBytes: 2_000,
            logicalBytes: 1_900,
            itemCount: 1,
            modifiedAt: nil,
            children: [],
            inaccessibleDirectoryCount: 0
        )
        // alpha has 6_000 allocated total: 2_000 in materialized big.bin + 4_000 in rolled-up unloaded descendants.
        let alpha = SpaceTreeNode(
            id: "/root/alpha",
            name: "alpha",
            isDirectory: true,
            allocatedBytes: 6_000,
            logicalBytes: 5_800,
            itemCount: 30,
            modifiedAt: nil,
            children: [alphaBig],
            inaccessibleDirectoryCount: 1,
            hasUnloadedChildren: true
        )
        let betaSub = SpaceTreeNode(
            id: "/root/beta/sub",
            name: "sub",
            isDirectory: true,
            allocatedBytes: 2_500,
            logicalBytes: 2_400,
            itemCount: 10,
            modifiedAt: nil,
            children: [],
            inaccessibleDirectoryCount: 1
        )
        let beta = SpaceTreeNode(
            id: "/root/beta",
            name: "beta",
            isDirectory: true,
            allocatedBytes: 3_000,
            logicalBytes: 2_800,
            itemCount: 15,
            modifiedAt: nil,
            children: [betaSub],
            inaccessibleDirectoryCount: 1
        )
        let gamma = SpaceTreeNode(
            id: "/root/gamma.bin",
            name: "gamma.bin",
            isDirectory: false,
            allocatedBytes: 1_000,
            logicalBytes: 900,
            itemCount: 1,
            modifiedAt: nil,
            children: [],
            inaccessibleDirectoryCount: 0
        )
        let root = SpaceTreeNode(
            id: "/root",
            name: "root",
            isDirectory: true,
            allocatedBytes: 10_000,
            logicalBytes: 9_500,
            itemCount: 50,
            modifiedAt: nil,
            children: [alpha, beta, gamma],
            inaccessibleDirectoryCount: 2
        )

        // 1. Removing materialized child under hasUnloadedChildren preserves the 4_000 unmaterialized rollup.
        let afterDirectFile = root.pruning(removedTargets: [
            AnalyzeRemovedTarget(path: "/root/alpha/big.bin", allocatedBytes: 2_000, logicalBytes: 1_900, itemCount: 1),
        ])
        XCTAssertEqual(afterDirectFile.allocatedBytes, 8_000)
        XCTAssertEqual(afterDirectFile.logicalBytes, 7_600)
        XCTAssertEqual(afterDirectFile.itemCount, 49)
        let prunedAlpha1 = afterDirectFile.children.first { $0.id == "/root/alpha" }
        XCTAssertEqual(prunedAlpha1?.allocatedBytes, 4_000)
        XCTAssertEqual(prunedAlpha1?.children.isEmpty, true)
        XCTAssertEqual(afterDirectFile.children.map(\.name), ["alpha", "beta", "gamma.bin"])

        // 2. Removing a deep unmaterialized large file subtracts from deepest materialized ancestor (alpha) and re-sorts root children.
        let afterDeepLarge = afterDirectFile.pruning(removedTargets: [
            AnalyzeRemovedTarget(path: "/root/alpha/deep/l5/l6/huge.iso", allocatedBytes: 2_500, logicalBytes: 2_500, itemCount: 1),
        ])
        XCTAssertEqual(afterDeepLarge.allocatedBytes, 5_500)
        XCTAssertEqual(afterDeepLarge.itemCount, 48)
        XCTAssertEqual(afterDeepLarge.children.map(\.name), ["beta", "alpha", "gamma.bin"])
        XCTAssertEqual(afterDeepLarge.children[1].allocatedBytes, 1_500)

        // 3. Nested duplicate targets (/root/beta and /root/beta/sub) collapse so /root/beta is subtracted once only.
        let afterNested = afterDeepLarge.pruning(removedTargets: [
            AnalyzeRemovedTarget(path: "/root/beta/sub", allocatedBytes: 2_500, logicalBytes: 2_400, itemCount: 10),
            AnalyzeRemovedTarget(path: "/root/beta", allocatedBytes: 3_000, logicalBytes: 2_800, itemCount: 15),
        ])
        XCTAssertEqual(afterNested.allocatedBytes, 2_500)
        XCTAssertEqual(afterNested.logicalBytes, 2_300)
        XCTAssertEqual(afterNested.itemCount, 33)
        XCTAssertEqual(afterNested.inaccessibleDirectoryCount, 1)
        XCTAssertEqual(afterNested.children.map(\.name), ["alpha", "gamma.bin"])

        // 4. filterLargeFiles removes exact file and directory-nested descendants without false prefix matches.
        let mod = Date(timeIntervalSinceReferenceDate: 760_000_000)
        let largeEntries = [
            FastLargeFileEntry(id: "/root/gamma.bin", url: URL(fileURLWithPath: "/root/gamma.bin"), name: "gamma.bin", parentPath: "/root", allocatedBytes: 1_000, logicalBytes: 900, modifiedAt: mod, isOldAndLarge: false),
            FastLargeFileEntry(id: "/root/beta/sub/movie.mov", url: URL(fileURLWithPath: "/root/beta/sub/movie.mov"), name: "movie.mov", parentPath: "/root/beta/sub", allocatedBytes: 2_000, logicalBytes: 2_000, modifiedAt: mod, isOldAndLarge: false),
            FastLargeFileEntry(id: "/root/beta2/keep.mov", url: URL(fileURLWithPath: "/root/beta2/keep.mov"), name: "keep.mov", parentPath: "/root/beta2", allocatedBytes: 2_000, logicalBytes: 2_000, modifiedAt: mod, isOldAndLarge: false),
        ]
        let remaining = SpaceTreeNode.filterLargeFiles(largeEntries, removingPaths: ["/root/gamma.bin", "/root/beta"])
        XCTAssertEqual(remaining.map(\.id), ["/root/beta2/keep.mov"])
    }

    func testSnapshotMetadataRelativeAgeFormatting() {
        let base = Date(timeIntervalSinceReferenceDate: 760_000_000)
        XCTAssertEqual(
            AnalyzeSnapshotMetadata.formattedRelativeAge(from: base, relativeTo: base.addingTimeInterval(30)),
            NSLocalizedString("just now", comment: "")
        )
        XCTAssertEqual(
            AnalyzeSnapshotMetadata.formattedRelativeAge(from: base, relativeTo: base.addingTimeInterval(-15)),
            NSLocalizedString("just now", comment: "")
        )
        XCTAssertEqual(
            AnalyzeSnapshotMetadata.formattedRelativeAge(from: base, relativeTo: base.addingTimeInterval(5 * 60 + 20)),
            String(format: NSLocalizedString("%lldm ago", comment: ""), Int64(5))
        )
        XCTAssertEqual(
            AnalyzeSnapshotMetadata.formattedRelativeAge(from: base, relativeTo: base.addingTimeInterval(3 * 3_600 + 10)),
            String(format: NSLocalizedString("%lldh ago", comment: ""), Int64(3))
        )
        XCTAssertEqual(
            AnalyzeSnapshotMetadata.formattedRelativeAge(from: base, relativeTo: base.addingTimeInterval(2 * 86_400 + 100)),
            String(format: NSLocalizedString("%lldd ago", comment: ""), Int64(2))
        )
    }

    func testRealisticBoundedTreeCompressesCompactlyAndStaysWellUnderHardCap() async throws {
        let cacheDir = try makeTempDir("realistic-footprint")
        let identity = DiskFileIdentity(deviceID: 19, inode: 42_000)
        let store = AnalyzeSnapshotStore(
            directoryURL: cacheDir,
            rootIdentityReader: { _ in identity }
        )
        let now = Date(timeIntervalSinceReferenceDate: 760_000_000)
        let rootPath = "/Users/developer"

        // Build a realistic 10,000-node bounded tree (2,000 directories + 8,000 files + 500 large files).
        var topChildren: [SpaceTreeNode] = []
        topChildren.reserveCapacity(40)
        for group in 0..<40 {
            let groupName = "workspace-\(group)"
            let groupPath = "\(rootPath)/\(groupName)"
            var subDirs: [SpaceTreeNode] = []
            subDirs.reserveCapacity(50)
            for sub in 0..<50 {
                let subName = "module-\(sub)"
                let subPath = "\(groupPath)/\(subName)"
                var files: [SpaceTreeNode] = []
                files.reserveCapacity(4)
                for f in 0..<4 {
                    let fileName = "artifact-\(f).o"
                    files.append(SpaceTreeNode(
                        id: "\(subPath)/\(fileName)",
                        name: fileName,
                        isDirectory: false,
                        allocatedBytes: 16_384,
                        logicalBytes: 14_000,
                        itemCount: 1,
                        modifiedAt: now,
                        children: [],
                        inaccessibleDirectoryCount: 0
                    ))
                }
                subDirs.append(SpaceTreeNode(
                    id: subPath,
                    name: subName,
                    isDirectory: true,
                    allocatedBytes: 65_536,
                    logicalBytes: 56_000,
                    itemCount: 5,
                    modifiedAt: now,
                    children: files,
                    inaccessibleDirectoryCount: 0,
                    hasUnloadedChildren: true
                ))
            }
            topChildren.append(SpaceTreeNode(
                id: groupPath,
                name: groupName,
                isDirectory: true,
                allocatedBytes: 50 * 65_536,
                logicalBytes: 50 * 56_000,
                itemCount: 251,
                modifiedAt: now,
                children: subDirs,
                inaccessibleDirectoryCount: 0
            ))
        }

        let rootNode = SpaceTreeNode(
            id: rootPath,
            name: "developer",
            isDirectory: true,
            allocatedBytes: 40 * 50 * 65_536,
            logicalBytes: 40 * 50 * 56_000,
            itemCount: 10_040,
            modifiedAt: now,
            children: topChildren,
            inaccessibleDirectoryCount: 0
        )
        let largeFiles = (0..<500).map { idx -> FastLargeFileEntry in
            let path = "\(rootPath)/workspace-\(idx % 40)/module-\(idx % 50)/archive-\(idx).dmg"
            return FastLargeFileEntry(
                id: path,
                url: URL(fileURLWithPath: path, isDirectory: false),
                name: "archive-\(idx).dmg",
                parentPath: "\(rootPath)/workspace-\(idx % 40)/module-\(idx % 50)",
                allocatedBytes: UInt64(100_000_000 + idx * 4_096),
                logicalBytes: UInt64(100_000_000 + idx * 4_096),
                modifiedAt: now,
                isOldAndLarge: idx % 2 == 0
            )
        }
        let snapshot = AnalyzeDiskSnapshot(
            rootPath: rootPath,
            rootDeviceID: identity.deviceID,
            rootInode: identity.inode,
            capturedAt: now,
            capturedWithFullDiskAccess: true,
            result: FastTreeScanResult(
                rootNode: rootNode,
                largeFiles: largeFiles,
                scannedItems: 800_000,
                inaccessibleDirectoryCount: 0,
                skippedDatalessCount: 0,
                duration: 12.4
            )
        )

        await store.save(snapshot, now: now)
        let stats = await store.storageStats()
        XCTAssertEqual(stats.fileCount, 1)
        XCTAssertLessThan(
            stats.totalBytes,
            512 * 1_024,
            "10k-node + 500-large-file LZFSE snapshot should compress below 512 KiB (got \(stats.totalBytes) bytes)"
        )

        let started = ProcessInfo.processInfo.systemUptime
        let loadedRaw = await store.load(forRootPath: rootPath, maxAge: 86_400, now: now)
        let decodeSeconds = ProcessInfo.processInfo.systemUptime - started
        let loaded = try XCTUnwrap(loadedRaw)
        XCTAssertEqual(loaded.snapshot, snapshot)
        XCTAssertLessThan(decodeSeconds, 0.5, "Snapshot load should complete quickly (took \(decodeSeconds)s)")
    }
}
