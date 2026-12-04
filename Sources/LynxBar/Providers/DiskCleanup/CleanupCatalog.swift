import AppKit
import Darwin
import Foundation

// MARK: - Unified Disk Cleanup Studio Models

/// Four streamlined modes of the LynxBar Mole-style Disk Cleanup window.
enum DiskCleanupMode: String, CaseIterable, Identifiable, Sendable {
    case clean = "Clean"
    case purge = "Purge"
    case analyze = "Analyze"
    case uninstall = "Uninstall"

    var id: Self { self }
}

/// Risk tier governing default selection eligibility and UI badge treatment.
enum CleanupRiskLevel: Int, Comparable, Sendable, Equatable {
    case safeRebuildable = 0
    case reviewRequired = 1
    case cautionData = 2

    static func < (lhs: CleanupRiskLevel, rhs: CleanupRiskLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Structural kind of target being moved to Trash or executed via a managed tool command.
enum CleanupTargetKind: Sendable, Equatable {
    case regularFile
    case rebuildableDirectory
    case directoryContentsOnly
    case appBundleAndLeftovers
    case managedCommandScope
}

/// Closed set of fixed-argument developer cleanup commands executed directly by `CleanupCommandRunner` without a shell.
enum ManagedCleanupCommand: Hashable, Sendable {
    case xcodeUnavailableSimulators
    case homebrewCleanup
    case npmCacheClean
    case pnpmStorePrune
    case yarnCacheClean
    case bunCacheClean
    case uvCachePrune
    case pipCachePurge
    case goBuildCacheClean
    case dockerBuilderPrune
    case dockerDanglingImagesPrune
    case ollamaRemoveModel(String)

    /// Validates an Ollama model identifier (`[A-Za-z0-9._:/-]+`, non-leading `-`, no `..`) to reject option injection.
    static func validatedOllamaModelName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 128,
              !trimmed.hasPrefix("-"),
              !trimmed.contains("..") else {
            return nil
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:/-")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return trimmed
    }

    /// Bare executable name resolved deterministically by `TrustedExecutableResolver`.
    var executableName: String {
        switch self {
        case .xcodeUnavailableSimulators: return "xcrun"
        case .homebrewCleanup: return "brew"
        case .npmCacheClean: return "npm"
        case .pnpmStorePrune: return "pnpm"
        case .yarnCacheClean: return "yarn"
        case .bunCacheClean: return "bun"
        case .uvCachePrune: return "uv"
        case .pipCachePurge: return "pip3"
        case .goBuildCacheClean: return "go"
        case .dockerBuilderPrune, .dockerDanglingImagesPrune: return "docker"
        case .ollamaRemoveModel: return "ollama"
        }
    }

    /// Exact fixed argument vector passed to `Process.arguments` (never interpolated through a shell).
    var arguments: [String] {
        switch self {
        case .xcodeUnavailableSimulators:
            return ["simctl", "delete", "unavailable"]
        case .homebrewCleanup:
            return ["cleanup", "-s"]
        case .npmCacheClean:
            return ["cache", "clean", "--force"]
        case .pnpmStorePrune:
            return ["store", "prune"]
        case .yarnCacheClean:
            return ["cache", "clean"]
        case .bunCacheClean:
            return ["pm", "cache", "rm"]
        case .uvCachePrune:
            return ["cache", "prune"]
        case .pipCachePurge:
            return ["cache", "purge"]
        case .goBuildCacheClean:
            return ["clean", "-cache"]
        case .dockerBuilderPrune:
            return ["builder", "prune", "-f"]
        case .dockerDanglingImagesPrune:
            return ["image", "prune", "-f"]
        case .ollamaRemoveModel(let model):
            return ["rm", model]
        }
    }

    /// Human-readable exact command preview shown in the row subtitle and confirmation dialog.
    var commandPreview: String {
        ([executableName] + arguments).joined(separator: " ")
    }

    /// Risk level assigned to this command (caches are rebuildable; Docker/Ollama require explicit review).
    var risk: CleanupRiskLevel {
        switch self {
        case .xcodeUnavailableSimulators,
             .homebrewCleanup,
             .npmCacheClean,
             .pnpmStorePrune,
             .yarnCacheClean,
             .bunCacheClean,
             .uvCachePrune,
             .pipCachePurge,
             .goBuildCacheClean:
            return .safeRebuildable
        case .dockerBuilderPrune, .dockerDanglingImagesPrune:
            return .reviewRequired
        case .ollamaRemoveModel:
            return .cautionData
        }
    }
}

/// Execution mechanism for a cleanup candidate: Trash-first file/dir removal, a fixed-argument command, or read-only info.
enum CleanupExecutionStrategy: Sendable, Equatable {
    case moveToTrash(urls: [URL], kind: CleanupTargetKind)
    case managedCommand(ManagedCleanupCommand)
    case informationalOnly
}

/// Logical category group displayed in the `Clean` and related cleanup modes.
enum CleanupGroupKey: String, CaseIterable, Identifiable, Sendable {
    case developerCaches = "Developer caches"
    case appAndBrowserCaches = "App & browser caches"
    case localAIModels = "Local AI models"
    case trashAndSnapshots = "Trash & snapshots"
    case projectArtifacts = "Project artifacts"
    case analyzeSelection = "Analyze selection"
    case appUninstall = "Uninstall"

    var id: Self { self }
}

/// Unified preview candidate across Clean, Purge, Analyze, and Uninstall modes.
struct CleanupCandidateItem: Identifiable, Sendable, Equatable {
    let id: String
    let ruleID: String
    let mode: DiskCleanupMode
    let groupKey: CleanupGroupKey
    let title: String
    let subtitle: String
    let primaryURL: URL?
    let relatedURLs: [URL]
    let estimatedBytes: UInt64
    let itemCount: Int
    let lastModifiedAt: Date?
    let risk: CleanupRiskLevel
    let strategy: CleanupExecutionStrategy
    let isProtectedActive: Bool
    let notesKey: String?

    /// Returns `true` when this item can participate in one-click "Select safe" bulk actions.
    var isEligibleForBulkSafeSelect: Bool {
        guard risk == .safeRebuildable, !isProtectedActive else { return false }
        switch strategy {
        case .informationalOnly:
            return false
        case .moveToTrash(let urls, _):
            return !urls.isEmpty
        case .managedCommand:
            return true
        }
    }

    /// Returns `true` when this item can be selected manually by the user.
    var isSelectable: Bool {
        switch strategy {
        case .informationalOnly:
            return false
        case .moveToTrash(let urls, _):
            return !urls.isEmpty
        case .managedCommand:
            return true
        }
    }

    /// Returns the managed command if this item executes via `CleanupCommandRunner`.
    var managedCommand: ManagedCleanupCommand? {
        if case .managedCommand(let command) = strategy {
            return command
        }
        return nil
    }
}

// MARK: - Tool Probe Snapshots (Read-Only Inputs from CleanupCommandRunner)

/// Single installed Ollama model discovered by a read-only `ollama list` probe.
struct OllamaModelProbeEntry: Sendable, Equatable, Hashable {
    let name: String
    let bytes: UInt64
}

/// Read-only developer tool probe snapshot consumed by `CleanupCatalog` without spawning processes inside the catalog.
struct CleanToolProbeSnapshot: Sendable, Equatable {
    static let empty = CleanToolProbeSnapshot()

    var unavailableSimulatorCount: Int = 0
    var unavailableSimulatorBytes: UInt64 = 0
    var homebrewAvailable: Bool = false
    var homebrewCacheBytes: UInt64 = 0
    var npmAvailable: Bool = false
    var pnpmAvailable: Bool = false
    var yarnAvailable: Bool = false
    var bunAvailable: Bool = false
    var uvAvailable: Bool = false
    var pipAvailable: Bool = false
    var goAvailable: Bool = false
    var dockerBuilderReclaimableBytes: UInt64 = 0
    var dockerImagesReclaimableBytes: UInt64 = 0
    var ollamaModels: [OllamaModelProbeEntry] = []
    var localSnapshotTimestamps: [String] = []
}

/// Result of a `Clean` mode read-only pre-scan.
struct CleanDiscoveryResult: Sendable, Equatable {
    let items: [CleanupCandidateItem]
    let inaccessibleDirectoryCount: Int
    let whitelistedSkippedCount: Int
}

/// Result of a `Purge` mode multi-workspace project artifact scan.
struct PurgeDiscoveryResult: Sendable, Equatable {
    let items: [CleanupCandidateItem]
    let inaccessibleDirectoryCount: Int
    let whitelistedSkippedCount: Int
}

// MARK: - Protected Path Guard

/// Scope context under which a URL is validated prior to any Trash operation.
enum TrashValidationScope: Sendable, Equatable {
    case catalogRule(allowedParents: [URL])
    case projectArtifact(workspaceRoot: URL)
    case analyzeSelection(scanRoot: URL)
    case appUninstall(bundleURL: URL)
}

/// Non-bypassable safety boundary guarding every Trash target against system, credential, root, and symlink-escape paths.
enum ProtectedPathGuard {
    /// System paths whose entire subtree is unconditionally off-limits.
    private static let protectedSystemSubtrees: [String] = [
        "/System",
        "/usr",
        "/bin",
        "/sbin",
        "/etc",
        "/private/etc",
        "/dev",
        "/cores",
    ]

    /// System container roots that may never be trashed themselves.
    private static let protectedExactSystemPaths: [String] = [
        "/",
        "/Applications",
        "/Library",
        "/Users",
        "/private",
        "/private/var",
        "/private/tmp",
        "/tmp",
        "/Volumes",
        "/opt",
    ]

    /// Home-relative subtrees holding credentials, agent configs, or irreplaceable user databases (entire subtree forbidden).
    private static let protectedHomeRelativeSubtrees: [String] = [
        ".ssh",
        ".gnupg",
        ".aws",
        ".kube",
        ".claude",
        ".codex",
        ".gemini",
        "Library/Keychains",
        "Library/Mail",
        "Library/Messages",
        "Library/Photos",
        "Library/Safari",
        "Library/Mobile Documents",
        "Library/CloudStorage",
    ]

    /// Home-relative root folders that may never be trashed as a whole (individual non-protected children may be allowed by scope).
    private static let protectedHomeRelativeExactRoots: [String] = [
        "",
        "Library",
        "Library/Application Support",
        "Library/Caches",
        "Library/Containers",
        "Library/Developer",
        "Library/Developer/Xcode",
        "Library/HTTPStorages",
        "Library/Logs",
        "Library/Preferences",
        "Library/Saved Application State",
        "Library/WebKit",
        "Desktop",
        "Documents",
        "Downloads",
        "Movies",
        "Music",
        "Pictures",
        "Public",
        "Applications",
    ]

    /// Allowed `~/Library` parent folders for app-uninstall related leftover items.
    static let uninstallLibrarySubdirectories: [String] = [
        "Library/Application Support",
        "Library/Caches",
        "Library/Containers",
        "Library/HTTPStorages",
        "Library/Preferences",
        "Library/Saved Application State",
        "Library/WebKit",
        "Library/Logs",
    ]

    /// Canonicalizes a path string for consistent comparison (strips redundant slashes, expands `~`).
    static func normalizedPath(_ rawPath: String, homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded: String
        if trimmed == "~" {
            expanded = homeURL.path
        } else if trimmed.hasPrefix("~/") {
            expanded = homeURL.path + "/" + String(trimmed.dropFirst(2))
        } else {
            expanded = trimmed
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    /// Returns `true` if `url` itself or any protected ancestor forbids trashing `url`.
    static func isProtectedPath(
        _ url: URL,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let standardized = url.standardizedFileURL
        let canonical = standardized.resolvingSymlinksInPath()
        let homeStandard = homeURL.standardizedFileURL
        let homeCanonical = homeStandard.resolvingSymlinksInPath()

        return isProtectedSinglePath(standardized.path, homePath: homeStandard.path)
            || isProtectedSinglePath(canonical.path, homePath: homeCanonical.path)
            || isProtectedSinglePath(canonical.path, homePath: homeStandard.path)
    }

    /// Validates that `url` is a real (non-symlink), non-protected path strictly within `scope` and not escaping via symlinks.
    static func validateForTrash(
        url: URL,
        scope: TrashValidationScope,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let standardized = url.standardizedFileURL

        // 1. Reject symlinks directly via lstat; never trash or traverse through a symlink target.
        var st = stat()
        let lstatRC = standardized.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &st)
        }
        guard lstatRC == 0 else { return false }
        guard (st.st_mode & S_IFMT) != S_IFLNK else { return false }

        // 2. Resolve canonical realpath and reject if either raw or resolved path is protected.
        guard let resolvedPath = realPath(of: standardized) else { return false }
        let resolvedURL = URL(fileURLWithPath: resolvedPath)
        guard !isProtectedPath(standardized, homeURL: homeURL),
              !isProtectedPath(resolvedURL, homeURL: homeURL) else {
            return false
        }

        // 3. Verify containment inside the caller's authorized scope using canonical paths.
        switch scope {
        case .catalogRule(let allowedParents):
            guard !allowedParents.isEmpty else { return false }
            return allowedParents.contains { parent in
                guard let parentReal = canonicalBasePath(for: parent) else { return false }
                return isPath(resolvedPath, sameOrDescendantOf: parentReal)
            }

        case .projectArtifact(let workspaceRoot):
            guard let rootReal = canonicalBasePath(for: workspaceRoot) else { return false }
            return isPath(resolvedPath, strictDescendantOf: rootReal)

        case .analyzeSelection(let scanRoot):
            guard let rootReal = canonicalBasePath(for: scanRoot) else { return false }
            return isPath(resolvedPath, strictDescendantOf: rootReal)

        case .appUninstall(let bundleURL):
            let homeReal = canonicalBasePath(for: homeURL) ?? homeURL.standardizedFileURL.resolvingSymlinksInPath().path
            if let bundleReal = canonicalBasePath(for: bundleURL),
               caseInsensitiveEqual(resolvedPath, bundleReal) {
                let systemApps = "/Applications"
                let userApps = join(homeReal, "Applications")
                let inAllowedAppsDir = isPath(resolvedPath, strictDescendantOf: systemApps)
                    || isPath(resolvedPath, strictDescendantOf: userApps)
                return inAllowedAppsDir && resolvedURL.pathExtension.lowercased() == "app"
            }
            // Otherwise must be a strict descendant of an allowed ~/Library uninstall directory.
            return uninstallLibrarySubdirectories.contains { rel in
                let parent = join(homeReal, rel)
                return isPath(resolvedPath, strictDescendantOf: parent)
            }
        }
    }

    /// Returns `true` when `url` matches or lies beneath any user-configured whitelist path.
    static func isWhitelisted(
        _ url: URL,
        whitelistPaths: [String],
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        guard !whitelistPaths.isEmpty else { return false }
        let standardizedPath = url.standardizedFileURL.path
        let canonicalPath = realPath(of: url) ?? url.standardizedFileURL.resolvingSymlinksInPath().path

        for rawEntry in whitelistPaths {
            let entryPath = normalizedPath(rawEntry, homeURL: homeURL)
            guard !entryPath.isEmpty else { continue }
            let entryCanonical = canonicalBasePath(for: URL(fileURLWithPath: entryPath)) ?? entryPath
            if isPath(standardizedPath, sameOrDescendantOf: entryPath)
                || isPath(canonicalPath, sameOrDescendantOf: entryCanonical) {
                return true
            }
        }
        return false
    }

    // MARK: - Internal Path Helpers

    private static func isProtectedSinglePath(_ path: String, homePath: String) -> Bool {
        guard !path.isEmpty else { return true }
        for exact in protectedExactSystemPaths where caseInsensitiveEqual(path, exact) {
            return true
        }
        for subtree in protectedSystemSubtrees where isPath(path, sameOrDescendantOf: subtree) {
            return true
        }
        for relExact in protectedHomeRelativeExactRoots {
            let target = relExact.isEmpty ? homePath : join(homePath, relExact)
            if caseInsensitiveEqual(path, target) {
                return true
            }
        }
        for relSubtree in protectedHomeRelativeSubtrees {
            let target = join(homePath, relSubtree)
            if isPath(path, sameOrDescendantOf: target) {
                return true
            }
        }
        // Protect Apple Group Containers and Apple system preferences/caches unconditionally.
        let appleGroupPrefix = join(homePath, "Library/Group Containers/group.com.apple.")
        if path.lowercased().hasPrefix(appleGroupPrefix.lowercased()) {
            return true
        }
        return false
    }

    private static func realPath(of url: URL) -> String? {
        url.withUnsafeFileSystemRepresentation { cPath in
            guard let cPath, let resolved = Darwin.realpath(cPath, nil) else {
                return nil
            }
            defer { Darwin.free(resolved) }
            return String(cString: resolved)
        }
    }

    private static func canonicalBasePath(for url: URL) -> String? {
        if let real = realPath(of: url) {
            return real
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func caseInsensitiveEqual(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    private static func isPath(_ candidate: String, sameOrDescendantOf parent: String) -> Bool {
        if caseInsensitiveEqual(candidate, parent) {
            return true
        }
        return isPath(candidate, strictDescendantOf: parent)
    }

    private static func isPath(_ candidate: String, strictDescendantOf parent: String) -> Bool {
        let lowerCandidate = candidate.lowercased()
        let lowerParent = parent.lowercased()
        if lowerParent == "/" {
            return lowerCandidate.count > 1 && lowerCandidate.hasPrefix("/")
        }
        let prefix = lowerParent.hasSuffix("/") ? lowerParent : lowerParent + "/"
        return lowerCandidate.hasPrefix(prefix)
    }

    private static func join(_ base: String, _ relative: String) -> String {
        if base == "/" {
            return "/" + relative
        }
        return base + "/" + relative
    }
}

// MARK: - Full Disk Access Read-Only Probe

/// Non-intrusive probe checking whether the process currently holds macOS Full Disk Access (TCC).
enum FullDiskAccessProbe {
    /// Deep link opening System Settings → Privacy & Security → Full Disk Access.
    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    /// Performs a read-only `opendir`/`open` check on TCC-protected paths without reading any user data.
    static func hasFullDiskAccess(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let probeDirs = [
            homeURL.appendingPathComponent("Library/Safari", isDirectory: true),
            homeURL.appendingPathComponent("Library/Mail", isDirectory: true),
        ]
        for dir in probeDirs {
            let result: Bool? = dir.withUnsafeFileSystemRepresentation { cPath in
                guard let cPath else { return nil }
                if let handle = Darwin.opendir(cPath) {
                    Darwin.closedir(handle)
                    return true
                }
                let err = errno
                if err == EPERM || err == EACCES {
                    return false
                }
                return nil
            }
            if let definite = result {
                return definite
            }
        }
        // Fallback if neither Safari nor Mail directories exist on a clean system.
        let tccDB = "/Library/Application Support/com.apple.TCC/TCC.db"
        let fd = Darwin.open(tccDB, O_RDONLY | O_CLOEXEC)
        if fd >= 0 {
            Darwin.close(fd)
            return true
        }
        return false
    }

    /// Opens macOS System Settings directly to the Full Disk Access pane.
    @MainActor
    static func openSettings() {
        NSWorkspace.shared.open(settingsURL)
    }
}

// MARK: - Declarative Cleanup Catalog (Clean + Purge)

/// Declarative rule engine for `Clean` caches/tools and `Purge` multi-workspace project artifacts.
struct CleanupCatalog: Sendable {
    /// Project-type marker files mapped to their rebuildable artifact directory names.
    struct ProjectMarkerRule: Sendable {
        let markerFiles: [String]
        let artifactDirectories: [String]
    }

    static let projectMarkerRules: [ProjectMarkerRule] = [
        ProjectMarkerRule(
            markerFiles: ["package.json"],
            artifactDirectories: ["node_modules", ".next", ".nuxt", "dist", ".turbo"]
        ),
        ProjectMarkerRule(
            markerFiles: ["Cargo.toml"],
            artifactDirectories: ["target"]
        ),
        ProjectMarkerRule(
            markerFiles: ["Package.swift"],
            artifactDirectories: [".build"]
        ),
        ProjectMarkerRule(
            markerFiles: ["pyproject.toml", "requirements.txt"],
            artifactDirectories: [".venv", "__pycache__", ".pytest_cache", ".mypy_cache"]
        ),
        ProjectMarkerRule(
            markerFiles: ["build.gradle", "build.gradle.kts"],
            artifactDirectories: ["build", ".gradle"]
        ),
        ProjectMarkerRule(
            markerFiles: ["Podfile"],
            artifactDirectories: ["Pods"]
        ),
        ProjectMarkerRule(
            markerFiles: ["pubspec.yaml"],
            artifactDirectories: [".dart_tool", "build"]
        ),
    ]

    /// Union of all build-artifact folder names pruned immediately during workspace scanning and source mtime checks.
    static let allPrunedArtifactNames: Set<String> = Set(
        projectMarkerRules.flatMap(\.artifactDirectories)
    )

    private struct DirectoryRule: Sendable {
        let ruleID: String
        let groupKey: CleanupGroupKey
        let title: String
        let relativePaths: [String]
        let risk: CleanupRiskLevel
        let notesKey: String?
    }

    private static let developerDirectoryRules: [DirectoryRule] = [
        DirectoryRule(
            ruleID: "xcode-derived-data",
            groupKey: .developerCaches,
            title: "Xcode DerivedData",
            relativePaths: ["Library/Developer/Xcode/DerivedData"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "xcode-previews",
            groupKey: .developerCaches,
            title: "Xcode Previews",
            relativePaths: ["Library/Developer/Xcode/UserData/Previews/Simulator Devices"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "swiftpm-cache",
            groupKey: .developerCaches,
            title: "SwiftPM Cache",
            relativePaths: ["Library/Caches/org.swift.swiftpm"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "cocoapods-cache",
            groupKey: .developerCaches,
            title: "CocoaPods Cache",
            relativePaths: ["Library/Caches/CocoaPods"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "gradle-cache",
            groupKey: .developerCaches,
            title: "Gradle Cache",
            relativePaths: [".gradle/caches"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "cargo-cache",
            groupKey: .developerCaches,
            title: "Cargo Registry & Git Cache",
            relativePaths: [".cargo/registry/cache", ".cargo/git/db"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "go-build-cache",
            groupKey: .developerCaches,
            title: "Go Build Cache",
            relativePaths: ["Library/Caches/go-build"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "pip-cache",
            groupKey: .developerCaches,
            title: "pip Cache",
            relativePaths: ["Library/Caches/pip"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "uv-cache",
            groupKey: .developerCaches,
            title: "uv Cache",
            relativePaths: ["Library/Caches/uv"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "xcode-archives",
            groupKey: .developerCaches,
            title: "Xcode Archives",
            relativePaths: ["Library/Developer/Xcode/Archives"],
            risk: .cautionData,
            notesKey: "Contains release builds and dSYMs"
        ),
        DirectoryRule(
            ruleID: "xcode-device-support",
            groupKey: .developerCaches,
            title: "iOS DeviceSupport",
            relativePaths: ["Library/Developer/Xcode/iOS DeviceSupport"],
            risk: .cautionData,
            notesKey: "Re-downloaded from connected devices when needed"
        ),
    ]

    private static let browserAndEditorDirectoryRules: [DirectoryRule] = [
        DirectoryRule(
            ruleID: "chrome-cache",
            groupKey: .appAndBrowserCaches,
            title: "Google Chrome Cache",
            relativePaths: ["Library/Caches/Google/Chrome"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "arc-cache",
            groupKey: .appAndBrowserCaches,
            title: "Arc Browser Cache",
            relativePaths: ["Library/Caches/company.thebrowser.Browser"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "brave-cache",
            groupKey: .appAndBrowserCaches,
            title: "Brave Browser Cache",
            relativePaths: ["Library/Caches/BraveSoftware/Brave-Browser"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "edge-cache",
            groupKey: .appAndBrowserCaches,
            title: "Microsoft Edge Cache",
            relativePaths: ["Library/Caches/Microsoft Edge"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "firefox-cache",
            groupKey: .appAndBrowserCaches,
            title: "Firefox Cache",
            relativePaths: ["Library/Caches/Firefox/Profiles"],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "vscode-cache",
            groupKey: .appAndBrowserCaches,
            title: "VS Code Cache",
            relativePaths: [
                "Library/Application Support/Code/CachedData",
                "Library/Application Support/Code/Cache",
            ],
            risk: .safeRebuildable,
            notesKey: nil
        ),
        DirectoryRule(
            ruleID: "cursor-cache",
            groupKey: .appAndBrowserCaches,
            title: "Cursor Cache",
            relativePaths: [
                "Library/Application Support/Cursor/CachedData",
                "Library/Application Support/Cursor/Cache",
            ],
            risk: .safeRebuildable,
            notesKey: nil
        ),
    ]

    /// Cache directory basenames under `~/Library/Caches` already covered by explicit rules or excluded from generic sweeps.
    private static let excludedGenericCacheNames: Set<String> = [
        "org.swift.swiftpm",
        "CocoaPods",
        "go-build",
        "pip",
        "uv",
        "Google",
        "company.thebrowser.Browser",
        "BraveSoftware",
        "Microsoft Edge",
        "Firefox",
        "Homebrew",
        "CloudKit",
        "FamilyCircle",
        "GeoServices",
        "PassKit",
    ]

    let homeURL: URL
    let scanner: FastDiskScanner
    let minimumCandidateBytes: UInt64

    /// Initializes the catalog against `homeURL` (overridable for unit tests) and a shared `FastDiskScanner`.
    init(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        scanner: FastDiskScanner = FastDiskScanner(),
        minimumCandidateBytes: UInt64 = 1_048_576
    ) {
        self.homeURL = homeURL.standardizedFileURL
        self.scanner = scanner
        self.minimumCandidateBytes = minimumCandidateBytes
    }

    // MARK: - Clean Mode Discovery

    /// Scans declarative caches, logs, AI models, and incorporates pre-probed developer tool commands.
    func discoverCleanCandidates(
        whitelistPaths: [String] = [],
        runningBundleIDs: Set<String> = [],
        toolProbes: CleanToolProbeSnapshot = .empty
    ) async -> CleanDiscoveryResult {
        var items: [CleanupCandidateItem] = []
        var inaccessibleCount = 0
        var whitelistedSkipped = 0

        // 1. Developer + browser/editor directory rules.
        for rule in Self.developerDirectoryRules + Self.browserAndEditorDirectoryRules {
            if Task.isCancelled { break }
            let eval = await evaluateDirectoryRule(rule, whitelistPaths: whitelistPaths)
            inaccessibleCount += eval.inaccessibleCount
            whitelistedSkipped += eval.whitelistedCount
            if let item = eval.item {
                items.append(item)
            }
        }

        // 2. Managed developer tool probes (Homebrew, Xcode simulators, JS package managers, Docker).
        items.append(contentsOf: await buildManagedDeveloperToolItems(
            probes: toolProbes,
            whitelistPaths: whitelistPaths
        ))

        // 3. User application logs (~/Library/Logs subentries, excluding Apple logs).
        let logsEval = await evaluateUserLogs(whitelistPaths: whitelistPaths)
        inaccessibleCount += logsEval.inaccessibleCount
        whitelistedSkipped += logsEval.whitelistedCount
        if let logsItem = logsEval.item {
            items.append(logsItem)
        }

        // 4. Safe third-party ~/Library/Caches subentries (excluding Apple & running apps).
        let cachesEval = await evaluateGenericUserCaches(
            whitelistPaths: whitelistPaths,
            runningBundleIDs: runningBundleIDs
        )
        inaccessibleCount += cachesEval.inaccessibleCount
        whitelistedSkipped += cachesEval.whitelistedCount
        items.append(contentsOf: cachesEval.items)

        // 5. Local AI models (cautionData, never auto-selected).
        let aiEval = await evaluateLocalAIModels(
            probes: toolProbes,
            whitelistPaths: whitelistPaths
        )
        inaccessibleCount += aiEval.inaccessibleCount
        whitelistedSkipped += aiEval.whitelistedCount
        items.append(contentsOf: aiEval.items)

        // 6. Trash & Time Machine local snapshots informational item.
        items.append(buildTrashAndSnapshotsItem(probes: toolProbes))

        // Sort inside each group by risk ascending (safe first) then size descending.
        items.sort { lhs, rhs in
            if lhs.groupKey != rhs.groupKey {
                let lhsIdx = CleanupGroupKey.allCases.firstIndex(of: lhs.groupKey) ?? 0
                let rhsIdx = CleanupGroupKey.allCases.firstIndex(of: rhs.groupKey) ?? 0
                return lhsIdx < rhsIdx
            }
            if lhs.risk != rhs.risk {
                return lhs.risk < rhs.risk
            }
            if lhs.estimatedBytes != rhs.estimatedBytes {
                return lhs.estimatedBytes > rhs.estimatedBytes
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }

        return CleanDiscoveryResult(
            items: items,
            inaccessibleDirectoryCount: inaccessibleCount,
            whitelistedSkippedCount: whitelistedSkipped
        )
    }

    // MARK: - Purge Mode Discovery

    /// Scans user-selected workspace roots for project build artifacts, pruning nested dependencies and protecting active repos.
    func discoverProjectArtifacts(
        workspaceRoots: [URL],
        whitelistPaths: [String] = [],
        activeThresholdDays: Int = 7,
        maxDepth: Int = 5,
        now: Date = Date()
    ) async -> PurgeDiscoveryResult {
        var items: [CleanupCandidateItem] = []
        var inaccessibleCount = 0
        var whitelistedSkipped = 0
        var seenProjects = Set<String>()
        let activeCutoff = TimeInterval(max(0, activeThresholdDays) * 86_400)

        for rawRoot in workspaceRoots {
            if Task.isCancelled { break }
            let rootURL = rawRoot.standardizedFileURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir),
                  isDir.boolValue else {
                continue
            }

            var queue: [(url: URL, depth: Int)] = [(rootURL, 0)]
            while !queue.isEmpty {
                if Task.isCancelled { break }
                let current = queue.removeFirst()
                let dirURL = current.url

                if ProtectedPathGuard.isWhitelisted(dirURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                    whitelistedSkipped += 1
                    continue
                }

                let childNames: [String]
                do {
                    childNames = try FileManager.default.contentsOfDirectory(atPath: dirURL.path)
                } catch {
                    let nsError = error as NSError
                    if nsError.domain == NSPOSIXErrorDomain
                        && (nsError.code == Int(EACCES) || nsError.code == Int(EPERM))
                        || nsError.code == NSFileReadNoPermissionError {
                        inaccessibleCount += 1
                    }
                    continue
                }

                let nameSet = Set(childNames)
                let matchedArtifacts = matchingArtifactNames(forDirectoryEntries: nameSet)

                if !matchedArtifacts.isEmpty {
                    var validArtifactURLs: [URL] = []
                    var validArtifactNames: [String] = []
                    for artifactName in matchedArtifacts.sorted() {
                        let artifactURL = dirURL.appendingPathComponent(artifactName, isDirectory: true)
                        if ProtectedPathGuard.isWhitelisted(artifactURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                            whitelistedSkipped += 1
                            continue
                        }
                        guard isRealNonSymlinkDirectory(artifactURL),
                              ProtectedPathGuard.validateForTrash(
                                url: artifactURL,
                                scope: .projectArtifact(workspaceRoot: rootURL),
                                homeURL: homeURL
                              ) else {
                            continue
                        }
                        validArtifactURLs.append(artifactURL)
                        validArtifactNames.append(artifactName)
                    }

                    if !validArtifactURLs.isEmpty, seenProjects.insert(dirURL.path).inserted {
                        var totalBytes: UInt64 = 0
                        var totalItems = 0
                        for artifactURL in validArtifactURLs {
                            let measured = await scanner.measureDirectoryBytes(at: artifactURL)
                            totalBytes = saturatingAdd(totalBytes, measured.allocatedBytes)
                            totalItems += measured.itemCount
                            inaccessibleCount += measured.inaccessibleDirectoryCount
                        }

                        if totalBytes >= minimumCandidateBytes || totalItems > 0 {
                            let latestSourceMod = latestSourceModificationDate(
                                in: dirURL,
                                excluding: Self.allPrunedArtifactNames,
                                maxDepth: 4
                            )
                            let isActive: Bool
                            if let latestSourceMod {
                                isActive = max(0, now.timeIntervalSince(latestSourceMod)) < activeCutoff
                            } else {
                                isActive = false
                            }

                            items.append(CleanupCandidateItem(
                                id: "purge:\(dirURL.path)",
                                ruleID: "project-artifacts",
                                mode: .purge,
                                groupKey: .projectArtifacts,
                                title: dirURL.lastPathComponent,
                                subtitle: validArtifactNames.joined(separator: " · "),
                                primaryURL: validArtifactURLs.first ?? dirURL,
                                relatedURLs: validArtifactURLs,
                                estimatedBytes: totalBytes,
                                itemCount: totalItems,
                                lastModifiedAt: latestSourceMod,
                                risk: .safeRebuildable,
                                strategy: .moveToTrash(urls: validArtifactURLs, kind: .rebuildableDirectory),
                                isProtectedActive: isActive,
                                notesKey: dirURL.path
                            ))
                        }
                    }
                }

                // Recurse into non-artifact, non-VCS subdirectories up to maxDepth (never recurse into node_modules/target/etc.).
                guard current.depth < maxDepth else { continue }
                for name in childNames {
                    if name.hasPrefix(".") || Self.allPrunedArtifactNames.contains(name) {
                        continue
                    }
                    let subURL = dirURL.appendingPathComponent(name, isDirectory: true)
                    guard isRealNonSymlinkDirectory(subURL) else { continue }
                    // Skip .app / package bundles inside workspaces.
                    if name.hasSuffix(".app") || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") {
                        continue
                    }
                    queue.append((subURL, current.depth + 1))
                }
            }
        }

        items.sort { lhs, rhs in
            if lhs.estimatedBytes != rhs.estimatedBytes {
                return lhs.estimatedBytes > rhs.estimatedBytes
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }

        return PurgeDiscoveryResult(
            items: items,
            inaccessibleDirectoryCount: inaccessibleCount,
            whitelistedSkippedCount: whitelistedSkipped
        )
    }

    // MARK: - Private Clean Discovery Helpers

    private func evaluateDirectoryRule(
        _ rule: DirectoryRule,
        whitelistPaths: [String]
    ) async -> (item: CleanupCandidateItem?, inaccessibleCount: Int, whitelistedCount: Int) {
        var validURLs: [URL] = []
        var totalBytes: UInt64 = 0
        var totalItems = 0
        var latestMod: Date?
        var inaccessible = 0
        var whitelisted = 0

        for relPath in rule.relativePaths {
            let targetURL = homeURL.appendingPathComponent(relPath, isDirectory: true)
            guard isRealNonSymlinkDirectory(targetURL) else { continue }
            if ProtectedPathGuard.isWhitelisted(targetURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                whitelisted += 1
                continue
            }
            let measured = await scanner.measureDirectoryBytes(at: targetURL)
            inaccessible += measured.inaccessibleDirectoryCount
            guard measured.itemCount > 0 else { continue }
            validURLs.append(targetURL)
            totalBytes = saturatingAdd(totalBytes, measured.allocatedBytes)
            totalItems += measured.itemCount
            if let mod = measured.latestModifiedAt {
                if let current = latestMod {
                    if mod > current { latestMod = mod }
                } else {
                    latestMod = mod
                }
            }
        }

        guard !validURLs.isEmpty, totalBytes >= minimumCandidateBytes else {
            return (nil, inaccessible, whitelisted)
        }

        let displayPath = abbreviatedDisplayPath(validURLs[0])
        let item = CleanupCandidateItem(
            id: "clean:\(rule.ruleID)",
            ruleID: rule.ruleID,
            mode: .clean,
            groupKey: rule.groupKey,
            title: rule.title,
            subtitle: displayPath,
            primaryURL: validURLs[0],
            relatedURLs: validURLs,
            estimatedBytes: totalBytes,
            itemCount: totalItems,
            lastModifiedAt: latestMod,
            risk: rule.risk,
            strategy: .moveToTrash(urls: validURLs, kind: .directoryContentsOnly),
            isProtectedActive: false,
            notesKey: rule.notesKey
        )
        return (item, inaccessible, whitelisted)
    }

    private func buildManagedDeveloperToolItems(
        probes: CleanToolProbeSnapshot,
        whitelistPaths: [String]
    ) async -> [CleanupCandidateItem] {
        var result: [CleanupCandidateItem] = []

        if probes.unavailableSimulatorCount > 0 {
            let cmd = ManagedCleanupCommand.xcodeUnavailableSimulators
            result.append(CleanupCandidateItem(
                id: "clean:cmd-simctl-unavailable",
                ruleID: "xcode-unavailable-simulators",
                mode: .clean,
                groupKey: .developerCaches,
                title: "Unavailable iOS Simulators",
                subtitle: cmd.commandPreview,
                primaryURL: nil,
                relatedURLs: [],
                estimatedBytes: probes.unavailableSimulatorBytes,
                itemCount: probes.unavailableSimulatorCount,
                lastModifiedAt: nil,
                risk: cmd.risk,
                strategy: .managedCommand(cmd),
                isProtectedActive: false,
                notesKey: nil
            ))
        }

        if probes.homebrewAvailable && probes.homebrewCacheBytes >= minimumCandidateBytes {
            let cmd = ManagedCleanupCommand.homebrewCleanup
            let brewCacheURL = homeURL.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
            if !ProtectedPathGuard.isWhitelisted(brewCacheURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                result.append(CleanupCandidateItem(
                    id: "clean:cmd-homebrew",
                    ruleID: "homebrew-cleanup",
                    mode: .clean,
                    groupKey: .developerCaches,
                    title: "Homebrew Download Cache",
                    subtitle: cmd.commandPreview,
                    primaryURL: FileManager.default.fileExists(atPath: brewCacheURL.path) ? brewCacheURL : nil,
                    relatedURLs: [],
                    estimatedBytes: probes.homebrewCacheBytes,
                    itemCount: 1,
                    lastModifiedAt: nil,
                    risk: cmd.risk,
                    strategy: .managedCommand(cmd),
                    isProtectedActive: false,
                    notesKey: nil
                ))
            }
        }

        let jsToolProbes: [(available: Bool, ruleID: String, title: String, relCachePath: String, command: ManagedCleanupCommand)] = [
            (probes.npmAvailable, "npm-cache", "npm Cache", ".npm/_cacache", .npmCacheClean),
            (probes.pnpmAvailable, "pnpm-store", "pnpm Store", "Library/pnpm/store", .pnpmStorePrune),
            (probes.yarnAvailable, "yarn-cache", "Yarn Cache", "Library/Caches/Yarn", .yarnCacheClean),
            (probes.bunAvailable, "bun-cache", "Bun Cache", ".bun/install/cache", .bunCacheClean),
        ]

        for probe in jsToolProbes {
            let cacheURL = homeURL.appendingPathComponent(probe.relCachePath, isDirectory: true)
            guard isRealNonSymlinkDirectory(cacheURL),
                  !ProtectedPathGuard.isWhitelisted(cacheURL, whitelistPaths: whitelistPaths, homeURL: homeURL) else {
                continue
            }
            let measured = await scanner.measureDirectoryBytes(at: cacheURL)
            guard measured.itemCount > 0, measured.allocatedBytes >= minimumCandidateBytes else { continue }

            let strategy: CleanupExecutionStrategy = probe.available
                ? .managedCommand(probe.command)
                : .moveToTrash(urls: [cacheURL], kind: .directoryContentsOnly)
            let subtitle = probe.available ? probe.command.commandPreview : abbreviatedDisplayPath(cacheURL)
            result.append(CleanupCandidateItem(
                id: "clean:\(probe.ruleID)",
                ruleID: probe.ruleID,
                mode: .clean,
                groupKey: .developerCaches,
                title: probe.title,
                subtitle: subtitle,
                primaryURL: cacheURL,
                relatedURLs: [cacheURL],
                estimatedBytes: measured.allocatedBytes,
                itemCount: measured.itemCount,
                lastModifiedAt: measured.latestModifiedAt,
                risk: .safeRebuildable,
                strategy: strategy,
                isProtectedActive: false,
                notesKey: nil
            ))
        }

        if probes.dockerBuilderReclaimableBytes >= minimumCandidateBytes {
            let cmd = ManagedCleanupCommand.dockerBuilderPrune
            result.append(CleanupCandidateItem(
                id: "clean:cmd-docker-builder",
                ruleID: "docker-builder-prune",
                mode: .clean,
                groupKey: .developerCaches,
                title: "Docker Build Cache",
                subtitle: cmd.commandPreview,
                primaryURL: nil,
                relatedURLs: [],
                estimatedBytes: probes.dockerBuilderReclaimableBytes,
                itemCount: 1,
                lastModifiedAt: nil,
                risk: cmd.risk,
                strategy: .managedCommand(cmd),
                isProtectedActive: false,
                notesKey: "Requires Docker daemon running"
            ))
        }

        if probes.dockerImagesReclaimableBytes >= minimumCandidateBytes {
            let cmd = ManagedCleanupCommand.dockerDanglingImagesPrune
            result.append(CleanupCandidateItem(
                id: "clean:cmd-docker-images",
                ruleID: "docker-dangling-images",
                mode: .clean,
                groupKey: .developerCaches,
                title: "Docker Dangling Images",
                subtitle: cmd.commandPreview,
                primaryURL: nil,
                relatedURLs: [],
                estimatedBytes: probes.dockerImagesReclaimableBytes,
                itemCount: 1,
                lastModifiedAt: nil,
                risk: cmd.risk,
                strategy: .managedCommand(cmd),
                isProtectedActive: false,
                notesKey: "Removes unused untagged images"
            ))
        }

        return result
    }

    private func evaluateUserLogs(
        whitelistPaths: [String]
    ) async -> (item: CleanupCandidateItem?, inaccessibleCount: Int, whitelistedCount: Int) {
        let logsRoot = homeURL.appendingPathComponent("Library/Logs", isDirectory: true)
        guard isRealNonSymlinkDirectory(logsRoot) else {
            return (nil, 0, 0)
        }
        if ProtectedPathGuard.isWhitelisted(logsRoot, whitelistPaths: whitelistPaths, homeURL: homeURL) {
            return (nil, 0, 1)
        }

        guard let names = try? FileManager.default.contentsOfDirectory(atPath: logsRoot.path) else {
            return (nil, 1, 0)
        }

        var safeChildren: [URL] = []
        var totalBytes: UInt64 = 0
        var totalItems = 0
        var inaccessible = 0
        var whitelisted = 0
        var latestMod: Date?

        for name in names {
            if name.hasPrefix(".") || name.lowercased().hasPrefix("com.apple.") || name == "DiagnosticReports" {
                continue
            }
            let childURL = logsRoot.appendingPathComponent(name)
            if ProtectedPathGuard.isWhitelisted(childURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                whitelisted += 1
                continue
            }
            guard ProtectedPathGuard.validateForTrash(
                url: childURL,
                scope: .catalogRule(allowedParents: [logsRoot]),
                homeURL: homeURL
            ) else {
                continue
            }
            let measured = await scanner.measureDirectoryBytes(at: childURL)
            inaccessible += measured.inaccessibleDirectoryCount
            guard measured.itemCount > 0 else { continue }
            safeChildren.append(childURL)
            totalBytes = saturatingAdd(totalBytes, measured.allocatedBytes)
            totalItems += measured.itemCount
            if let mod = measured.latestModifiedAt {
                if let current = latestMod {
                    if mod > current { latestMod = mod }
                } else {
                    latestMod = mod
                }
            }
        }

        guard !safeChildren.isEmpty, totalBytes >= minimumCandidateBytes else {
            return (nil, inaccessible, whitelisted)
        }

        let item = CleanupCandidateItem(
            id: "clean:user-logs",
            ruleID: "user-logs",
            mode: .clean,
            groupKey: .appAndBrowserCaches,
            title: "Application Logs",
            subtitle: abbreviatedDisplayPath(logsRoot),
            primaryURL: logsRoot,
            relatedURLs: safeChildren,
            estimatedBytes: totalBytes,
            itemCount: totalItems,
            lastModifiedAt: latestMod,
            risk: .safeRebuildable,
            strategy: .moveToTrash(urls: safeChildren, kind: .rebuildableDirectory),
            isProtectedActive: false,
            notesKey: nil
        )
        return (item, inaccessible, whitelisted)
    }

    private func evaluateGenericUserCaches(
        whitelistPaths: [String],
        runningBundleIDs: Set<String>
    ) async -> (items: [CleanupCandidateItem], inaccessibleCount: Int, whitelistedCount: Int) {
        let cachesRoot = homeURL.appendingPathComponent("Library/Caches", isDirectory: true)
        guard isRealNonSymlinkDirectory(cachesRoot) else {
            return ([], 0, 0)
        }
        if ProtectedPathGuard.isWhitelisted(cachesRoot, whitelistPaths: whitelistPaths, homeURL: homeURL) {
            return ([], 0, 1)
        }

        guard let names = try? FileManager.default.contentsOfDirectory(atPath: cachesRoot.path) else {
            return ([], 1, 0)
        }

        var discovered: [CleanupCandidateItem] = []
        var inaccessible = 0
        var whitelisted = 0
        let lowerRunning = Set(runningBundleIDs.map { $0.lowercased() })

        for name in names {
            if Task.isCancelled { break }
            let lower = name.lowercased()
            if name.hasPrefix(".")
                || lower.hasPrefix("com.apple.")
                || lower.hasPrefix("apple")
                || lower == "com.swnb.lynxbar"
                || Self.excludedGenericCacheNames.contains(name)
                || lowerRunning.contains(lower) {
                continue
            }

            let childURL = cachesRoot.appendingPathComponent(name, isDirectory: true)
            guard isRealNonSymlinkDirectory(childURL) else { continue }
            if ProtectedPathGuard.isWhitelisted(childURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                whitelisted += 1
                continue
            }
            guard ProtectedPathGuard.validateForTrash(
                url: childURL,
                scope: .catalogRule(allowedParents: [cachesRoot]),
                homeURL: homeURL
            ) else {
                continue
            }

            let measured = await scanner.measureDirectoryBytes(at: childURL)
            inaccessible += measured.inaccessibleDirectoryCount
            guard measured.itemCount > 0, measured.allocatedBytes >= minimumCandidateBytes else {
                continue
            }

            discovered.append(CleanupCandidateItem(
                id: "clean:cache:\(name)",
                ruleID: "generic-user-cache",
                mode: .clean,
                groupKey: .appAndBrowserCaches,
                title: name,
                subtitle: abbreviatedDisplayPath(childURL),
                primaryURL: childURL,
                relatedURLs: [childURL],
                estimatedBytes: measured.allocatedBytes,
                itemCount: measured.itemCount,
                lastModifiedAt: measured.latestModifiedAt,
                risk: .safeRebuildable,
                strategy: .moveToTrash(urls: [childURL], kind: .rebuildableDirectory),
                isProtectedActive: false,
                notesKey: nil
            ))
        }

        discovered.sort { $0.estimatedBytes > $1.estimatedBytes }
        // Keep the list concise (top 15 largest third-party app caches).
        return (Array(discovered.prefix(15)), inaccessible, whitelisted)
    }

    private func evaluateLocalAIModels(
        probes: CleanToolProbeSnapshot,
        whitelistPaths: [String]
    ) async -> (items: [CleanupCandidateItem], inaccessibleCount: Int, whitelistedCount: Int) {
        var items: [CleanupCandidateItem] = []
        var inaccessible = 0
        var whitelisted = 0

        if !probes.ollamaModels.isEmpty {
            for model in probes.ollamaModels {
                guard let validName = ManagedCleanupCommand.validatedOllamaModelName(model.name) else {
                    continue
                }
                let cmd = ManagedCleanupCommand.ollamaRemoveModel(validName)
                items.append(CleanupCandidateItem(
                    id: "clean:ollama:\(validName)",
                    ruleID: "ollama-model",
                    mode: .clean,
                    groupKey: .localAIModels,
                    title: "Ollama · \(validName)",
                    subtitle: cmd.commandPreview,
                    primaryURL: nil,
                    relatedURLs: [],
                    estimatedBytes: model.bytes,
                    itemCount: 1,
                    lastModifiedAt: nil,
                    risk: .cautionData,
                    strategy: .managedCommand(cmd),
                    isProtectedActive: false,
                    notesKey: "Downloaded model weights require re-downloading if removed"
                ))
            }
        } else {
            let ollamaModelsDir = homeURL.appendingPathComponent(".ollama/models", isDirectory: true)
            if isRealNonSymlinkDirectory(ollamaModelsDir) {
                if ProtectedPathGuard.isWhitelisted(ollamaModelsDir, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                    whitelisted += 1
                } else {
                    let measured = await scanner.measureDirectoryBytes(at: ollamaModelsDir)
                    inaccessible += measured.inaccessibleDirectoryCount
                    if measured.itemCount > 0, measured.allocatedBytes >= minimumCandidateBytes {
                        items.append(CleanupCandidateItem(
                            id: "clean:ollama-models-dir",
                            ruleID: "ollama-models-dir",
                            mode: .clean,
                            groupKey: .localAIModels,
                            title: "Ollama Models",
                            subtitle: abbreviatedDisplayPath(ollamaModelsDir),
                            primaryURL: ollamaModelsDir,
                            relatedURLs: [ollamaModelsDir],
                            estimatedBytes: measured.allocatedBytes,
                            itemCount: measured.itemCount,
                            lastModifiedAt: measured.latestModifiedAt,
                            risk: .cautionData,
                            strategy: .moveToTrash(urls: [ollamaModelsDir], kind: .directoryContentsOnly),
                            isProtectedActive: false,
                            notesKey: "Downloaded model weights require re-downloading if removed"
                        ))
                    }
                }
            }
        }

        let hfHubDir = homeURL.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        if isRealNonSymlinkDirectory(hfHubDir) {
            if ProtectedPathGuard.isWhitelisted(hfHubDir, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                whitelisted += 1
            } else {
                let measured = await scanner.measureDirectoryBytes(at: hfHubDir)
                inaccessible += measured.inaccessibleDirectoryCount
                if measured.itemCount > 0, measured.allocatedBytes >= minimumCandidateBytes {
                    items.append(CleanupCandidateItem(
                        id: "clean:huggingface-hub",
                        ruleID: "huggingface-hub",
                        mode: .clean,
                        groupKey: .localAIModels,
                        title: "HuggingFace Hub Cache",
                        subtitle: abbreviatedDisplayPath(hfHubDir),
                        primaryURL: hfHubDir,
                        relatedURLs: [hfHubDir],
                        estimatedBytes: measured.allocatedBytes,
                        itemCount: measured.itemCount,
                        lastModifiedAt: measured.latestModifiedAt,
                        risk: .cautionData,
                        strategy: .moveToTrash(urls: [hfHubDir], kind: .directoryContentsOnly),
                        isProtectedActive: false,
                        notesKey: "Cached HuggingFace checkpoints"
                    ))
                }
            }
        }

        return (items, inaccessible, whitelisted)
    }

    private func buildTrashAndSnapshotsItem(probes: CleanToolProbeSnapshot) -> CleanupCandidateItem {
        let count = probes.localSnapshotTimestamps.count
        let subtitle: String
        if count == 0 {
            subtitle = NSLocalizedString(
                "No Time Machine local snapshots detected · APFS purgeable space is reclaimed automatically by macOS",
                comment: ""
            )
        } else if count == 1 {
            subtitle = String(
                format: NSLocalizedString(
                    "1 Time Machine local snapshot (%@) · macOS reclaims snapshots automatically when free space is low",
                    comment: ""
                ),
                probes.localSnapshotTimestamps[0]
            )
        } else {
            subtitle = String(
                format: NSLocalizedString(
                    "%lld Time Machine local snapshots · macOS reclaims snapshots automatically when free space is low",
                    comment: ""
                ),
                Int64(count)
            )
        }

        return CleanupCandidateItem(
            id: "clean:info-trash-snapshots",
            ruleID: "trash-and-snapshots-info",
            mode: .clean,
            groupKey: .trashAndSnapshots,
            title: "Time Machine Snapshots & Purgeable Space",
            subtitle: subtitle,
            primaryURL: nil,
            relatedURLs: [],
            estimatedBytes: 0,
            itemCount: count,
            lastModifiedAt: nil,
            risk: .safeRebuildable,
            strategy: .informationalOnly,
            isProtectedActive: false,
            notesKey: "Empty Trash in Finder to immediately free trashed items"
        )
    }

    // MARK: - Purge Helpers

    private func matchingArtifactNames(forDirectoryEntries entries: Set<String>) -> Set<String> {
        var matched = Set<String>()
        for rule in Self.projectMarkerRules {
            let hasMarker = rule.markerFiles.contains { entries.contains($0) }
            guard hasMarker else { continue }
            for artifact in rule.artifactDirectories where entries.contains(artifact) {
                matched.insert(artifact)
            }
        }
        return matched
    }

    /// Computes the newest source-file modification time inside a project root, ignoring build artifacts and `.git`.
    private func latestSourceModificationDate(
        in projectRoot: URL,
        excluding excludedDirNames: Set<String>,
        maxDepth: Int
    ) -> Date? {
        var latest: Date?
        var queue: [(url: URL, depth: Int)] = [(projectRoot, 0)]

        while !queue.isEmpty {
            let current = queue.removeFirst()
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: current.url.path) else {
                continue
            }
            for name in names {
                if name == ".git" || name == ".hg" || name == ".svn" || excludedDirNames.contains(name) {
                    continue
                }
                let childURL = current.url.appendingPathComponent(name)
                var st = stat()
                let rc = childURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
                    guard let cPath else { return -1 }
                    return Darwin.lstat(cPath, &st)
                }
                guard rc == 0 else { continue }
                let type = st.st_mode & S_IFMT
                if type == S_IFLNK { continue }
                if type == S_IFREG {
                    let mod = Date(
                        timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                            + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
                    )
                    if let existing = latest {
                        if mod > existing { latest = mod }
                    } else {
                        latest = mod
                    }
                } else if type == S_IFDIR, current.depth < maxDepth, !name.hasPrefix(".") {
                    queue.append((childURL, current.depth + 1))
                }
            }
        }
        return latest
    }

    private func isRealNonSymlinkDirectory(_ url: URL) -> Bool {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &st)
        }
        return rc == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private func abbreviatedDisplayPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let homePath = homeURL.path
        if path == homePath {
            return "~"
        }
        if path.hasPrefix(homePath + "/") {
            return "~" + String(path.dropFirst(homePath.count))
        }
        return path
    }

    private func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }
}
