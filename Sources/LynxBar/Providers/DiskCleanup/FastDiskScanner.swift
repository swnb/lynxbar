import Darwin
import Foundation
import os

/// Aggregated physical size and metadata summary returned by `FastDiskScanner.measureDirectoryBytes`.
struct FastDirectorySize: Sendable, Equatable {
    static let zero = FastDirectorySize(
        allocatedBytes: 0,
        logicalBytes: 0,
        itemCount: 0,
        fileCount: 0,
        latestModifiedAt: nil,
        inaccessibleDirectoryCount: 0,
        skippedDatalessCount: 0
    )

    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    let itemCount: Int
    let fileCount: Int
    let latestModifiedAt: Date?
    let inaccessibleDirectoryCount: Int
    let skippedDatalessCount: Int
}

/// Recursive directory or file node produced by `FastDiskScanner.scanTree` for interactive space analysis.
///
/// Stores canonical path `id` instead of a heap-allocated `URL` and derives `url` on demand so large directory
/// trees stay compact in memory. When `hasUnloadedChildren` is `true`, deep descendants were rolled up into
/// `allocatedBytes` / `logicalBytes` / `itemCount` without materializing child nodes; drilling into the
/// directory triggers an on-demand focused scan.
struct SpaceTreeNode: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let isDirectory: Bool
    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    let itemCount: Int
    let modifiedAt: Date?
    let children: [SpaceTreeNode]
    let inaccessibleDirectoryCount: Int
    let hasUnloadedChildren: Bool

    /// Derives the file URL from canonical path `id` on demand instead of retaining a `CFURL` per node.
    var url: URL {
        URL(fileURLWithPath: id, isDirectory: isDirectory)
    }

    init(
        id: String,
        name: String,
        isDirectory: Bool,
        allocatedBytes: UInt64,
        logicalBytes: UInt64,
        itemCount: Int,
        modifiedAt: Date?,
        children: [SpaceTreeNode],
        inaccessibleDirectoryCount: Int,
        hasUnloadedChildren: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.itemCount = itemCount
        self.modifiedAt = modifiedAt
        self.children = children
        self.inaccessibleDirectoryCount = inaccessibleDirectoryCount
        self.hasUnloadedChildren = hasUnloadedChildren
    }

    /// Resolves a descendant node matching `targetURL` (by standardized path), returning `self` when equal.
    func node(at targetURL: URL) -> SpaceTreeNode? {
        let targetPath = targetURL.standardizedFileURL.path
        if id == targetPath {
            return self
        }
        guard isDirectory else { return nil }
        for child in children {
            if child.id == targetPath {
                return child
            }
            if child.isDirectory, targetPath.hasPrefix(child.id + "/") {
                return child.node(at: targetURL)
            }
        }
        return nil
    }

    /// Returns the breadcrumb chain from this root down to `targetURL`, or `[self]` when not found.
    func pathChain(to targetURL: URL) -> [SpaceTreeNode] {
        let targetPath = targetURL.standardizedFileURL.path
        if id == targetPath {
            return [self]
        }
        guard isDirectory else { return [self] }
        for child in children where child.isDirectory {
            if child.id == targetPath {
                return [self, child]
            }
            if targetPath.hasPrefix(child.id + "/") {
                let tail = child.pathChain(to: targetURL)
                if tail.last?.id == targetPath {
                    return [self] + tail
                }
            }
        }
        return [self]
    }
}

/// Path and pre-removal accounting for a file or folder deleted from an `Analyze` scan result.
struct AnalyzeRemovedTarget: Sendable, Equatable {
    let path: String
    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    let itemCount: Int
}

extension SpaceTreeNode {
    /// Returns a copy of this tree with `removedTargets` pruned and ancestor totals adjusted by exact removed deltas.
    ///
    /// Nested targets (e.g. `/a/b` and `/a/b/c`) are collapsed before traversal so bytes are never double-subtracted.
    /// Rolled-up bytes inside `hasUnloadedChildren` or truncated direct-file directories are preserved by subtracting
    /// exact removed deltas rather than re-summing remaining materialized children.
    func pruning(removedTargets: [AnalyzeRemovedTarget]) -> SpaceTreeNode {
        let collapsed = Self.collapseNestedTargets(removedTargets)
        guard !collapsed.isEmpty else { return self }
        let relevant = collapsed.filter { Self.isStrictDescendant($0.path, of: id) }
        guard !relevant.isEmpty else { return self }
        return pruneSubtree(targets: relevant).node
    }

    /// Filters `files` to drop any entry matching a path in `removedPaths` or nested beneath a removed directory path.
    static func filterLargeFiles(
        _ files: [FastLargeFileEntry],
        removingPaths removedPaths: Set<String>
    ) -> [FastLargeFileEntry] {
        guard !removedPaths.isEmpty else { return files }
        let normalizedRemoved = Set(
            removedPaths
                .filter { !$0.isEmpty }
                .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        )
        guard !normalizedRemoved.isEmpty else { return files }
        return files.filter { entry in
            let entryPath = URL(fileURLWithPath: entry.id).standardizedFileURL.path
            for removedPath in normalizedRemoved {
                if entryPath == removedPath || isStrictDescendant(entryPath, of: removedPath) {
                    return false
                }
            }
            return true
        }
    }

    /// Aggregated removed byte, item, and inaccessible counts propagated up the tree during pruning.
    private struct PruneDelta {
        var allocatedBytes: UInt64 = 0
        var logicalBytes: UInt64 = 0
        var itemCount: Int = 0
        var inaccessibleDirectoryCount: Int = 0
        var didMutate: Bool = false

        /// Merges a child subtree's removal delta into this accumulator using saturating arithmetic.
        mutating func accumulate(_ other: PruneDelta) {
            allocatedBytes = Self.saturatingAdd(allocatedBytes, other.allocatedBytes)
            logicalBytes = Self.saturatingAdd(logicalBytes, other.logicalBytes)
            itemCount += other.itemCount
            inaccessibleDirectoryCount += other.inaccessibleDirectoryCount
            didMutate = didMutate || other.didMutate
        }

        /// Adds two `UInt64` byte counts while clamping overflow to `UInt64.max`.
        private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? UInt64.max : sum
        }
    }

    /// Recursively removes matching descendants, propagates exact removed deltas upward, and re-sorts affected children.
    private func pruneSubtree(targets: [AnalyzeRemovedTarget]) -> (node: SpaceTreeNode, delta: PruneDelta) {
        guard isDirectory else {
            return (self, PruneDelta())
        }

        var directTargetPaths = Set<String>()
        for target in targets {
            directTargetPaths.insert(target.path)
        }

        var delta = PruneDelta()
        var keptChildren: [SpaceTreeNode] = []
        keptChildren.reserveCapacity(children.count)
        var consumedTargetPaths = Set<String>()

        for child in children {
            if directTargetPaths.contains(child.id) {
                consumedTargetPaths.insert(child.id)
                delta.accumulate(PruneDelta(
                    allocatedBytes: child.allocatedBytes,
                    logicalBytes: child.logicalBytes,
                    itemCount: child.itemCount,
                    inaccessibleDirectoryCount: child.inaccessibleDirectoryCount,
                    didMutate: true
                ))
                continue
            }

            if child.isDirectory {
                let childTargets = targets.filter { Self.isStrictDescendant($0.path, of: child.id) }
                if !childTargets.isEmpty {
                    for target in childTargets {
                        consumedTargetPaths.insert(target.path)
                    }
                    let pruned = child.pruneSubtree(targets: childTargets)
                    keptChildren.append(pruned.node)
                    delta.accumulate(pruned.delta)
                    continue
                }
            }

            keptChildren.append(child)
        }

        // Any remaining target is nested beneath `self` with no deeper materialized directory ancestor (e.g. a depth-6 large file).
        for target in targets where !consumedTargetPaths.contains(target.path) {
            delta.accumulate(PruneDelta(
                allocatedBytes: target.allocatedBytes,
                logicalBytes: target.logicalBytes,
                itemCount: max(0, target.itemCount),
                inaccessibleDirectoryCount: 0,
                didMutate: true
            ))
        }

        guard delta.didMutate else {
            return (self, delta)
        }

        keptChildren.sort {
            if $0.allocatedBytes != $1.allocatedBytes {
                return $0.allocatedBytes > $1.allocatedBytes
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }

        let updatedNode = SpaceTreeNode(
            id: id,
            name: name,
            isDirectory: isDirectory,
            allocatedBytes: allocatedBytes > delta.allocatedBytes ? allocatedBytes - delta.allocatedBytes : 0,
            logicalBytes: logicalBytes > delta.logicalBytes ? logicalBytes - delta.logicalBytes : 0,
            itemCount: max(0, itemCount - delta.itemCount),
            modifiedAt: modifiedAt,
            children: keptChildren,
            inaccessibleDirectoryCount: max(0, inaccessibleDirectoryCount - delta.inaccessibleDirectoryCount),
            hasUnloadedChildren: hasUnloadedChildren
        )
        return (updatedNode, delta)
    }

    /// Deduplicates `targets` by standardized path and drops any path strictly nested beneath another removed ancestor.
    private static func collapseNestedTargets(_ targets: [AnalyzeRemovedTarget]) -> [AnalyzeRemovedTarget] {
        var uniqueByPath: [String: AnalyzeRemovedTarget] = [:]
        for target in targets where !target.path.isEmpty {
            let normalized = URL(fileURLWithPath: target.path).standardizedFileURL.path
            if uniqueByPath[normalized] == nil {
                uniqueByPath[normalized] = AnalyzeRemovedTarget(
                    path: normalized,
                    allocatedBytes: target.allocatedBytes,
                    logicalBytes: target.logicalBytes,
                    itemCount: max(0, target.itemCount)
                )
            }
        }
        let sorted = uniqueByPath.values.sorted { lhs, rhs in
            if lhs.path.count != rhs.path.count {
                return lhs.path.count < rhs.path.count
            }
            return lhs.path < rhs.path
        }
        var collapsed: [AnalyzeRemovedTarget] = []
        for candidate in sorted {
            let coveredByAncestor = collapsed.contains { ancestor in
                isStrictDescendant(candidate.path, of: ancestor.path)
            }
            if !coveredByAncestor {
                collapsed.append(candidate)
            }
        }
        return collapsed
    }

    /// Returns `true` when `path` is strictly inside `ancestorPath` at a path component boundary.
    private static func isStrictDescendant(_ path: String, of ancestorPath: String) -> Bool {
        if ancestorPath == "/" {
            return path.count > 1 && path.hasPrefix("/")
        }
        return path.hasPrefix(ancestorPath + "/")
    }
}

/// Large or old regular file discovered during a `FastDiskScanner.scanTree` pass.
struct FastLargeFileEntry: Identifiable, Sendable, Equatable {
    let id: String
    let url: URL
    let name: String
    let parentPath: String
    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    let modifiedAt: Date
    let isOldAndLarge: Bool
}

/// Incremental progress snapshot emitted while `FastDiskScanner.scanTree` traverses a directory tree.
struct FastTreeScanProgress: Sendable, Equatable {
    let scannedItems: Int
    let scannedBytes: UInt64
    let inaccessibleDirectoryCount: Int
    let currentPath: String
}

/// Final result emitted when `FastDiskScanner.scanTree` completes.
struct FastTreeScanResult: Sendable, Equatable {
    let rootNode: SpaceTreeNode
    let largeFiles: [FastLargeFileEntry]
    let scannedItems: Int
    let inaccessibleDirectoryCount: Int
    let skippedDatalessCount: Int
    let duration: TimeInterval
}

/// Stream event emitted by `FastDiskScanner.scanTree`.
enum FastTreeScanEvent: Sendable, Equatable {
    case progress(FastTreeScanProgress)
    case completed(FastTreeScanResult)
}

/// Errors thrown when a fast tree scan root cannot be opened safely.
enum FastDiskScannerError: Error, Sendable, Equatable {
    case unavailable
    case permissionDenied
    case notDirectory
    case symbolicLink
}

extension FastDiskScannerError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .unavailable:
            return NSLocalizedString("The target folder is unavailable.", comment: "")
        case .permissionDenied:
            return NSLocalizedString("Permission denied while opening this folder.", comment: "")
        case .notDirectory:
            return NSLocalizedString("The target path is not a folder.", comment: "")
        case .symbolicLink:
            return NSLocalizedString("Symbolic links are not followed during scanning.", comment: "")
        }
    }
}

/// Pure-Swift `getattrlistbulk(2)` physical-size and directory-tree scanner.
///
/// Uses `O_NOFOLLOW` directory descriptors, same-device mount boundary checks, `(st_dev, st_ino)`
/// hardlink/directory deduplication, `SF_DATALESS` iCloud placeholder skipping, and a bounded
/// cooperative worker pool to avoid file-descriptor exhaustion (`EMFILE`).
struct FastDiskScanner: Sendable {
    /// Maximum concurrent open directory descriptors during tree traversal.
    let maxConcurrency: Int
    /// Maximum leaf file children kept per directory node in `SpaceTreeNode` (totals remain exact).
    let maxDirectFilesPerDirectory: Int
    /// Maximum large/old files retained in `FastTreeScanResult.largeFiles`.
    let maxLargeFileResults: Int
    /// Maximum directory depth materialized into interactive `SpaceTreeNode` children (deeper subtrees roll up exact totals).
    let maxRetainedDepth: Int
    /// Global ceiling on materialized directory nodes across one `scanTree` pass (excess subtrees roll up exact totals).
    let maxRetainedDirectoryNodes: Int
    /// Global ceiling on materialized direct file nodes across one `scanTree` pass (excess files roll up exact totals).
    let maxRetainedFileNodes: Int

    /// Initializes a scanner with bounded descriptor concurrency and global tree memory caps.
    init(
        maxConcurrency: Int = 6,
        maxDirectFilesPerDirectory: Int = 100,
        maxLargeFileResults: Int = 500,
        maxRetainedDepth: Int = 4,
        maxRetainedDirectoryNodes: Int = 15_000,
        maxRetainedFileNodes: Int = 40_000
    ) {
        self.maxConcurrency = max(1, min(16, maxConcurrency))
        self.maxDirectFilesPerDirectory = max(10, maxDirectFilesPerDirectory)
        self.maxLargeFileResults = max(20, maxLargeFileResults)
        self.maxRetainedDepth = max(1, maxRetainedDepth)
        self.maxRetainedDirectoryNodes = max(1, maxRetainedDirectoryNodes)
        self.maxRetainedFileNodes = max(0, maxRetainedFileNodes)
    }

    // MARK: - Darwin Constants & Bulk Entry Model

    private static let vtypeRegular: UInt32 = 1 // VREG
    private static let vtypeDirectory: UInt32 = 2 // VDIR
    private static let vtypeSymlink: UInt32 = 5 // VLNK
    private static let flagDataless: UInt32 = UInt32(SF_DATALESS)
    private static let mountStatusBoundaryMask: UInt32 = UInt32(DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER)
    private static let bulkBufferSize = 65_536

    /// Synthetic/mount container paths skipped when scanning `/` so APFS Data volumes and external mounts are never double-counted.
    private static let skippedAbsolutePaths: Set<String> = [
        "/Volumes",
        "/System/Volumes",
        "/dev",
        "/net",
        "/home",
    ]

    /// Bundle/package extensions whose internals are rolled up for exact size without consuming tree node budget (drilling in rescans on demand).
    private static let opaquePackageExtensions: Set<String> = [
        "app",
        "framework",
        "bundle",
        "kext",
        "xpc",
        "appex",
        "plugin",
        "photoslibrary",
        "fcpbundle",
        "logicx",
        "vmwarevm",
        "utm",
        "xcarchive",
    ]

    /// Returns `true` when `name` has an opaque macOS package extension whose internals should roll up without retaining subnodes.
    private static func isOpaquePackageName(_ name: String) -> Bool {
        guard let dotIndex = name.lastIndex(of: ".") else { return false }
        let extStart = name.index(after: dotIndex)
        guard extStart < name.endIndex else { return false }
        return opaquePackageExtensions.contains(name[extStart...].lowercased())
    }

    private enum BulkReadResult {
        case entries([BulkEntry], inaccessibleEntryCount: Int)
        case failed(Int32)
    }

    private enum DecodedBulkEntry {
        case entry(BulkEntry)
        case inaccessible
        case skip
    }

    private struct BulkEntry: Sendable {
        let name: String
        let deviceID: UInt64
        let rawDeviceID: dev_t
        let objType: UInt32
        let inode: UInt64
        let modifiedAt: Date?
        let isDataless: Bool
        let isMountPoint: Bool
        let linkCount: UInt32
        let allocatedBytes: UInt64
        let logicalBytes: UInt64
    }

    // MARK: - High-Level Entrypoints

    /// Measures exact physical allocated bytes, item counts, and latest mtime for a file or directory tree.
    func measureDirectoryBytes(
        at url: URL,
        excludingSubpathPredicate: (@Sendable (URL, String) -> Bool)? = nil
    ) async -> FastDirectorySize {
        let standardized = url.standardizedFileURL
        var rootStat = stat()
        var statErrno: Int32 = 0
        let statResult = standardized.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                statErrno = EINVAL
                return -1
            }
            let rc = Darwin.lstat(path, &rootStat)
            if rc != 0 {
                statErrno = errno
            }
            return rc
        }
        guard statResult == 0 else {
            if statErrno == EACCES || statErrno == EPERM {
                return FastDirectorySize(
                    allocatedBytes: 0,
                    logicalBytes: 0,
                    itemCount: 0,
                    fileCount: 0,
                    latestModifiedAt: nil,
                    inaccessibleDirectoryCount: 1,
                    skippedDatalessCount: 0
                )
            }
            return .zero
        }

        let fileType = rootStat.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return .zero
        }
        if fileType == S_IFREG {
            let isDataless = (rootStat.st_flags & Self.flagDataless) != 0
            let modDate = Self.date(from: rootStat.st_mtimespec)
            if isDataless {
                return FastDirectorySize(
                    allocatedBytes: 0,
                    logicalBytes: 0,
                    itemCount: 1,
                    fileCount: 1,
                    latestModifiedAt: modDate,
                    inaccessibleDirectoryCount: 0,
                    skippedDatalessCount: 1
                )
            }
            let allocated = rootStat.st_blocks > 0 ? UInt64(rootStat.st_blocks) * 512 : 0
            let logical = rootStat.st_size > 0 ? UInt64(rootStat.st_size) : 0
            return FastDirectorySize(
                allocatedBytes: allocated,
                logicalBytes: logical,
                itemCount: 1,
                fileCount: 1,
                latestModifiedAt: modDate,
                inaccessibleDirectoryCount: 0,
                skippedDatalessCount: 0
            )
        }
        guard fileType == S_IFDIR else {
            return .zero
        }

        let rootDev = rootStat.st_dev
        let rootIdentity = DiskFileIdentity(
            deviceID: UInt64(truncatingIfNeeded: rootStat.st_dev),
            inode: UInt64(truncatingIfNeeded: rootStat.st_ino)
        )
        let rootPath = standardized.path
        let coordinator = BoundedWorkCoordinator<String>(initialItems: [rootPath])
        let state = OSAllocatedUnfairLock(initialState: MeasureAccumulator(
            seenDirectories: [rootIdentity],
            latestModifiedAt: Self.date(from: rootStat.st_mtimespec)
        ))

        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<maxConcurrency {
                    group.addTask {
                        while !Task.isCancelled {
                            guard let dirPath = await coordinator.nextItem() else {
                                return
                            }
                            let childDirs = Self.processMeasureDirectory(
                                at: dirPath,
                                rootDev: rootDev,
                                excludingSubpathPredicate: excludingSubpathPredicate,
                                state: state
                            )
                            await coordinator.completeItem(discovered: childDirs)
                        }
                    }
                }
            }
        } onCancel: {
            Task { await coordinator.cancelAll() }
        }

        return state.withLock { acc in
            FastDirectorySize(
                allocatedBytes: acc.allocatedBytes,
                logicalBytes: acc.logicalBytes,
                itemCount: acc.itemCount,
                fileCount: acc.fileCount,
                latestModifiedAt: acc.latestModifiedAt,
                inaccessibleDirectoryCount: acc.inaccessibleDirectoryCount,
                skippedDatalessCount: acc.skippedDatalessCount
            )
        }
    }

    /// Streams incremental progress and builds a memory-bounded drillable `SpaceTreeNode` tree plus large/old files for `Analyze`.
    func scanTree(
        at url: URL,
        largeFileThreshold: UInt64 = 100 * 1_048_576,
        oldFileThreshold: UInt64 = 50 * 1_048_576,
        oldFileAge: TimeInterval = 90 * 86_400,
        now: Date = Date()
    ) -> AsyncThrowingStream<FastTreeScanEvent, Error> {
        let maxConcurrency = self.maxConcurrency
        let maxDirectFiles = self.maxDirectFilesPerDirectory
        let maxLargeFiles = self.maxLargeFileResults
        let maxRetainedDepth = self.maxRetainedDepth
        let maxRetainedDirectoryNodes = self.maxRetainedDirectoryNodes
        let maxRetainedFileNodes = self.maxRetainedFileNodes

        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(32)) { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                let startedAt = ProcessInfo.processInfo.systemUptime
                let standardized = url.standardizedFileURL
                var rootStat = stat()
                var statErrno: Int32 = 0
                let statCode = standardized.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else {
                        statErrno = EINVAL
                        return -1
                    }
                    let rc = Darwin.lstat(path, &rootStat)
                    if rc != 0 {
                        statErrno = errno
                    }
                    return rc
                }
                guard statCode == 0 else {
                    if statErrno == EACCES || statErrno == EPERM {
                        continuation.finish(throwing: FastDiskScannerError.permissionDenied)
                    } else {
                        continuation.finish(throwing: FastDiskScannerError.unavailable)
                    }
                    return
                }

                let rootType = rootStat.st_mode & S_IFMT
                if rootType == S_IFLNK {
                    continuation.finish(throwing: FastDiskScannerError.symbolicLink)
                    return
                }
                guard rootType == S_IFDIR else {
                    continuation.finish(throwing: FastDiskScannerError.notDirectory)
                    return
                }

                let canonicalRoot = standardized.resolvingSymlinksInPath()
                var canonicalStat = stat()
                let canonicalStatCode = canonicalRoot.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else { return -1 }
                    return Darwin.lstat(path, &canonicalStat)
                }
                let effectiveStat = canonicalStatCode == 0 ? canonicalStat : rootStat
                let rootDev = effectiveStat.st_dev
                let rootIdentity = DiskFileIdentity(
                    deviceID: UInt64(truncatingIfNeeded: effectiveStat.st_dev),
                    inode: UInt64(truncatingIfNeeded: effectiveStat.st_ino)
                )
                let rootPath = canonicalRoot.path
                let rootName = canonicalRoot.lastPathComponent.isEmpty ? "/" : canonicalRoot.lastPathComponent

                let treeState = OSAllocatedUnfairLock(initialState: TreeScanState(
                    nodes: [
                        MutableTreeNode(
                            id: 0,
                            path: rootPath,
                            name: rootName,
                            depth: 0,
                            modifiedAt: Self.date(from: effectiveStat.st_mtimespec)
                        )
                    ],
                    seenDirectories: [rootIdentity],
                    lastProgressReportUptime: startedAt
                ))
                let coordinator = BoundedWorkCoordinator<TreeWorkItem>(
                    initialItems: [
                        TreeWorkItem(
                            ownerNodeID: 0,
                            path: rootPath,
                            depth: 0,
                            isRetainedNode: true,
                            retainDescendants: true
                        )
                    ]
                )

                await withTaskCancellationHandler {
                    await withTaskGroup(of: Void.self) { group in
                        for _ in 0..<maxConcurrency {
                            group.addTask {
                                while !Task.isCancelled {
                                    guard let item = await coordinator.nextItem() else {
                                        return
                                    }
                                    let outcome = Self.processTreeDirectory(
                                        item: item,
                                        rootDev: rootDev,
                                        maxDirectFiles: maxDirectFiles,
                                        maxLargeFiles: maxLargeFiles,
                                        maxRetainedDepth: maxRetainedDepth,
                                        maxRetainedDirectoryNodes: maxRetainedDirectoryNodes,
                                        maxRetainedFileNodes: maxRetainedFileNodes,
                                        largeFileThreshold: largeFileThreshold,
                                        oldFileThreshold: oldFileThreshold,
                                        oldFileAge: oldFileAge,
                                        now: now,
                                        treeState: treeState
                                    )
                                    if let progressEvent = outcome.progress {
                                        continuation.yield(.progress(progressEvent))
                                    }
                                    await coordinator.completeItem(discovered: outcome.children)
                                }
                            }
                        }
                    }
                } onCancel: {
                    Task { await coordinator.cancelAll() }
                }

                if Task.isCancelled {
                    continuation.finish(throwing: CancellationError())
                    return
                }

                // Move traversal state out of the lock and release dedup sets before materializing the tree.
                var (extractedNodes, sortedLarge, totalItems, totalInaccessible, totalSkippedDataless) = treeState.withLock {
                    st -> ([MutableTreeNode], [FastLargeFileEntry], Int, Int, Int) in
                    var movedNodes: [MutableTreeNode] = []
                    swap(&movedNodes, &st.nodes)
                    var movedLarge: [FastLargeFileEntry] = []
                    swap(&movedLarge, &st.largeFiles)
                    st.seenDirectories.removeAll(keepingCapacity: false)
                    st.seenHardLinks.removeAll(keepingCapacity: false)
                    return (
                        movedNodes,
                        movedLarge,
                        st.totalItems,
                        st.totalInaccessible,
                        st.totalSkippedDataless
                    )
                }

                guard let rootNode = Self.materializeTree(nodes: &extractedNodes) else {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                extractedNodes.removeAll(keepingCapacity: false)

                Self.trimLargeFiles(&sortedLarge, limit: maxLargeFiles)
                let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
                let finalResult = FastTreeScanResult(
                    rootNode: rootNode,
                    largeFiles: sortedLarge,
                    scannedItems: totalItems,
                    inaccessibleDirectoryCount: totalInaccessible,
                    skippedDatalessCount: totalSkippedDataless,
                    duration: elapsed
                )

                continuation.yield(.completed(finalResult))
                continuation.finish()
            }

            continuation.onTermination = { @Sendable _ in
                worker.cancel()
            }
        }
    }

    // MARK: - Per-Directory Worker Steps

    /// Processes a single directory during `measureDirectoryBytes`, returning undiscovered child subdirectories.
    private static func processMeasureDirectory(
        at dirPath: String,
        rootDev: dev_t,
        excludingSubpathPredicate: (@Sendable (URL, String) -> Bool)?,
        state: OSAllocatedUnfairLock<MeasureAccumulator>
    ) -> [String] {
        switch readDirectoryEntries(at: dirPath, expectedDeviceID: rootDev) {
        case .failed(let code):
            if code == EACCES || code == EPERM {
                state.withLock { $0.inaccessibleDirectoryCount += 1 }
            }
            return []
        case .entries(let entries, let inaccessibleEntryCount):
            var localAllocated: UInt64 = 0
            var localLogical: UInt64 = 0
            var localItems = 0
            var localFiles = 0
            var localDataless = 0
            var localLatestMod: Date?
            var childDirs: [String] = []

            for entry in entries {
                if Task.isCancelled { break }
                let childPath = joinPath(dirPath, entry.name)
                if let predicate = excludingSubpathPredicate,
                   predicate(URL(fileURLWithPath: childPath), entry.name) {
                    continue
                }
                if let mod = entry.modifiedAt {
                    localLatestMod = localLatestMod.map { max($0, mod) } ?? mod
                }

                switch entry.objType {
                case vtypeRegular:
                    localItems += 1
                    localFiles += 1
                    if entry.isDataless {
                        localDataless += 1
                        continue
                    }
                    if entry.linkCount > 1 {
                        let fileID = DiskFileIdentity(deviceID: entry.deviceID, inode: entry.inode)
                        guard state.withLock({ $0.seenHardLinks.insert(fileID).inserted }) else { continue }
                    }
                    localAllocated = saturatingAdd(localAllocated, entry.allocatedBytes)
                    localLogical = saturatingAdd(localLogical, entry.logicalBytes)

                case vtypeDirectory:
                    localItems += 1
                    guard !entry.isMountPoint,
                          entry.rawDeviceID == rootDev,
                          !skippedAbsolutePaths.contains(childPath) else {
                        continue
                    }
                    let dirID = DiskFileIdentity(deviceID: entry.deviceID, inode: entry.inode)
                    if state.withLock({ $0.seenDirectories.insert(dirID).inserted }) {
                        childDirs.append(childPath)
                    }

                default:
                    localItems += 1
                }
            }

            let cAllocated = localAllocated
            let cLogical = localLogical
            let cItems = localItems
            let cFiles = localFiles
            let cDataless = localDataless
            let cLatestMod = localLatestMod
            state.withLock { acc in
                acc.allocatedBytes = saturatingAdd(acc.allocatedBytes, cAllocated)
                acc.logicalBytes = saturatingAdd(acc.logicalBytes, cLogical)
                acc.itemCount += cItems
                acc.fileCount += cFiles
                acc.inaccessibleDirectoryCount += inaccessibleEntryCount
                acc.skippedDatalessCount += cDataless
                if let cLatestMod {
                    acc.latestModifiedAt = acc.latestModifiedAt.map { max($0, cLatestMod) } ?? cLatestMod
                }
            }
            return childDirs
        }
    }

    /// Processes a single directory during `scanTree`, returning discovered child work and an optional throttled progress snapshot.
    ///
    /// When `item.isRetainedNode` is `false` or `item.retainDescendants` is `false`, entries are rolled up into
    /// `item.ownerNodeID` without allocating child tree nodes, keeping peak memory strictly bounded while
    /// preserving exact byte/item totals and large-file discovery.
    private static func processTreeDirectory(
        item: TreeWorkItem,
        rootDev: dev_t,
        maxDirectFiles: Int,
        maxLargeFiles: Int,
        maxRetainedDepth: Int,
        maxRetainedDirectoryNodes: Int,
        maxRetainedFileNodes: Int,
        largeFileThreshold: UInt64,
        oldFileThreshold: UInt64,
        oldFileAge: TimeInterval,
        now: Date,
        treeState: OSAllocatedUnfairLock<TreeScanState>
    ) -> (children: [TreeWorkItem], progress: FastTreeScanProgress?) {
        switch readDirectoryEntries(at: item.path, expectedDeviceID: rootDev) {
        case .failed(let code):
            if code == EACCES || code == EPERM {
                treeState.withLock { st in
                    st.nodes[item.ownerNodeID].inaccessibleDirectoryCount += 1
                    st.totalInaccessible += 1
                }
            }
            return ([], nil)
        case .entries(let entries, let inaccessibleEntryCount):
            var directAllocated: UInt64 = 0
            var directLogical: UInt64 = 0
            var directItemCount = 0
            var localDataless = 0
            var directFiles: [SpaceTreeNode] = []
            var directFilesMinKeptBytes: UInt64 = 0
            var directFilesTruncated = false
            var localLargeFiles: [FastLargeFileEntry] = []
            var discoveredDirs: [(path: String, name: String, modDate: Date?, dirID: DiskFileIdentity)] = []

            // Snapshot current global large-file floor and whether direct file retention is still within budget.
            let (largeFilesFloor, canRetainDirectFiles) = treeState.withLock { st -> (UInt64, Bool) in
                let allowFiles = item.isRetainedNode
                    && item.retainDescendants
                    && (item.depth <= 1 || st.retainedFileNodeCount < maxRetainedFileNodes)
                return (st.largeFilesMinKeptBytes, allowFiles)
            }
            var sawUnretainedRegularFile = false

            for entry in entries {
                if Task.isCancelled { break }
                let childPath = joinPath(item.path, entry.name)

                switch entry.objType {
                case vtypeRegular:
                    if entry.isDataless {
                        directItemCount += 1
                        localDataless += 1
                        continue
                    }
                    if entry.linkCount > 1 {
                        let fileID = DiskFileIdentity(deviceID: entry.deviceID, inode: entry.inode)
                        guard treeState.withLock({ $0.seenHardLinks.insert(fileID).inserted }) else { continue }
                    }
                    directItemCount += 1
                    directAllocated = saturatingAdd(directAllocated, entry.allocatedBytes)
                    directLogical = saturatingAdd(directLogical, entry.logicalBytes)

                    if canRetainDirectFiles {
                        if directFiles.count < maxDirectFiles || entry.allocatedBytes >= directFilesMinKeptBytes {
                            directFiles.append(SpaceTreeNode(
                                id: childPath,
                                name: entry.name,
                                isDirectory: false,
                                allocatedBytes: entry.allocatedBytes,
                                logicalBytes: entry.logicalBytes,
                                itemCount: 1,
                                modifiedAt: entry.modifiedAt,
                                children: [],
                                inaccessibleDirectoryCount: 0
                            ))
                            if directFiles.count >= maxDirectFiles * 2 {
                                Self.trimDirectFiles(&directFiles, limit: maxDirectFiles)
                                directFilesMinKeptBytes = directFiles.last?.allocatedBytes ?? 0
                                directFilesTruncated = true
                            }
                        } else {
                            directFilesTruncated = true
                        }
                    } else if item.isRetainedNode {
                        sawUnretainedRegularFile = true
                    }

                    let modDate = entry.modifiedAt ?? now
                    let age = max(0, now.timeIntervalSince(modDate))
                    let isLarge = entry.allocatedBytes >= largeFileThreshold
                    let isOldLarge = !isLarge && entry.allocatedBytes >= oldFileThreshold && age >= oldFileAge
                    if (isLarge || isOldLarge) && entry.allocatedBytes >= largeFilesFloor {
                        localLargeFiles.append(FastLargeFileEntry(
                            id: childPath,
                            url: URL(fileURLWithPath: childPath, isDirectory: false),
                            name: entry.name,
                            parentPath: item.path,
                            allocatedBytes: entry.allocatedBytes,
                            logicalBytes: entry.logicalBytes,
                            modifiedAt: modDate,
                            isOldAndLarge: isOldLarge
                        ))
                    }

                case vtypeDirectory:
                    directItemCount += 1
                    guard !entry.isMountPoint,
                          entry.rawDeviceID == rootDev,
                          !skippedAbsolutePaths.contains(childPath) else {
                        continue
                    }
                    discoveredDirs.append((
                        path: childPath,
                        name: entry.name,
                        modDate: entry.modifiedAt,
                        dirID: DiskFileIdentity(deviceID: entry.deviceID, inode: entry.inode)
                    ))

                default:
                    directItemCount += 1
                }
            }

            if directFiles.count > maxDirectFiles {
                Self.trimDirectFiles(&directFiles, limit: maxDirectFiles)
                directFilesTruncated = true
            }

            let cAllocated = directAllocated
            let cLogical = directLogical
            let cItems = directItemCount
            let cFiles = directFiles
            let cFilesTruncated = directFilesTruncated
            let cSawUnretainedFile = sawUnretainedRegularFile
            let cDataless = localDataless
            let cLargeFiles = localLargeFiles
            let cDirs = discoveredDirs

            return treeState.withLock { st in
                st.nodes[item.ownerNodeID].directAllocatedBytes = saturatingAdd(
                    st.nodes[item.ownerNodeID].directAllocatedBytes,
                    cAllocated
                )
                st.nodes[item.ownerNodeID].directLogicalBytes = saturatingAdd(
                    st.nodes[item.ownerNodeID].directLogicalBytes,
                    cLogical
                )
                st.nodes[item.ownerNodeID].directItemCount += cItems
                st.nodes[item.ownerNodeID].inaccessibleDirectoryCount += inaccessibleEntryCount

                if item.isRetainedNode {
                    if !cFiles.isEmpty {
                        st.nodes[item.ownerNodeID].directFiles = cFiles
                        st.retainedFileNodeCount += cFiles.count
                    }
                    if cSawUnretainedFile || (cFilesTruncated && !item.retainDescendants) {
                        st.nodes[item.ownerNodeID].hasUnloadedChildren = true
                    }
                }

                st.totalItems += cItems
                st.totalAllocatedBytes = saturatingAdd(st.totalAllocatedBytes, cAllocated)
                st.totalInaccessible += inaccessibleEntryCount
                st.totalSkippedDataless += cDataless

                if !cLargeFiles.isEmpty {
                    for candidate in cLargeFiles {
                        if st.largeFiles.count < maxLargeFiles || candidate.allocatedBytes >= st.largeFilesMinKeptBytes {
                            st.largeFiles.append(candidate)
                        }
                    }
                    if st.largeFiles.count >= maxLargeFiles * 2 {
                        Self.trimLargeFiles(&st.largeFiles, limit: maxLargeFiles)
                        st.largeFilesMinKeptBytes = st.largeFiles.last?.allocatedBytes ?? 0
                    }
                }

                var nextWork: [TreeWorkItem] = []
                for dir in cDirs where st.seenDirectories.insert(dir.dirID).inserted {
                    let nextDepth = item.depth + 1
                    let shouldRetainChildNode = item.isRetainedNode
                        && item.retainDescendants
                        && nextDepth <= maxRetainedDepth
                        && st.nodes.count < maxRetainedDirectoryNodes

                    if shouldRetainChildNode {
                        let nextID = st.nodes.count
                        let isPackage = Self.isOpaquePackageName(dir.name)
                        st.nodes.append(MutableTreeNode(
                            id: nextID,
                            path: dir.path,
                            name: dir.name,
                            depth: nextDepth,
                            modifiedAt: dir.modDate
                        ))
                        st.nodes[item.ownerNodeID].childDirectoryIDs.append(nextID)
                        nextWork.append(TreeWorkItem(
                            ownerNodeID: nextID,
                            path: dir.path,
                            depth: nextDepth,
                            isRetainedNode: true,
                            retainDescendants: !isPackage
                        ))
                    } else {
                        st.nodes[item.ownerNodeID].hasUnloadedChildren = true
                        nextWork.append(TreeWorkItem(
                            ownerNodeID: item.ownerNodeID,
                            path: dir.path,
                            depth: nextDepth,
                            isRetainedNode: false,
                            retainDescendants: false
                        ))
                    }
                }

                let uptime = ProcessInfo.processInfo.systemUptime
                guard uptime - st.lastProgressReportUptime >= 0.12 else {
                    return (nextWork, nil)
                }
                st.lastProgressReportUptime = uptime
                return (
                    nextWork,
                    FastTreeScanProgress(
                        scannedItems: st.totalItems,
                        scannedBytes: st.totalAllocatedBytes,
                        inaccessibleDirectoryCount: st.totalInaccessible,
                        currentPath: item.path
                    )
                )
            }
        }
    }

    // MARK: - Low-Level `getattrlistbulk(2)` Reader

    /// Opens a directory with `O_NOFOLLOW`, validates same-device membership, and decodes all entries via `getattrlistbulk(2)`.
    private static func readDirectoryEntries(
        at path: String,
        expectedDeviceID: dev_t
    ) -> BulkReadResult {
        var openErrno: Int32 = 0
        let fd = path.withCString { cPath -> Int32 in
            let descriptor = Darwin.open(cPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0 {
                openErrno = errno
            }
            return descriptor
        }
        guard fd >= 0 else {
            return .failed(openErrno)
        }
        defer { Darwin.close(fd) }

        var dirStat = stat()
        guard Darwin.fstat(fd, &dirStat) == 0 else {
            return .failed(errno)
        }
        guard dirStat.st_dev == expectedDeviceID else {
            // Crossed onto a mounted volume (e.g., external drive or DMG); stop without recursing.
            return .entries([], inaccessibleEntryCount: 0)
        }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        var commonAttr: UInt32 = 0
        commonAttr |= UInt32(ATTR_CMN_RETURNED_ATTRS)
        commonAttr |= UInt32(ATTR_CMN_ERROR)
        commonAttr |= UInt32(ATTR_CMN_NAME)
        commonAttr |= UInt32(ATTR_CMN_DEVID)
        commonAttr |= UInt32(ATTR_CMN_OBJTYPE)
        commonAttr |= UInt32(ATTR_CMN_OBJID)
        commonAttr |= UInt32(ATTR_CMN_MODTIME)
        commonAttr |= UInt32(ATTR_CMN_FLAGS)
        commonAttr |= UInt32(ATTR_CMN_FILEID)
        attrList.commonattr = commonAttr
        attrList.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS)
        var fileAttr: UInt32 = 0
        fileAttr |= UInt32(ATTR_FILE_LINKCOUNT)
        fileAttr |= UInt32(ATTR_FILE_ALLOCSIZE)
        fileAttr |= UInt32(ATTR_FILE_DATALENGTH)
        attrList.fileattr = fileAttr

        let buffer = UnsafeMutableRawBufferPointer.allocate(
            byteCount: bulkBufferSize,
            alignment: 8
        )
        defer { buffer.deallocate() }
        guard let baseAddress = buffer.baseAddress else {
            return .failed(ENOMEM)
        }

        var results: [BulkEntry] = []
        var inaccessibleEntryCount = 0
        while true {
            let count = Darwin.getattrlistbulk(fd, &attrList, baseAddress, bulkBufferSize, 0)
            if count == 0 {
                break
            }
            if count < 0 {
                let err = errno
                if err == EINTR {
                    continue
                }
                return .failed(err)
            }

            var entryOffset = 0
            for _ in 0..<Int(count) {
                guard entryOffset + MemoryLayout<UInt32>.size <= bulkBufferSize else {
                    break
                }
                let entryLength = Int(
                    baseAddress.loadUnaligned(fromByteOffset: entryOffset, as: UInt32.self)
                )
                guard entryLength >= MemoryLayout<UInt32>.size,
                      entryOffset + entryLength <= bulkBufferSize else {
                    break
                }
                switch decodeBulkEntry(
                    baseAddress: baseAddress,
                    entryOffset: entryOffset,
                    entryLength: entryLength,
                    fallbackDeviceID: expectedDeviceID
                ) {
                case .entry(let parsed):
                    results.append(parsed)
                case .inaccessible:
                    inaccessibleEntryCount += 1
                case .skip:
                    break
                }
                entryOffset += entryLength
            }
        }
        return .entries(results, inaccessibleEntryCount: inaccessibleEntryCount)
    }

    /// Decodes a single 4-byte-aligned attribute entry from a `getattrlistbulk(2)` return buffer.
    private static func decodeBulkEntry(
        baseAddress: UnsafeMutableRawPointer,
        entryOffset: Int,
        entryLength: Int,
        fallbackDeviceID: dev_t
    ) -> DecodedBulkEntry {
        let entryEnd = entryOffset + entryLength
        var cursor = entryOffset + MemoryLayout<UInt32>.size

        func read<T>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard cursor + size <= entryEnd else { return nil }
            let value = baseAddress.loadUnaligned(fromByteOffset: cursor, as: T.self)
            cursor += size
            return value
        }

        // 1. ATTR_CMN_RETURNED_ATTRS is always first after the leading uint32 length.
        guard let returned = read(attribute_set_t.self) else { return .skip }

        // 2. ATTR_CMN_ERROR immediately follows ATTR_CMN_RETURNED_ATTRS when returned.
        if (returned.commonattr & UInt32(ATTR_CMN_ERROR)) != 0 {
            guard let entryError = read(UInt32.self) else {
                return .skip
            }
            if entryError != 0 {
                if entryError == UInt32(EACCES) || entryError == UInt32(EPERM) {
                    return .inaccessible
                }
                return .skip
            }
        }

        // 3. Common attributes in ascending bit order.
        var name = ""
        if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
            let refOffset = cursor
            guard let nameRef = read(attrreference_t.self) else { return .skip }
            let stringStart = refOffset + Int(nameRef.attr_dataoffset)
            let stringLength = Int(nameRef.attr_length)
            guard stringStart >= entryOffset,
                  stringLength > 0,
                  stringStart + stringLength <= entryEnd else {
                return .skip
            }
            let rawBytes = UnsafeRawBufferPointer(
                start: baseAddress.advanced(by: stringStart),
                count: stringLength
            )
            // Strip trailing NUL bytes emitted by Darwin C strings.
            var trimmedLength = stringLength
            while trimmedLength > 0 && rawBytes[trimmedLength - 1] == 0 {
                trimmedLength -= 1
            }
            name = String(decoding: rawBytes.prefix(trimmedLength), as: UTF8.self)
        }
        guard !name.isEmpty, name != ".", name != ".." else {
            return .skip
        }

        var rawDev = fallbackDeviceID
        if (returned.commonattr & UInt32(ATTR_CMN_DEVID)) != 0 {
            guard let value = read(dev_t.self) else { return .skip }
            rawDev = value
        }

        var objType: UInt32 = 0
        if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
            guard let value = read(fsobj_type_t.self) else { return .skip }
            objType = value
        }

        var fallbackObjInode: UInt64 = 0
        if (returned.commonattr & UInt32(ATTR_CMN_OBJID)) != 0 {
            guard let objID = read(fsobj_id_t.self) else { return .skip }
            fallbackObjInode = UInt64(objID.fid_objno)
        }

        var modifiedAt: Date?
        if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
            guard let ts = read(timespec.self) else { return .skip }
            modifiedAt = date(from: ts)
        }

        var flags: UInt32 = 0
        if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
            guard let value = read(UInt32.self) else { return .skip }
            flags = value
        }

        var inode = fallbackObjInode
        if (returned.commonattr & UInt32(ATTR_CMN_FILEID)) != 0 {
            guard let fileID = read(UInt64.self) else { return .skip }
            inode = fileID
        }

        // 4. Directory attributes in ascending bit order.
        var isMountPoint = false
        if (returned.dirattr & UInt32(ATTR_DIR_MOUNTSTATUS)) != 0 {
            guard let status = read(UInt32.self) else { return .skip }
            isMountPoint = (status & mountStatusBoundaryMask) != 0
        }

        // 5. File attributes in ascending bit order.
        var linkCount: UInt32 = 1
        if (returned.fileattr & UInt32(ATTR_FILE_LINKCOUNT)) != 0 {
            guard let value = read(UInt32.self) else { return .skip }
            linkCount = value
        }

        var allocatedBytes: UInt64 = 0
        if (returned.fileattr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0 {
            guard let value = read(off_t.self) else { return .skip }
            allocatedBytes = value > 0 ? UInt64(value) : 0
        }

        var logicalBytes: UInt64 = 0
        if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
            guard let value = read(off_t.self) else { return .skip }
            logicalBytes = value > 0 ? UInt64(value) : 0
        }

        let isDataless = (flags & flagDataless) != 0
        if isDataless {
            allocatedBytes = 0
            logicalBytes = 0
        }

        return .entry(BulkEntry(
            name: name,
            deviceID: UInt64(truncatingIfNeeded: rawDev),
            rawDeviceID: rawDev,
            objType: objType,
            inode: inode,
            modifiedAt: modifiedAt,
            isDataless: isDataless,
            isMountPoint: isMountPoint,
            linkCount: linkCount,
            allocatedBytes: allocatedBytes,
            logicalBytes: logicalBytes
        ))
    }

    // MARK: - Bottom-Up Tree Materialization & Helpers

    /// Sorts and trims a directory's direct file list in place to at most `limit` largest entries.
    private static func trimDirectFiles(_ files: inout [SpaceTreeNode], limit: Int) {
        files.sort {
            if $0.allocatedBytes != $1.allocatedBytes {
                return $0.allocatedBytes > $1.allocatedBytes
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if files.count > limit {
            files.removeSubrange(limit...)
        }
    }

    /// Sorts and trims discovered large/old file candidates in place to at most `limit` largest entries.
    private static func trimLargeFiles(_ files: inout [FastLargeFileEntry], limit: Int) {
        files.sort {
            if $0.allocatedBytes != $1.allocatedBytes {
                return $0.allocatedBytes > $1.allocatedBytes
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if files.count > limit {
            files.removeSubrange(limit...)
        }
    }

    /// Rolls up recursive allocated bytes, logical bytes, item counts, and inaccessible counts bottom-up,
    /// consuming `nodes` destructively to avoid copy-on-write duplication and honoring task cancellation.
    private static func materializeTree(nodes: inout [MutableTreeNode]) -> SpaceTreeNode? {
        guard !nodes.isEmpty else { return nil }
        var built = Array<SpaceTreeNode?>(repeating: nil, count: nodes.count)
        let indicesByDepthDescending = nodes.indices.sorted { nodes[$0].depth > nodes[$1].depth }

        for (step, idx) in indicesByDepthDescending.enumerated() {
            if step & 0xFF == 0, Task.isCancelled {
                return nil
            }
            var totalAllocated = nodes[idx].directAllocatedBytes
            var totalLogical = nodes[idx].directLogicalBytes
            var totalItems = nodes[idx].directItemCount
            var totalInaccessible = nodes[idx].inaccessibleDirectoryCount
            let path = nodes[idx].path
            let name = nodes[idx].name
            let modifiedAt = nodes[idx].modifiedAt
            let hasUnloadedChildren = nodes[idx].hasUnloadedChildren

            var children: [SpaceTreeNode] = []
            swap(&children, &nodes[idx].directFiles)
            var childIDs: [Int] = []
            swap(&childIDs, &nodes[idx].childDirectoryIDs)
            children.reserveCapacity(children.count + childIDs.count)

            for childID in childIDs {
                guard let childNode = built[childID] else { continue }
                built[childID] = nil
                totalAllocated = saturatingAdd(totalAllocated, childNode.allocatedBytes)
                totalLogical = saturatingAdd(totalLogical, childNode.logicalBytes)
                totalItems += childNode.itemCount
                totalInaccessible += childNode.inaccessibleDirectoryCount
                children.append(childNode)
            }

            children.sort {
                if $0.allocatedBytes != $1.allocatedBytes {
                    return $0.allocatedBytes > $1.allocatedBytes
                }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }

            built[idx] = SpaceTreeNode(
                id: path,
                name: name,
                isDirectory: true,
                allocatedBytes: totalAllocated,
                logicalBytes: totalLogical,
                itemCount: totalItems,
                modifiedAt: modifiedAt,
                children: children,
                inaccessibleDirectoryCount: totalInaccessible,
                hasUnloadedChildren: hasUnloadedChildren
            )
        }

        return built[0]
    }

    private static func date(from ts: timespec) -> Date {
        Date(
            timeIntervalSince1970: TimeInterval(ts.tv_sec)
                + TimeInterval(ts.tv_nsec) / 1_000_000_000
        )
    }

    private static func joinPath(_ parent: String, _ name: String) -> String {
        if parent == "/" {
            return "/" + name
        }
        return parent + "/" + name
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }
}

// MARK: - Internal Concurrency & Accumulator Types

private struct MeasureAccumulator: Sendable {
    var seenHardLinks = Set<DiskFileIdentity>()
    var seenDirectories: Set<DiskFileIdentity>
    var allocatedBytes: UInt64 = 0
    var logicalBytes: UInt64 = 0
    var itemCount = 0
    var fileCount = 0
    var latestModifiedAt: Date?
    var inaccessibleDirectoryCount = 0
    var skippedDatalessCount = 0
}

private struct TreeWorkItem: Sendable {
    let ownerNodeID: Int
    let path: String
    let depth: Int
    let isRetainedNode: Bool
    let retainDescendants: Bool
}

private struct MutableTreeNode: Sendable {
    let id: Int
    let path: String
    let name: String
    let depth: Int
    let modifiedAt: Date?
    var directAllocatedBytes: UInt64 = 0
    var directLogicalBytes: UInt64 = 0
    var directItemCount: Int = 0
    var inaccessibleDirectoryCount: Int = 0
    var hasUnloadedChildren: Bool = false
    var childDirectoryIDs: [Int] = []
    var directFiles: [SpaceTreeNode] = []
}

private struct TreeScanState: Sendable {
    var nodes: [MutableTreeNode]
    var seenDirectories: Set<DiskFileIdentity>
    var seenHardLinks = Set<DiskFileIdentity>()
    var largeFiles: [FastLargeFileEntry] = []
    var largeFilesMinKeptBytes: UInt64 = 0
    var retainedFileNodeCount = 0
    var totalItems = 0
    var totalAllocatedBytes: UInt64 = 0
    var totalInaccessible = 0
    var totalSkippedDataless = 0
    var lastProgressReportUptime: TimeInterval
}

/// Cooperative lock-free-blocking work coordinator bounding active directory scans across workers.
private actor BoundedWorkCoordinator<Item: Sendable> {
    private var pending: [Item]
    private var activeCount = 0
    private var cancelled = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Item?, Never>)] = []

    init(initialItems: [Item]) {
        self.pending = initialItems
    }

    /// Returns the next pending work item, suspends while peers may still enqueue children, or returns `nil` when done.
    func nextItem() async -> Item? {
        if cancelled || Task.isCancelled {
            return nil
        }
        if let item = pending.popLast() {
            activeCount += 1
            return item
        }
        if activeCount == 0 {
            finishAllWaiters()
            return nil
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if cancelled || Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if let item = pending.popLast() {
                    activeCount += 1
                    continuation.resume(returning: item)
                } else if activeCount == 0 {
                    continuation.resume(returning: nil)
                } else {
                    waiters.append((id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    /// Marks one active item complete, enqueues discovered child work, and wakes suspended workers.
    func completeItem(discovered: [Item]) {
        activeCount = max(0, activeCount - 1)
        guard !cancelled else {
            finishAllWaiters()
            return
        }
        if !discovered.isEmpty {
            pending.append(contentsOf: discovered)
        }
        while !waiters.isEmpty, let item = pending.popLast() {
            let waiter = waiters.removeFirst()
            activeCount += 1
            waiter.continuation.resume(returning: item)
        }
        if pending.isEmpty && activeCount == 0 {
            finishAllWaiters()
        }
    }

    /// Cancels all queued work and immediately wakes every waiting worker with `nil`.
    func cancelAll() {
        cancelled = true
        pending.removeAll()
        finishAllWaiters()
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: nil)
    }

    private func finishAllWaiters() {
        let remaining = waiters
        waiters.removeAll()
        for waiter in remaining {
            waiter.continuation.resume(returning: nil)
        }
    }
}
