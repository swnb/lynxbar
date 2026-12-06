import CryptoKit
import Darwin
import Foundation

/// Persisted snapshot of an `Analyze` directory tree scan, bound to its canonical root path and inode identity.
struct AnalyzeDiskSnapshot: Sendable, Equatable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let rootPath: String
    let rootDeviceID: UInt64
    let rootInode: UInt64
    let capturedAt: Date
    let capturedWithFullDiskAccess: Bool
    let fsEventID: UInt64?
    let result: FastTreeScanResult

    /// Creates a snapshot record for a completed `Analyze` tree scan.
    init(
        schemaVersion: Int = AnalyzeDiskSnapshot.currentSchemaVersion,
        rootPath: String,
        rootDeviceID: UInt64,
        rootInode: UInt64,
        capturedAt: Date,
        capturedWithFullDiskAccess: Bool,
        fsEventID: UInt64? = nil,
        result: FastTreeScanResult
    ) {
        self.schemaVersion = schemaVersion
        self.rootPath = rootPath
        self.rootDeviceID = rootDeviceID
        self.rootInode = rootInode
        self.capturedAt = capturedAt
        self.capturedWithFullDiskAccess = capturedWithFullDiskAccess
        self.fsEventID = fsEventID
        self.result = result
    }
}

/// Result returned when a valid persisted `Analyze` snapshot is loaded from disk.
struct AnalyzeSnapshotLoadResult: Sendable, Equatable {
    let snapshot: AnalyzeDiskSnapshot
    let isPossiblyStale: Bool
}

/// Presentation metadata describing the freshness and origin of the active `Analyze` tree.
struct AnalyzeSnapshotMetadata: Sendable, Equatable {
    let capturedAt: Date
    let isFromDiskCache: Bool
    let isPossiblyStale: Bool

    /// Formats the elapsed age since `capturedAt` into a compact localized label (`just now`, `5m ago`, `2h ago`, `3d ago`).
    static func formattedRelativeAge(from capturedAt: Date, relativeTo now: Date = Date()) -> String {
        let elapsed = max(0, now.timeIntervalSince(capturedAt))
        if elapsed < 60 {
            return NSLocalizedString("just now", comment: "")
        }
        if elapsed < 3_600 {
            return String(
                format: NSLocalizedString("%lldm ago", comment: ""),
                Int64((elapsed / 60).rounded(.down))
            )
        }
        if elapsed < 86_400 {
            return String(
                format: NSLocalizedString("%lldh ago", comment: ""),
                Int64((elapsed / 3_600).rounded(.down))
            )
        }
        return String(
            format: NSLocalizedString("%lldd ago", comment: ""),
            Int64((elapsed / 86_400).rounded(.down))
        )
    }
}

/// Loading policy controlling whether `Analyze` tries the local disk snapshot cache first or forces a live scan.
enum AnalyzeLoadPolicy: Sendable, Equatable {
    case cacheFirst(maxAge: TimeInterval = AnalyzeSnapshotStore.defaultMaxAge)
    case forceLive
}

/// Async storage boundary for persisting, validating, invalidating, and stale-marking `Analyze` snapshots.
protocol AnalyzeSnapshotStoring: Sendable {
    /// Loads a valid persisted snapshot for `canonicalPath` within `maxAge`, returning `nil` on miss or validation failure.
    func load(forRootPath canonicalPath: String, maxAge: TimeInterval, now: Date) async -> AnalyzeSnapshotLoadResult?

    /// Encodes, LZFSE-compresses, and atomically persists `snapshot`, enforcing entry, byte, and age caps.
    func save(_ snapshot: AnalyzeDiskSnapshot, now: Date) async

    /// Removes any persisted snapshot file associated with `canonicalPath`.
    func remove(forRootPath canonicalPath: String) async

    /// Records that disk contents were mutated at `date` so older cached snapshots report `isPossiblyStale`.
    func markDiskMutated(at date: Date) async
}

/// Bounded LZFSE-compressed disk cache for `Analyze` directory snapshots under `~/Library/Caches/com.swnb.LynxBar/analyze-snapshots`.
///
/// Keeps zero scan trees resident in memory while enforcing strict per-file (`<= 2 MiB`), total-cache (`<= 4 MiB`),
/// LRU entry-count (`<= 3`), TTL (`<= 7d`), and root directory `(st_dev, st_ino)` identity invariants.
actor AnalyzeSnapshotStore: AnalyzeSnapshotStoring {
    static let defaultMaxAge: TimeInterval = 7 * 86_400
    static let defaultMaxEntries = 3
    static let defaultMaxSingleFileBytes = 2 * 1_048_576
    static let defaultMaxTotalBytes = 4 * 1_048_576
    private static let maxDecompressedBytes = 32 * 1_048_576
    private static let maxAllowedFutureSkew: TimeInterval = 300
    private static let mutationMarkerFilename = "mutation-marker.plist"

    private let directoryURL: URL
    private let maxEntries: Int
    private let maxSingleFileBytes: Int
    private let maxTotalBytes: Int
    private let maxAge: TimeInterval
    private let rootIdentityReader: @Sendable (String) -> DiskFileIdentity?
    private var lastDiskMutationAt: Date?
    private var hasLoadedMutationMarker = false

    /// Returns the default user caches directory used for `Analyze` snapshots (`~/Library/Caches/com.swnb.LynxBar/analyze-snapshots`).
    static func defaultDirectoryURL() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.swnb.LynxBar/analyze-snapshots", isDirectory: true)
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("com.swnb.LynxBar/analyze-snapshots", isDirectory: true)
    }

    /// Reads the live `(st_dev, st_ino)` directory identity at `canonicalPath` via `lstat(2)`, rejecting symlinks, files, and missing paths.
    static func readDirectoryIdentity(at canonicalPath: String) -> DiskFileIdentity? {
        let normalized = normalizePath(canonicalPath)
        var st = stat()
        let rc = normalized.withCString { cPath -> Int32 in
            Darwin.lstat(cPath, &st)
        }
        guard rc == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return DiskFileIdentity(
            deviceID: UInt64(truncatingIfNeeded: st.st_dev),
            inode: UInt64(truncatingIfNeeded: st.st_ino)
        )
    }

    /// Initializes a snapshot store backed by `directoryURL` with configurable LRU, size, age, and root-identity hooks.
    init(
        directoryURL: URL? = nil,
        maxEntries: Int = defaultMaxEntries,
        maxSingleFileBytes: Int = defaultMaxSingleFileBytes,
        maxTotalBytes: Int = defaultMaxTotalBytes,
        maxAge: TimeInterval = defaultMaxAge,
        rootIdentityReader: (@Sendable (String) -> DiskFileIdentity?)? = nil
    ) {
        self.directoryURL = (directoryURL ?? Self.defaultDirectoryURL()).standardizedFileURL
        self.maxEntries = max(1, maxEntries)
        self.maxSingleFileBytes = max(1, maxSingleFileBytes)
        self.maxTotalBytes = max(1, maxTotalBytes)
        self.maxAge = max(0, maxAge)
        self.rootIdentityReader = rootIdentityReader ?? Self.readDirectoryIdentity(at:)
    }

    /// Loads and validates a persisted snapshot for `canonicalPath`, deleting corrupt, expired, or identity-mismatched files.
    func load(
        forRootPath canonicalPath: String,
        maxAge: TimeInterval,
        now: Date
    ) async -> AnalyzeSnapshotLoadResult? {
        let normalizedPath = Self.normalizePath(canonicalPath)
        let fileURL = snapshotFileURL(forNormalizedPath: normalizedPath)

        guard let fileMeta = Self.statRegularFile(at: fileURL) else {
            if Self.entryExists(at: fileURL) {
                unlinkSnapshotFile(at: fileURL)
            }
            return nil
        }
        guard fileMeta.size <= maxSingleFileBytes else {
            unlinkSnapshotFile(at: fileURL)
            return nil
        }

        guard let compressedData = try? Data(contentsOf: fileURL),
              compressedData.count <= maxSingleFileBytes,
              let rawData = try? (compressedData as NSData).decompressed(using: .lzfse) as Data,
              rawData.count <= Self.maxDecompressedBytes,
              let wire = try? PropertyListDecoder().decode(WireSnapshot.self, from: rawData) else {
            unlinkSnapshotFile(at: fileURL)
            return nil
        }

        let snapshot = wire.toDomainSnapshot()
        let age = now.timeIntervalSince(snapshot.capturedAt)
        guard snapshot.schemaVersion == AnalyzeDiskSnapshot.currentSchemaVersion,
              Self.normalizePath(snapshot.rootPath) == normalizedPath,
              age <= maxAge,
              age >= -Self.maxAllowedFutureSkew,
              let liveIdentity = rootIdentityReader(normalizedPath),
              liveIdentity == DiskFileIdentity(deviceID: snapshot.rootDeviceID, inode: snapshot.rootInode) else {
            unlinkSnapshotFile(at: fileURL)
            return nil
        }

        Self.setModificationDate(now, at: fileURL)
        ensureMutationMarkerLoaded()
        let isPossiblyStale = lastDiskMutationAt.map { $0 > snapshot.capturedAt } ?? false
        return AnalyzeSnapshotLoadResult(snapshot: snapshot, isPossiblyStale: isPossiblyStale)
    }

    /// Encodes and writes `snapshot` as an atomic LZFSE-compressed binary plist, then prunes expired and LRU overflow entries.
    func save(_ snapshot: AnalyzeDiskSnapshot, now: Date) async {
        let normalizedPath = Self.normalizePath(snapshot.rootPath)
        let fileURL = snapshotFileURL(forNormalizedPath: normalizedPath)

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let wire = WireSnapshot(snapshot: snapshot, normalizedRootPath: normalizedPath)

        guard let rawData = try? encoder.encode(wire),
              let compressedData = try? (rawData as NSData).compressed(using: .lzfse) as Data else {
            return
        }

        if compressedData.count > maxSingleFileBytes {
            unlinkSnapshotFile(at: fileURL)
            return
        }

        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try compressedData.write(to: fileURL, options: .atomic)
            Self.setModificationDate(now, at: fileURL)
        } catch {
            return
        }

        pruneEntries(now: now)
    }

    /// Removes the cached `.lzfse` snapshot file for `canonicalPath` if present.
    func remove(forRootPath canonicalPath: String) async {
        let normalizedPath = Self.normalizePath(canonicalPath)
        unlinkSnapshotFile(at: snapshotFileURL(forNormalizedPath: normalizedPath))
    }

    /// Updates the monotonic disk-mutation timestamp in memory and writes `mutation-marker.plist` atomically.
    func markDiskMutated(at date: Date) async {
        ensureMutationMarkerLoaded()
        if let existing = lastDiskMutationAt, existing >= date {
            return
        }
        lastDiskMutationAt = date

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let marker = MutationMarker(lastDiskMutationAtReferenceInterval: date.timeIntervalSinceReferenceDate)
        guard let encoded = try? encoder.encode(marker) else { return }

        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let markerURL = directoryURL.appendingPathComponent(Self.mutationMarkerFilename)
            try encoded.write(to: markerURL, options: .atomic)
        } catch {
            return
        }
    }

    /// Reports the current `.lzfse` snapshot file count and aggregate byte footprint inside `directoryURL`.
    func storageStats() -> (fileCount: Int, totalBytes: Int) {
        let entries = listSnapshotEntries()
        let total = entries.reduce(0) { $0 + $1.size }
        return (entries.count, total)
    }

    // MARK: - Private Storage Helpers

    /// File size and modification timestamp metadata for one persisted snapshot file.
    private struct SnapshotFileEntry {
        let url: URL
        let size: Int
        let modifiedAt: Date
    }

    /// Lazily loads `mutation-marker.plist` once per actor lifetime to initialize `lastDiskMutationAt`.
    private func ensureMutationMarkerLoaded() {
        guard !hasLoadedMutationMarker else { return }
        hasLoadedMutationMarker = true
        let markerURL = directoryURL.appendingPathComponent(Self.mutationMarkerFilename)
        guard let data = try? Data(contentsOf: markerURL),
              let marker = try? PropertyListDecoder().decode(MutationMarker.self, from: data) else {
            return
        }
        let persisted = Date(timeIntervalSinceReferenceDate: marker.lastDiskMutationAtReferenceInterval)
        if let existing = lastDiskMutationAt {
            lastDiskMutationAt = max(existing, persisted)
        } else {
            lastDiskMutationAt = persisted
        }
    }

    /// Removes expired `.lzfse` snapshots and evicts least-recently-used entries until count and total bytes stay within bounds.
    private func pruneEntries(now: Date) {
        let cutoff = now.addingTimeInterval(-maxAge)
        var kept: [SnapshotFileEntry] = []

        for entry in listSnapshotEntries() {
            if entry.modifiedAt < cutoff {
                unlinkSnapshotFile(at: entry.url)
            } else {
                kept.append(entry)
            }
        }

        kept.sort {
            if $0.modifiedAt != $1.modifiedAt {
                return $0.modifiedAt < $1.modifiedAt
            }
            return $0.url.lastPathComponent < $1.url.lastPathComponent
        }

        var totalBytes = kept.reduce(0) { $0 + $1.size }
        var startIndex = 0
        while (kept.count - startIndex > maxEntries || totalBytes > maxTotalBytes) && startIndex < kept.count {
            let victim = kept[startIndex]
            unlinkSnapshotFile(at: victim.url)
            totalBytes -= victim.size
            startIndex += 1
        }
    }

    /// Enumerates all regular `.lzfse` snapshot files directly inside `directoryURL`.
    private func listSnapshotEntries() -> [SnapshotFileEntry] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var entries: [SnapshotFileEntry] = []
        for url in urls where url.pathExtension == "lzfse" {
            guard let meta = Self.statRegularFile(at: url) else { continue }
            entries.append(SnapshotFileEntry(url: url, size: meta.size, modifiedAt: meta.modifiedAt))
        }
        return entries
    }

    /// Maps a normalized canonical root path to its deterministic 128-bit SHA-256 `.lzfse` filename inside `directoryURL`.
    private func snapshotFileURL(forNormalizedPath normalizedPath: String) -> URL {
        let digest = SHA256.hash(data: Data(normalizedPath.utf8))
        let key = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return directoryURL.appendingPathComponent("\(key).lzfse", isDirectory: false)
    }

    /// Unlinks a single `.lzfse` cache file strictly inside `directoryURL` via POSIX `unlink(2)` (never recurses directories or follows symlinks).
    private func unlinkSnapshotFile(at fileURL: URL) {
        let standardizedFile = fileURL.standardizedFileURL
        guard standardizedFile.deletingLastPathComponent().path == directoryURL.path,
              standardizedFile.pathExtension == "lzfse" else {
            return
        }
        _ = standardizedFile.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.unlink(path)
        }
    }

    /// Lexically standardizes a filesystem path without touching disk or resolving symlinks.
    private static func normalizePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// Checks via `lstat(2)` whether any filesystem entry exists at `fileURL` without following symlinks.
    private static func entryExists(at fileURL: URL) -> Bool {
        var st = stat()
        return fileURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return Darwin.lstat(path, &st) == 0
        }
    }

    /// Reads regular-file byte length and nanosecond modification timestamp via `lstat(2)`, returning `nil` for missing or non-regular entries.
    private static func statRegularFile(at fileURL: URL) -> (size: Int, modifiedAt: Date)? {
        var st = stat()
        let rc = fileURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &st)
        }
        guard rc == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0 else {
            return nil
        }
        let mtime = Date(
            timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        return (Int(st.st_size), mtime)
    }

    /// Updates a snapshot file's modification timestamp with nanosecond precision without following symlinks.
    private static func setModificationDate(_ date: Date, at fileURL: URL) {
        let interval = date.timeIntervalSince1970
        let wholeSeconds = floor(interval)
        let nanos = Int((interval - wholeSeconds) * 1_000_000_000)
        var times = [
            timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
            timespec(tv_sec: Int(wholeSeconds), tv_nsec: max(0, min(999_999_999, nanos))),
        ]
        let rc = fileURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW)
        }
        if rc != 0 {
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)
        }
    }
}

// MARK: - Compact Binary Property List Wire Format

/// Binary plist payload recording the latest timestamp at which disk contents were mutated by cleanup actions.
private struct MutationMarker: Codable, Sendable {
    let lastDiskMutationAtReferenceInterval: TimeInterval
}

/// Compact Codable wire representation of `AnalyzeDiskSnapshot` serialized to binary plist and compressed with LZFSE.
private struct WireSnapshot: Codable, Sendable {
    let schemaVersion: Int
    let rootPath: String
    let rootDeviceID: UInt64
    let rootInode: UInt64
    let capturedAtReferenceInterval: TimeInterval
    let capturedWithFullDiskAccess: Bool
    let fsEventID: UInt64?
    let rootNode: WireNode
    let largeFiles: [WireLargeFile]
    let scannedItems: Int
    let inaccessibleDirectoryCount: Int
    let skippedDatalessCount: Int
    let duration: TimeInterval

    /// Converts a domain `AnalyzeDiskSnapshot` into its compact wire format.
    init(snapshot: AnalyzeDiskSnapshot, normalizedRootPath: String) {
        self.schemaVersion = snapshot.schemaVersion
        self.rootPath = normalizedRootPath
        self.rootDeviceID = snapshot.rootDeviceID
        self.rootInode = snapshot.rootInode
        self.capturedAtReferenceInterval = snapshot.capturedAt.timeIntervalSinceReferenceDate
        self.capturedWithFullDiskAccess = snapshot.capturedWithFullDiskAccess
        self.fsEventID = snapshot.fsEventID
        self.rootNode = WireNode(node: snapshot.result.rootNode)
        self.largeFiles = snapshot.result.largeFiles.map {
            WireLargeFile(entry: $0, rootPath: normalizedRootPath)
        }
        self.scannedItems = snapshot.result.scannedItems
        self.inaccessibleDirectoryCount = snapshot.result.inaccessibleDirectoryCount
        self.skippedDatalessCount = snapshot.result.skippedDatalessCount
        self.duration = snapshot.result.duration
    }

    /// Reconstructs the domain `AnalyzeDiskSnapshot`, restoring full paths and bit-exact timestamps.
    func toDomainSnapshot() -> AnalyzeDiskSnapshot {
        let root = rootNode.toSpaceTreeNode(path: rootPath)
        let files = largeFiles.map { $0.toLargeFileEntry(rootPath: rootPath) }
        return AnalyzeDiskSnapshot(
            schemaVersion: schemaVersion,
            rootPath: rootPath,
            rootDeviceID: rootDeviceID,
            rootInode: rootInode,
            capturedAt: Date(timeIntervalSinceReferenceDate: capturedAtReferenceInterval),
            capturedWithFullDiskAccess: capturedWithFullDiskAccess,
            fsEventID: fsEventID,
            result: FastTreeScanResult(
                rootNode: root,
                largeFiles: files,
                scannedItems: scannedItems,
                inaccessibleDirectoryCount: inaccessibleDirectoryCount,
                skippedDatalessCount: skippedDatalessCount,
                duration: duration
            )
        )
    }
}

/// Compact Codable wire node storing only relative `name` rather than repeated ancestor paths.
private struct WireNode: Codable, Sendable {
    let name: String
    let isDirectory: Bool
    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    let itemCount: Int
    let modifiedAtReferenceInterval: TimeInterval?
    let inaccessibleDirectoryCount: Int
    let hasUnloadedChildren: Bool
    let children: [WireNode]

    /// Converts a `SpaceTreeNode` subtree into compact relative-name wire nodes.
    init(node: SpaceTreeNode) {
        self.name = node.name
        self.isDirectory = node.isDirectory
        self.allocatedBytes = node.allocatedBytes
        self.logicalBytes = node.logicalBytes
        self.itemCount = node.itemCount
        self.modifiedAtReferenceInterval = node.modifiedAt?.timeIntervalSinceReferenceDate
        self.inaccessibleDirectoryCount = node.inaccessibleDirectoryCount
        self.hasUnloadedChildren = node.hasUnloadedChildren
        self.children = node.children.map(WireNode.init(node:))
    }

    /// Materializes a `SpaceTreeNode` subtree by combining `path` with each child's `name`.
    func toSpaceTreeNode(path: String) -> SpaceTreeNode {
        let decodedChildren = children.map { child in
            let childPath = path == "/" ? "/" + child.name : path + "/" + child.name
            return child.toSpaceTreeNode(path: childPath)
        }
        return SpaceTreeNode(
            id: path,
            name: name,
            isDirectory: isDirectory,
            allocatedBytes: allocatedBytes,
            logicalBytes: logicalBytes,
            itemCount: itemCount,
            modifiedAt: modifiedAtReferenceInterval.map { Date(timeIntervalSinceReferenceDate: $0) },
            children: decodedChildren,
            inaccessibleDirectoryCount: inaccessibleDirectoryCount,
            hasUnloadedChildren: hasUnloadedChildren
        )
    }
}

/// Compact Codable representation of `FastLargeFileEntry` storing a root-relative path when nested beneath the snapshot root.
private struct WireLargeFile: Codable, Sendable {
    let relativePath: String
    let name: String
    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    let modifiedAtReferenceInterval: TimeInterval
    let isOldAndLarge: Bool

    /// Encodes a `FastLargeFileEntry` relative to `rootPath` when nested beneath it.
    init(entry: FastLargeFileEntry, rootPath: String) {
        self.relativePath = Self.makeRelativePath(entry.id, rootPath: rootPath)
        self.name = entry.name
        self.allocatedBytes = entry.allocatedBytes
        self.logicalBytes = entry.logicalBytes
        self.modifiedAtReferenceInterval = entry.modifiedAt.timeIntervalSinceReferenceDate
        self.isOldAndLarge = entry.isOldAndLarge
    }

    /// Reconstructs a `FastLargeFileEntry` with canonical `id`, `url`, `parentPath`, and exact `modifiedAt`.
    func toLargeFileEntry(rootPath: String) -> FastLargeFileEntry {
        let fullPath: String
        if relativePath.hasPrefix("/") {
            fullPath = relativePath
        } else if rootPath == "/" {
            fullPath = "/" + relativePath
        } else {
            fullPath = rootPath + "/" + relativePath
        }
        return FastLargeFileEntry(
            id: fullPath,
            url: URL(fileURLWithPath: fullPath, isDirectory: false),
            name: name,
            parentPath: Self.parentPath(of: fullPath),
            allocatedBytes: allocatedBytes,
            logicalBytes: logicalBytes,
            modifiedAt: Date(timeIntervalSinceReferenceDate: modifiedAtReferenceInterval),
            isOldAndLarge: isOldAndLarge
        )
    }

    /// Strips the leading `rootPath` prefix from `fullPath` when nested underneath it, preserving absolute paths otherwise.
    private static func makeRelativePath(_ fullPath: String, rootPath: String) -> String {
        if rootPath == "/" {
            if fullPath.hasPrefix("/"), fullPath.count > 1 {
                return String(fullPath.dropFirst())
            }
            return fullPath
        }
        let prefix = rootPath + "/"
        if fullPath.hasPrefix(prefix) {
            return String(fullPath.dropFirst(prefix.count))
        }
        return fullPath
    }

    /// Computes the canonical parent directory path of `fullPath`, returning `"/"` for top-level entries.
    private static func parentPath(of fullPath: String) -> String {
        guard let slash = fullPath.lastIndex(of: "/") else {
            return "/"
        }
        if slash == fullPath.startIndex {
            return "/"
        }
        return String(fullPath[..<slash])
    }
}
