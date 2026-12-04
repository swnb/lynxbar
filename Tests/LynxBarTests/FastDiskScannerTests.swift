import Darwin
import Foundation
import XCTest
@testable import LynxBar

final class FastDiskScannerTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarFastScan-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func writeFile(at url: URL, byteCount: Int, fill: UInt8 = 0x5A) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = Data(repeating: fill, count: byteCount)
        try data.write(to: url, options: .atomic)
    }

    private func statAllocatedBytes(at url: URL) throws -> UInt64 {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &st)
        }
        XCTAssertEqual(rc, 0)
        return st.st_blocks > 0 ? UInt64(st.st_blocks) * 512 : 0
    }

    func testMeasureAndScanTreeMatchExactAllocatedBytesAndRollup() async throws {
        let root = try makeTempDir("rollup")
        let fileA = root.appendingPathComponent("alpha/one.bin")
        let fileB = root.appendingPathComponent("alpha/deep/two.bin")
        let fileC = root.appendingPathComponent("beta/three.bin")

        try writeFile(at: fileA, byteCount: 32_768)
        try writeFile(at: fileB, byteCount: 65_536)
        try writeFile(at: fileC, byteCount: 16_384)

        let expectedAllocated = try statAllocatedBytes(at: fileA)
            + statAllocatedBytes(at: fileB)
            + statAllocatedBytes(at: fileC)
        let expectedLogical: UInt64 = 32_768 + 65_536 + 16_384

        let scanner = FastDiskScanner(maxConcurrency: 4)
        let measured = await scanner.measureDirectoryBytes(at: root)
        XCTAssertEqual(measured.allocatedBytes, expectedAllocated)
        XCTAssertEqual(measured.logicalBytes, expectedLogical)
        XCTAssertEqual(measured.fileCount, 3)
        XCTAssertEqual(measured.inaccessibleDirectoryCount, 0)

        var completed: FastTreeScanResult?
        for try await event in scanner.scanTree(at: root, largeFileThreshold: 50_000, oldFileThreshold: 10_000) {
            if case .completed(let result) = event {
                completed = result
            }
        }
        let result = try XCTUnwrap(completed)
        XCTAssertEqual(result.rootNode.allocatedBytes, expectedAllocated)
        XCTAssertEqual(result.rootNode.logicalBytes, expectedLogical)
        XCTAssertEqual(result.rootNode.children.map(\.name), ["alpha", "beta"])

        let alphaDir = root.appendingPathComponent("alpha", isDirectory: true).resolvingSymlinksInPath()
        let deepDir = alphaDir.appendingPathComponent("deep", isDirectory: true)
        let chain = result.rootNode.pathChain(to: deepDir)
        XCTAssertEqual(chain.map(\.name), [result.rootNode.name, "alpha", "deep"])
        XCTAssertEqual(result.rootNode.node(at: deepDir)?.logicalBytes, 65_536)

        // Only two.bin (65_536) exceeds 50_000 large threshold
        XCTAssertEqual(result.largeFiles.map(\.name), ["two.bin"])
        XCTAssertFalse(try XCTUnwrap(result.largeFiles.first).isOldAndLarge)
    }

    func testHardlinksAreDeduplicatedInBothMeasureAndScanTree() async throws {
        let root = try makeTempDir("hardlink")
        let original = root.appendingPathComponent("a/original.bin")
        let hardlink = root.appendingPathComponent("b/linked.bin")
        try writeFile(at: original, byteCount: 65_536)
        try FileManager.default.createDirectory(
            at: hardlink.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.linkItem(at: original, to: hardlink)

        let singleFileAllocated = try statAllocatedBytes(at: original)
        let scanner = FastDiskScanner(maxConcurrency: 4)

        let measured = await scanner.measureDirectoryBytes(at: root)
        XCTAssertEqual(
            measured.allocatedBytes,
            singleFileAllocated,
            "Hardlinked inode must only contribute physical bytes once"
        )
        XCTAssertEqual(measured.logicalBytes, 65_536)

        var completed: FastTreeScanResult?
        for try await event in scanner.scanTree(at: root, largeFileThreshold: 32_768) {
            if case .completed(let result) = event {
                completed = result
            }
        }
        let treeResult = try XCTUnwrap(completed)
        XCTAssertEqual(treeResult.rootNode.allocatedBytes, singleFileAllocated)
        XCTAssertEqual(treeResult.largeFiles.count, 1)
        // Two child directories ("a", "b") + one deduplicated regular file = 3 items (not 4).
        XCTAssertEqual(treeResult.rootNode.itemCount, 3)
    }

    func testSymlinksAreNotFollowedAndDoNotCycle() async throws {
        let root = try makeTempDir("symlink")
        let outside = try makeTempDir("outside-target")
        try writeFile(at: outside.appendingPathComponent("huge.bin"), byteCount: 131_072)
        try writeFile(at: root.appendingPathComponent("local.bin"), byteCount: 8_192)

        let outsideLink = root.appendingPathComponent("escape-link")
        try FileManager.default.createSymbolicLink(at: outsideLink, withDestinationURL: outside)
        let selfLoop = root.appendingPathComponent("loop-link")
        try FileManager.default.createSymbolicLink(at: selfLoop, withDestinationURL: root)

        let localAllocated = try statAllocatedBytes(at: root.appendingPathComponent("local.bin"))
        let scanner = FastDiskScanner(maxConcurrency: 4)

        let measured = await scanner.measureDirectoryBytes(at: root)
        XCTAssertEqual(measured.allocatedBytes, localAllocated)
        XCTAssertEqual(measured.logicalBytes, 8_192)

        var completed: FastTreeScanResult?
        for try await event in scanner.scanTree(at: root) {
            if case .completed(let result) = event {
                completed = result
            }
        }
        let treeResult = try XCTUnwrap(completed)
        XCTAssertEqual(treeResult.rootNode.allocatedBytes, localAllocated)
    }

    func testOldAndLargeFileExtractionAndSingleFileMeasure() async throws {
        let root = try makeTempDir("old-large")
        let oldFile = root.appendingPathComponent("archive.tar")
        let recentFile = root.appendingPathComponent("recent.tar")
        try writeFile(at: oldFile, byteCount: 40_960)
        try writeFile(at: recentFile, byteCount: 40_960)

        let now = Date()
        let oldDate = now.addingTimeInterval(-120 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldFile.path)

        let scanner = FastDiskScanner(maxConcurrency: 2)
        let singleMeasured = await scanner.measureDirectoryBytes(at: oldFile)
        XCTAssertEqual(singleMeasured.fileCount, 1)
        XCTAssertEqual(singleMeasured.logicalBytes, 40_960)

        var completed: FastTreeScanResult?
        for try await event in scanner.scanTree(
            at: root,
            largeFileThreshold: 1_000_000,
            oldFileThreshold: 20_000,
            oldFileAge: 90 * 86_400,
            now: now
        ) {
            if case .completed(let result) = event {
                completed = result
            }
        }
        let result = try XCTUnwrap(completed)
        XCTAssertEqual(result.largeFiles.map(\.name), ["archive.tar"])
        XCTAssertTrue(try XCTUnwrap(result.largeFiles.first).isOldAndLarge)
    }

    func testPermissionDeniedDirectoryIsCountedGracefully() async throws {
        // Skip only if running as root (UID 0 bypasses POSIX 000 permissions).
        if geteuid() == 0 {
            throw XCTSkip("Running as root bypasses chmod 000 EACCES checks")
        }
        let root = try makeTempDir("eacces")
        let readable = root.appendingPathComponent("ok/file.bin")
        let lockedDir = root.appendingPathComponent("locked", isDirectory: true)
        try writeFile(at: readable, byteCount: 8_192)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
        }

        let scanner = FastDiskScanner(maxConcurrency: 2)
        let measured = await scanner.measureDirectoryBytes(at: root)
        XCTAssertEqual(measured.logicalBytes, 8_192)
        XCTAssertEqual(measured.inaccessibleDirectoryCount, 1)

        var completed: FastTreeScanResult?
        for try await event in scanner.scanTree(at: root) {
            if case .completed(let result) = event {
                completed = result
            }
        }
        let result = try XCTUnwrap(completed)
        XCTAssertEqual(result.inaccessibleDirectoryCount, 1)
        XCTAssertEqual(result.rootNode.logicalBytes, 8_192)
    }

    func testScanTreeRejectsInvalidRootsAndSupportsCancellation() async throws {
        let root = try makeTempDir("errors")
        let file = root.appendingPathComponent("plain.txt")
        try writeFile(at: file, byteCount: 64)
        let link = root.appendingPathComponent("dir-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        let missing = root.appendingPathComponent("does-not-exist", isDirectory: true)

        let scanner = FastDiskScanner(maxConcurrency: 2)

        do {
            for try await _ in scanner.scanTree(at: file) {}
            XCTFail("Expected notDirectory error")
        } catch let error as FastDiskScannerError {
            XCTAssertEqual(error, .notDirectory)
        }

        do {
            for try await _ in scanner.scanTree(at: link) {}
            XCTFail("Expected symbolicLink error")
        } catch let error as FastDiskScannerError {
            XCTAssertEqual(error, .symbolicLink)
        }

        do {
            for try await _ in scanner.scanTree(at: missing) {}
            XCTFail("Expected unavailable error")
        } catch let error as FastDiskScannerError {
            XCTAssertEqual(error, .unavailable)
        }

        // Create a moderately broad tree and cancel the consuming task immediately.
        let cancelRoot = try makeTempDir("cancel")
        for idx in 0..<25 {
            try writeFile(
                at: cancelRoot.appendingPathComponent("d\(idx)/f.bin"),
                byteCount: 1_024
            )
        }
        let task = Task {
            for try await _ in scanner.scanTree(at: cancelRoot) {
                try Task.checkCancellation()
            }
        }
        task.cancel()
        do {
            try await task.value
        } catch is CancellationError {
            // Expected when cancelled in flight
        }
    }

    func testScanTreeRespectsDepthNodeBudgetAndOpaquePackagesWhilePreservingExactTotals() async throws {
        let root = try makeTempDir("bounded-tree")
        // Build a 5-level deep subtree + an opaque .app bundle + a deep large file.
        let deepFile = root.appendingPathComponent("lvl1/lvl2/lvl3/lvl4/lvl5/big.bin")
        let bundleFile = root.appendingPathComponent("Sample.app/Contents/MacOS/binary.bin")
        let shallowFile = root.appendingPathComponent("top.bin")
        try writeFile(at: deepFile, byteCount: 65_536)
        try writeFile(at: bundleFile, byteCount: 32_768)
        try writeFile(at: shallowFile, byteCount: 8_192)
        for i in 0..<8 {
            try writeFile(at: root.appendingPathComponent("wide/dir\(i)/item.bin"), byteCount: 4_096)
        }

        let scanner = FastDiskScanner(
            maxConcurrency: 4,
            maxDirectFilesPerDirectory: 10,
            maxLargeFileResults: 20,
            maxRetainedDepth: 2,
            maxRetainedDirectoryNodes: 6,
            maxRetainedFileNodes: 6
        )
        let exact = await scanner.measureDirectoryBytes(at: root)

        var completed: FastTreeScanResult?
        for try await event in scanner.scanTree(at: root, largeFileThreshold: 50_000) {
            if case .completed(let result) = event {
                completed = result
            }
        }
        let result = try XCTUnwrap(completed)

        // Exact byte and item rollups must match measureDirectoryBytes despite depth/node caps.
        XCTAssertEqual(result.rootNode.allocatedBytes, exact.allocatedBytes)
        XCTAssertEqual(result.rootNode.logicalBytes, exact.logicalBytes)
        XCTAssertEqual(result.rootNode.itemCount, exact.itemCount)

        // Large file at depth 5 must still be discovered even though depth > maxRetainedDepth.
        XCTAssertEqual(result.largeFiles.map(\.name), ["big.bin"])

        // Count materialized directory nodes and verify strict ceiling.
        func countDirectories(_ node: SpaceTreeNode) -> Int {
            guard node.isDirectory else { return 0 }
            return 1 + node.children.reduce(0) { $0 + countDirectories($1) }
        }
        XCTAssertLessThanOrEqual(countDirectories(result.rootNode), 6)

        // Opaque .app package stays visible as a child directory but rolls up internals without retaining Contents/.
        let appNode = try XCTUnwrap(result.rootNode.children.first { $0.name == "Sample.app" })
        XCTAssertTrue(appNode.isDirectory)
        XCTAssertTrue(appNode.hasUnloadedChildren)
        XCTAssertTrue(appNode.children.isEmpty)
        XCTAssertEqual(appNode.logicalBytes, 32_768)
    }
}
