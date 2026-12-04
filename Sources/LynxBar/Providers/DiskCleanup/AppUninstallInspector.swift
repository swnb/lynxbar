import AppKit
import Darwin
import Foundation

/// Single `~/Library` related data file or directory linked to a third-party application bundle.
struct AppRelatedItem: Identifiable, Sendable, Equatable {
    let id: String
    let url: URL
    let category: String
    let displayName: String
    let allocatedBytes: UInt64
}

/// Third-party macOS application candidate discovered for Trash-first uninstall with exact `~/Library` associations.
struct InstalledAppCandidate: Identifiable, Sendable, Equatable {
    let id: String
    let bundleURL: URL
    let bundleID: String
    let displayName: String
    let version: String?
    let bundleBytes: UInt64
    let relatedItems: [AppRelatedItem]
    let isRunning: Bool

    /// Total physical bytes across the `.app` bundle and all associated `~/Library` leftovers.
    var totalBytes: UInt64 {
        relatedItems.reduce(bundleBytes) { partial, item in
            let (sum, overflow) = partial.addingReportingOverflow(item.allocatedBytes)
            return overflow ? UInt64.max : sum
        }
    }
}

/// Scans `/Applications` and `~/Applications` for non-Apple third-party `.app` bundles and maps exact `~/Library` leftovers.
struct AppUninstallInspector: Sendable {
    /// Generic or sensitive system folder names excluded from app-name matching in `~/Library` to prevent false positives.
    static let genericExcludedNames: Set<String> = [
        "apple", "app", "application", "applications", "mac", "macos", "system",
        "default", "shared", "helper", "tools", "utilities", "library", "data",
        "cache", "caches", "logs", "preferences", "support", "common", "core",
        "mobilesync", "addressbook", "clouddocs", "crashreporter", "callhistorydb",
        "knowledge", "dock", "syncedpreferences", "google", "box", "sync", "backup",
        "notes", "mail", "code", "finder", "safari", "messages", "photos", "icloud",
        "keychains", "accounts", "cookies", "passwords",
    ]

    static let selfBundleID = "com.swnb.lynxbar"

    /// Validates a `CFBundleIdentifier` against `[A-Za-z0-9._-]+`, rejecting traversal, leading dots, Apple bundles, and LynxBar itself.
    static func validatedBundleIdentifier(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 255,
              !trimmed.hasPrefix("."),
              !trimmed.contains("/"),
              !trimmed.contains("..") else {
            return nil
        }
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"
        )
        let alphanumerics = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
        )
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              trimmed.unicodeScalars.contains(where: { alphanumerics.contains($0) }) else {
            return nil
        }
        let lower = trimmed.lowercased()
        guard !lower.hasPrefix("com.apple."), lower != selfBundleID else {
            return nil
        }
        return trimmed
    }

    /// Validates an app display name for exact `~/Library` folder matching, excluding short, path-unsafe, Apple, or generic names.
    static func validatedSafeDisplayName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard trimmed.count >= 3,
              !trimmed.hasPrefix("."),
              !trimmed.contains("/"),
              !trimmed.contains(".."),
              !lower.hasPrefix("com.apple."),
              lower != selfBundleID,
              !genericExcludedNames.contains(lower) else {
            return nil
        }
        return trimmed
    }

    let applicationDirectories: [URL]
    let homeURL: URL
    let scanner: FastDiskScanner
    let runningBundleIDsProvider: @Sendable () -> Set<String>

    /// Initializes the inspector with configurable app directories, home path, scanner, and running-app provider.
    init(
        applicationDirectories: [URL]? = nil,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        scanner: FastDiskScanner = FastDiskScanner(),
        runningBundleIDsProvider: (@Sendable () -> Set<String>)? = nil
    ) {
        let standardizedHome = homeURL.standardizedFileURL
        self.homeURL = standardizedHome
        self.applicationDirectories = applicationDirectories ?? [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            standardizedHome.appendingPathComponent("Applications", isDirectory: true),
        ]
        self.scanner = scanner
        self.runningBundleIDsProvider = runningBundleIDsProvider ?? {
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        }
    }

    /// Discovers installed non-Apple third-party applications, measures bundle + exact `~/Library` sizes, and sorts largest first.
    func discoverInstalledApps(whitelistPaths: [String] = []) async -> [InstalledAppCandidate] {
        let runningLower = Set(runningBundleIDsProvider().map { $0.lowercased() })
        var seenCanonicalPaths = Set<String>()
        var candidates: [InstalledAppCandidate] = []

        for appsDir in applicationDirectories {
            if Task.isCancelled { break }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: appsDir.path) else {
                continue
            }
            for name in names where name.lowercased().hasSuffix(".app") {
                if Task.isCancelled { break }
                let bundleURL = appsDir.appendingPathComponent(name, isDirectory: true).standardizedFileURL
                guard isRealNonSymlinkDirectory(bundleURL) else { continue }
                let canonicalPath = bundleURL.resolvingSymlinksInPath().path
                guard seenCanonicalPaths.insert(canonicalPath).inserted else { continue }

                if ProtectedPathGuard.isWhitelisted(bundleURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                    continue
                }

                guard let metadata = readBundleMetadata(at: bundleURL) else { continue }
                let lowerBundleID = metadata.bundleID.lowercased()
                if lowerBundleID.hasPrefix("com.apple.") || lowerBundleID == Self.selfBundleID {
                    continue
                }

                let bundleMeasure = await scanner.measureDirectoryBytes(at: bundleURL)
                let related = await discoverRelatedLibraryItems(
                    bundleURL: bundleURL,
                    bundleID: metadata.bundleID,
                    displayName: metadata.displayName,
                    whitelistPaths: whitelistPaths
                )

                candidates.append(InstalledAppCandidate(
                    id: canonicalPath,
                    bundleURL: bundleURL,
                    bundleID: metadata.bundleID,
                    displayName: metadata.displayName,
                    version: metadata.version,
                    bundleBytes: bundleMeasure.allocatedBytes,
                    relatedItems: related,
                    isRunning: runningLower.contains(lowerBundleID)
                ))
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.totalBytes != rhs.totalBytes {
                return lhs.totalBytes > rhs.totalBytes
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        return candidates
    }

    // MARK: - Bundle Metadata & Exact Related-File Mapping

    private struct BundleMetadata {
        let bundleID: String
        let displayName: String
        let version: String?
    }

    private func readBundleMetadata(at bundleURL: URL) -> BundleMetadata? {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
              ) as? [String: Any],
              let rawBundleID = plist["CFBundleIdentifier"] as? String else {
            return nil
        }
        guard let bundleID = Self.validatedBundleIdentifier(rawBundleID) else {
            return nil
        }

        let fallbackName = bundleURL.deletingPathExtension().lastPathComponent
        let rawDisplay = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? fallbackName
        let displayName = rawDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (plist["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return BundleMetadata(
            bundleID: bundleID,
            displayName: displayName.isEmpty ? fallbackName : displayName,
            version: (version?.isEmpty == false) ? version : nil
        )
    }

    /// Maps exact `bundleID` (and unambiguous display name where appropriate) across the 8 standard `~/Library` directories.
    private func discoverRelatedLibraryItems(
        bundleURL: URL,
        bundleID: String,
        displayName: String,
        whitelistPaths: [String]
    ) async -> [AppRelatedItem] {
        let safeDisplayName = Self.validatedSafeDisplayName(displayName)

        let specs: [(category: String, relativeDir: String, exactNames: [String])] = [
            (
                "Application Support",
                "Library/Application Support",
                uniqueNonEmpty([bundleID, safeDisplayName])
            ),
            (
                "Caches",
                "Library/Caches",
                uniqueNonEmpty([bundleID, safeDisplayName])
            ),
            (
                "Containers",
                "Library/Containers",
                [bundleID]
            ),
            (
                "HTTPStorages",
                "Library/HTTPStorages",
                [bundleID, "\(bundleID).binarycookies"]
            ),
            (
                "Preferences",
                "Library/Preferences",
                ["\(bundleID).plist"]
            ),
            (
                "Saved Application State",
                "Library/Saved Application State",
                ["\(bundleID).savedState"]
            ),
            (
                "WebKit",
                "Library/WebKit",
                [bundleID]
            ),
            (
                "Logs",
                "Library/Logs",
                uniqueNonEmpty([bundleID, safeDisplayName])
            ),
        ]

        var found: [AppRelatedItem] = []
        var seenPaths = Set<String>()

        for spec in specs {
            let parentDir = homeURL.appendingPathComponent(spec.relativeDir, isDirectory: true)
            for exactName in spec.exactNames {
                let lowerName = exactName.lowercased()
                if lowerName.hasPrefix("com.apple.") || lowerName == Self.selfBundleID {
                    continue
                }
                let candidateURL = parentDir.appendingPathComponent(exactName).standardizedFileURL
                guard existsAsNonSymlink(candidateURL) else { continue }
                let canonical = candidateURL.resolvingSymlinksInPath().path
                guard seenPaths.insert(canonical).inserted else { continue }
                if ProtectedPathGuard.isWhitelisted(candidateURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                    continue
                }
                guard ProtectedPathGuard.validateForTrash(
                    url: candidateURL,
                    scope: .appUninstall(
                        bundleURL: bundleURL,
                        bundleID: bundleID,
                        appDisplayName: safeDisplayName
                    ),
                    homeURL: homeURL
                ) else {
                    continue
                }

                let measured = await scanner.measureDirectoryBytes(at: candidateURL)
                found.append(AppRelatedItem(
                    id: canonical,
                    url: candidateURL,
                    category: spec.category,
                    displayName: exactName,
                    allocatedBytes: measured.allocatedBytes
                ))
            }
        }

        found.sort { lhs, rhs in
            if lhs.allocatedBytes != rhs.allocatedBytes {
                return lhs.allocatedBytes > rhs.allocatedBytes
            }
            return lhs.category < rhs.category
        }
        return found
    }

    private func uniqueNonEmpty(_ values: [String?]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            guard let value, !value.isEmpty, seen.insert(value.lowercased()).inserted else {
                continue
            }
            result.append(value)
        }
        return result
    }

    private func isRealNonSymlinkDirectory(_ url: URL) -> Bool {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &st)
        }
        return rc == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private func existsAsNonSymlink(_ url: URL) -> Bool {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &st)
        }
        return rc == 0 && (st.st_mode & S_IFMT) != S_IFLNK
    }
}
