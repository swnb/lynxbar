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
struct SpaceTreeNode: Identifiable, Sendable, Equatable {
    let id: String
    let url: URL
    let name: String
    let isDirectory: Bool
    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    let itemCount: Int
    let modifiedAt: Date?
    let children: [SpaceTreeNode]
    let inaccessibleDirectoryCount: Int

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

    /// Initializes a scanner with bounded descriptor concurrency and memory caps.
    init(
        maxConcurrency: Int = 6,
        maxDirectFilesPerDirectory: Int = 200,
        maxLargeFileResults: Int = 500
    ) {
        self.maxConcurrency = max(1, min(16, maxConcurrency))
        self.maxDirectFilesPerDirectory = max(10, maxDirectFilesPerDirectory)
        self.maxLargeFileResults = max(20, maxLargeFileResults)
    }

    // MARK: - Darwin Constants & Bulk Entry Model

    private static let vtypeRegular: UInt32 = 1 // VREG
    private static let vtypeDirectory: UInt32 = 2 // VDIR
    private static let vtypeSymlink: UInt32 = 5 // VLNK
    private static let flagDataless: UInt32 = UInt32(SF_DATALESS)
    private static let mountStatusMountPoint: UInt32 = UInt32(DIR_MNTSTATUS_MNTPOINT)
    private static let bulkBufferSize = 65_536

    /// Synthetic/mount container paths skipped when scanning `/` so APFS Data volumes and external mounts are never double-counted.
    private static let skippedAbsolutePaths: Set<String> = [
        "/Volumes",
        "/System/Volumes",
        "/dev",
        "/net",
        "/home",
    ]

    private enum BulkReadResult {
        case entries([BulkEntry])
        case failed(Int32)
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
        let statResult = standardized.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &rootStat)
        }
        guard statResult == 0 else {
            let err = errno
            if err == EACCES || err == EPERM {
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
                            let readResult = Self.readDirectoryEntries(
                                at: dirPath,
                                expectedDeviceID: rootDev
                            )
                            var childDirs: [String] = []
                            switch readResult {
                            case .failed(let code):
                                if code == EACCES || code == EPERM {
                                    state.withLock { $0.inaccessibleDirectoryCount += 1 }
                                }
                            case .entries(let entries):
                                var localAllocated: UInt64 = 0
                                var localLogical: UInt64 = 0
                                var localItems = 0
                                var localFiles = 0
                                var localDataless = 0
                                var localLatestMod: Date?

                                for entry in entries {
                                    if Task.isCancelled { break }
                                    let childPath = Self.joinPath(dirPath, entry.name)
                                    if let predicate = excludingSubpathPredicate,
                                       predicate(URL(fileURLWithPath: childPath), entry.name) {
                                        continue
                                    }
                                    if let mod = entry.modifiedAt {
                                        if let current = localLatestMod {
                                            if mod > current { localLatestMod = mod }
                                        } else {
                                            localLatestMod = mod
                                        }
                                    }

                                    switch entry.objType {
                                    case Self.vtypeRegular:
                                        localItems += 1
                                        localFiles += 1
                                        if entry.isDataless {
                                            localDataless += 1
                                            continue
                                        }
                                        if entry.linkCount > 1 {
                                            let fileID = DiskFileIdentity(
                                                deviceID: entry.deviceID,
                                                inode: entry.inode
                                            )
                                            let firstSeen = state.withLock {
                                                $0.seenHardLinks.insert(fileID).inserted
                                            }
                                            guard firstSeen else { continue }
                                        }
                                        localAllocated = Self.saturatingAdd(localAllocated, entry.allocatedBytes)
                                        localLogical = Self.saturatingAdd(localLogical, entry.logicalBytes)

                                    case Self.vtypeDirectory:
                                        localItems += 1
                                        if entry.isMountPoint
                                            || entry.rawDeviceID != rootDev
                                            || Self.skippedAbsolutePaths.contains(childPath) {
                                            continue
                                        }
                                        let dirID = DiskFileIdentity(
                                            deviceID: entry.deviceID,
                                            inode: entry.inode
                                        )
                                        let firstSeen = state.withLock {
                                            $0.seenDirectories.insert(dirID).inserted
                                        }
                                        if firstSeen {
                                            childDirs.append(childPath)
                                        }

                                    case Self.vtypeSymlink:
                                        localItems += 1

                                    default:
                                        localItems += 1
                                    }
                                }

                                let commitAllocated = localAllocated
                                let commitLogical = localLogical
                                let commitItems = localItems
                                let commitFiles = localFiles
                                let commitDataless = localDataless
                                let commitLatestMod = localLatestMod
                                state.withLock { acc in
                                    acc.allocatedBytes = Self.saturatingAdd(acc.allocatedBytes, commitAllocated)
                                    acc.logicalBytes = Self.saturatingAdd(acc.logicalBytes, commitLogical)
                                    acc.itemCount += commitItems
                                    acc.fileCount += commitFiles
                                    acc.skippedDatalessCount += commitDataless
                                    if let commitLatestMod {
                                        if let existing = acc.latestModifiedAt {
                                            if commitLatestMod > existing { acc.latestModifiedAt = commitLatestMod }
                                        } else {
                                            acc.latestModifiedAt = commitLatestMod
                                        }
                                    }
                                }
                            }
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

    /// Streams incremental progress and builds a drillable `SpaceTreeNode` tree plus large/old files for `Analyze`.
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

        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(32)) { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                let startedAt = ProcessInfo.processInfo.systemUptime
                let standardized = url.standardizedFileURL
                var rootStat = stat()
                let statCode = standardized.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else { return -1 }
                    return Darwin.lstat(path, &rootStat)
                }
                guard statCode == 0 else {
                    let err = errno
                    if err == EACCES || err == EPERM {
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
                    initialItems: [TreeWorkItem(nodeID: 0, path: rootPath, depth: 0)]
                )

                await withTaskCancellationHandler {
                    await withTaskGroup(of: Void.self) { group in
                        for _ in 0..<maxConcurrency {
                            group.addTask {
                                while !Task.isCancelled {
                                    guard let item = await coordinator.nextItem() else {
                                        return
                                    }
                                    let readResult = Self.readDirectoryEntries(
                                        at: item.path,
                                        expectedDeviceID: rootDev
                                    )
                                    var childWork: [TreeWorkItem] = []

                                    switch readResult {
                                    case .failed(let code):
                                        if code == EACCES || code == EPERM {
                                            treeState.withLock { st in
                                                st.nodes[item.nodeID].inaccessibleDirectoryCount += 1
                                                st.totalInaccessible += 1
                                            }
                                        }
                                    case .entries(let entries):
                                        var directAllocated: UInt64 = 0
                                        var directLogical: UInt64 = 0
                                        var directItemCount = 0
                                        var localDataless = 0
                                        var directFiles: [SpaceTreeNode] = []
                                        var localLargeFiles: [FastLargeFileEntry] = []
                                        var discoveredDirs: [(path: String, name: String, modDate: Date?, dirID: DiskFileIdentity)] = []

                                        for entry in entries {
                                            if Task.isCancelled { break }
                                            let childPath = Self.joinPath(item.path, entry.name)
                                            let childURL = URL(fileURLWithPath: childPath, isDirectory: entry.objType == Self.vtypeDirectory)

                                            switch entry.objType {
                                            case Self.vtypeRegular:
                                                directItemCount += 1
                                                if entry.isDataless {
                                                    localDataless += 1
                                                    continue
                                                }
                                                if entry.linkCount > 1 {
                                                    let fileID = DiskFileIdentity(
                                                        deviceID: entry.deviceID,
                                                        inode: entry.inode
                                                    )
                                                    let inserted = treeState.withLock {
                                                        $0.seenHardLinks.insert(fileID).inserted
                                                    }
                                                    guard inserted else { continue }
                                                }

                                                directAllocated = Self.saturatingAdd(directAllocated, entry.allocatedBytes)
                                                directLogical = Self.saturatingAdd(directLogical, entry.logicalBytes)

                                                if entry.allocatedBytes > 0 || directFiles.count < maxDirectFiles {
                                                    directFiles.append(SpaceTreeNode(
                                                        id: childPath,
                                                        url: childURL,
                                                        name: entry.name,
                                                        isDirectory: false,
                                                        allocatedBytes: entry.allocatedBytes,
                                                        logicalBytes: entry.logicalBytes,
                                                        itemCount: 1,
                                                        modifiedAt: entry.modifiedAt,
                                                        children: [],
                                                        inaccessibleDirectoryCount: 0
                                                    ))
                                                }

                                                let modDate = entry.modifiedAt ?? now
                                                let age = max(0, now.timeIntervalSince(modDate))
                                                let isLarge = entry.allocatedBytes >= largeFileThreshold
                                                let isOldLarge = !isLarge
                                                    && entry.allocatedBytes >= oldFileThreshold
                                                    && age >= oldFileAge
                                                if isLarge || isOldLarge {
                                                    localLargeFiles.append(FastLargeFileEntry(
                                                        id: childPath,
                                                        url: childURL,
                                                        name: entry.name,
                                                        parentPath: item.path,
                                                        allocatedBytes: entry.allocatedBytes,
                                                        logicalBytes: entry.logicalBytes,
                                                        modifiedAt: modDate,
                                                        isOldAndLarge: isOldLarge
                                                    ))
                                                }

                                            case Self.vtypeDirectory:
                                                directItemCount += 1
                                                if entry.isMountPoint
                                                    || entry.rawDeviceID != rootDev
                                                    || Self.skippedAbsolutePaths.contains(childPath) {
                                                    continue
                                                }
                                                let dirID = DiskFileIdentity(
                                                    deviceID: entry.deviceID,
                                                    inode: entry.inode
                                                )
                                                discoveredDirs.append((
                                                    path: childPath,
                                                    name: entry.name,
                                                    modDate: entry.modifiedAt,
                                                    dirID: dirID
                                                ))

                                            default:
                                                directItemCount += 1
                                            }
                                        }

                                        if directFiles.count > maxDirectFiles {
                                            directFiles.sort {
                                                if $0.allocatedBytes != $1.allocatedBytes {
                                                    return $0.allocatedBytes > $1.allocatedBytes
                                                }
                                                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                                            }
                                            directFiles = Array(directFiles.prefix(maxDirectFiles))
                                        }

                                        let commitAllocated = directAllocated
                                        let commitLogical = directLogical
                                        let commitItemCount = directItemCount
                                        let commitFiles = directFiles
                                        let commitDataless = localDataless
                                        let commitLargeFiles = localLargeFiles
                                        let commitDirs = discoveredDirs

                                        let commitOutcome: (children: [TreeWorkItem], progress: FastTreeScanProgress?) = treeState.withLock { st in
                                            st.nodes[item.nodeID].directAllocatedBytes = Self.saturatingAdd(
                                                st.nodes[item.nodeID].directAllocatedBytes,
                                                commitAllocated
                                            )
                                            st.nodes[item.nodeID].directLogicalBytes = Self.saturatingAdd(
                                                st.nodes[item.nodeID].directLogicalBytes,
                                                commitLogical
                                            )
                                            st.nodes[item.nodeID].directItemCount += commitItemCount
                                            st.nodes[item.nodeID].directFiles = commitFiles
                                            st.totalItems += commitItemCount
                                            st.totalAllocatedBytes = Self.saturatingAdd(st.totalAllocatedBytes, commitAllocated)
                                            st.totalSkippedDataless += commitDataless
                                            if !commitLargeFiles.isEmpty {
                                                st.largeFiles.append(contentsOf: commitLargeFiles)
                                            }

                                            var nextWork: [TreeWorkItem] = []
                                            for dir in commitDirs {
                                                guard st.seenDirectories.insert(dir.dirID).inserted else {
                                                    continue
                                                }
                                                let nextID = st.nodes.count
                                                st.nodes.append(MutableTreeNode(
                                                    id: nextID,
                                                    path: dir.path,
                                                    name: dir.name,
                                                    depth: item.depth + 1,
                                                    modifiedAt: dir.modDate
                                                ))
                                                st.nodes[item.nodeID].childDirectoryIDs.append(nextID)
                                                nextWork.append(TreeWorkItem(
                                                    nodeID: nextID,
                                                    path: dir.path,
                                                    depth: item.depth + 1
                                                ))
                                            }

                                            let uptime = ProcessInfo.processInfo.systemUptime
                                            if uptime - st.lastProgressReportUptime >= 0.12 {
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
                                            return (nextWork, nil)
                                        }

                                        childWork = commitOutcome.children
                                        if let progressEvent = commitOutcome.progress {
                                            continuation.yield(.progress(progressEvent))
                                        }
                                    }

                                    await coordinator.completeItem(discovered: childWork)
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

                let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
                let finalResult = treeState.withLock { st -> FastTreeScanResult in
                    let rootNode = Self.materializeTree(nodes: st.nodes)
                    var sortedLarge = st.largeFiles
                    sortedLarge.sort {
                        if $0.allocatedBytes != $1.allocatedBytes {
                            return $0.allocatedBytes > $1.allocatedBytes
                        }
                        return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                    }
                    if sortedLarge.count > maxLargeFiles {
                        sortedLarge = Array(sortedLarge.prefix(maxLargeFiles))
                    }
                    return FastTreeScanResult(
                        rootNode: rootNode,
                        largeFiles: sortedLarge,
                        scannedItems: st.totalItems,
                        inaccessibleDirectoryCount: st.totalInaccessible,
                        skippedDatalessCount: st.totalSkippedDataless,
                        duration: elapsed
                    )
                }

                continuation.yield(.completed(finalResult))
                continuation.finish()
            }

            continuation.onTermination = { @Sendable _ in
                worker.cancel()
            }
        }
    }

    // MARK: - Low-Level `getattrlistbulk(2)` Reader

    /// Opens a directory with `O_NOFOLLOW`, validates same-device membership, and decodes all entries via `getattrlistbulk(2)`.
    private static func readDirectoryEntries(
        at path: String,
        expectedDeviceID: dev_t
    ) -> BulkReadResult {
        let fd = path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            return .failed(errno)
        }
        defer { Darwin.close(fd) }

        var dirStat = stat()
        guard Darwin.fstat(fd, &dirStat) == 0 else {
            return .failed(errno)
        }
        guard dirStat.st_dev == expectedDeviceID else {
            // Crossed onto a mounted volume (e.g., external drive or DMG); stop without recursing.
            return .entries([])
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
                if let parsed = decodeBulkEntry(
                    baseAddress: baseAddress,
                    entryOffset: entryOffset,
                    entryLength: entryLength,
                    fallbackDeviceID: expectedDeviceID
                ) {
                    results.append(parsed)
                }
                entryOffset += entryLength
            }
        }
        return .entries(results)
    }

    /// Decodes a single 4-byte-aligned attribute entry from a `getattrlistbulk(2)` return buffer.
    private static func decodeBulkEntry(
        baseAddress: UnsafeMutableRawPointer,
        entryOffset: Int,
        entryLength: Int,
        fallbackDeviceID: dev_t
    ) -> BulkEntry? {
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
        guard let returned = read(attribute_set_t.self) else { return nil }

        // 2. ATTR_CMN_ERROR immediately follows ATTR_CMN_RETURNED_ATTRS when returned.
        if (returned.commonattr & UInt32(ATTR_CMN_ERROR)) != 0 {
            guard let entryError = read(UInt32.self), entryError == 0 else {
                return nil
            }
        }

        // 3. Common attributes in ascending bit order.
        var name = ""
        if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
            let refOffset = cursor
            guard let nameRef = read(attrreference_t.self) else { return nil }
            let stringStart = refOffset + Int(nameRef.attr_dataoffset)
            let stringLength = Int(nameRef.attr_length)
            guard stringStart >= entryOffset,
                  stringLength > 0,
                  stringStart + stringLength <= entryEnd else {
                return nil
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
            return nil
        }

        var rawDev = fallbackDeviceID
        if (returned.commonattr & UInt32(ATTR_CMN_DEVID)) != 0 {
            guard let value = read(dev_t.self) else { return nil }
            rawDev = value
        }

        var objType: UInt32 = 0
        if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
            guard let value = read(fsobj_type_t.self) else { return nil }
            objType = value
        }

        var fallbackObjInode: UInt64 = 0
        if (returned.commonattr & UInt32(ATTR_CMN_OBJID)) != 0 {
            guard let objID = read(fsobj_id_t.self) else { return nil }
            fallbackObjInode = UInt64(objID.fid_objno)
        }

        var modifiedAt: Date?
        if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
            guard let ts = read(timespec.self) else { return nil }
            modifiedAt = date(from: ts)
        }

        var flags: UInt32 = 0
        if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
            guard let value = read(UInt32.self) else { return nil }
            flags = value
        }

        var inode = fallbackObjInode
        if (returned.commonattr & UInt32(ATTR_CMN_FILEID)) != 0 {
            guard let fileID = read(UInt64.self) else { return nil }
            inode = fileID
        }

        // 4. Directory attributes in ascending bit order.
        var isMountPoint = false
        if (returned.dirattr & UInt32(ATTR_DIR_MOUNTSTATUS)) != 0 {
            guard let status = read(UInt32.self) else { return nil }
            isMountPoint = (status & mountStatusMountPoint) != 0
        }

        // 5. File attributes in ascending bit order.
        var linkCount: UInt32 = 1
        if (returned.fileattr & UInt32(ATTR_FILE_LINKCOUNT)) != 0 {
            guard let value = read(UInt32.self) else { return nil }
            linkCount = value
        }

        var allocatedBytes: UInt64 = 0
        if (returned.fileattr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0 {
            guard let value = read(off_t.self) else { return nil }
            allocatedBytes = value > 0 ? UInt64(value) : 0
        }

        var logicalBytes: UInt64 = 0
        if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
            guard let value = read(off_t.self) else { return nil }
            logicalBytes = value > 0 ? UInt64(value) : 0
        }

        let isDataless = (flags & flagDataless) != 0
        if isDataless {
            allocatedBytes = 0
            logicalBytes = 0
        }

        return BulkEntry(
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
        )
    }

    // MARK: - Bottom-Up Tree Materialization & Helpers

    /// Rolls up recursive allocated bytes, logical bytes, item counts, and inaccessible counts bottom-up.
    private static func materializeTree(nodes: [MutableTreeNode]) -> SpaceTreeNode {
        var built = Array<SpaceTreeNode?>(repeating: nil, count: nodes.count)
        let indicesByDepthDescending = nodes.indices.sorted { nodes[$0].depth > nodes[$1].depth }

        for idx in indicesByDepthDescending {
            let node = nodes[idx]
            var totalAllocated = node.directAllocatedBytes
            var totalLogical = node.directLogicalBytes
            var totalItems = node.directItemCount
            var totalInaccessible = node.inaccessibleDirectoryCount
            var children: [SpaceTreeNode] = node.directFiles

            for childID in node.childDirectoryIDs {
                guard let childNode = built[childID] else { continue }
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
                id: node.path,
                url: URL(fileURLWithPath: node.path, isDirectory: true),
                name: node.name,
                isDirectory: true,
                allocatedBytes: totalAllocated,
                logicalBytes: totalLogical,
                itemCount: totalItems,
                modifiedAt: node.modifiedAt,
                children: children,
                inaccessibleDirectoryCount: totalInaccessible
            )
        }

        return built[0] ?? SpaceTreeNode(
            id: "/",
            url: URL(fileURLWithPath: "/", isDirectory: true),
            name: "/",
            isDirectory: true,
            allocatedBytes: 0,
            logicalBytes: 0,
            itemCount: 0,
            modifiedAt: nil,
            children: [],
            inaccessibleDirectoryCount: 0
        )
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
    let nodeID: Int
    let path: String
    let depth: Int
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
    var childDirectoryIDs: [Int] = []
    var directFiles: [SpaceTreeNode] = []
}

private struct TreeScanState: Sendable {
    var nodes: [MutableTreeNode]
    var seenDirectories: Set<DiskFileIdentity>
    var seenHardLinks = Set<DiskFileIdentity>()
    var largeFiles: [FastLargeFileEntry] = []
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
