import AppKit
import Darwin
import Foundation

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

        var st = stat()
        let lstatRC = standardized.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &st)
        }
        guard lstatRC == 0, (st.st_mode & S_IFMT) != S_IFLNK else {
            return false
        }

        guard let resolvedPath = realPath(of: standardized) else { return false }
        let resolvedURL = URL(fileURLWithPath: resolvedPath)
        guard !isProtectedPath(standardized, homeURL: homeURL),
              !isProtectedPath(resolvedURL, homeURL: homeURL) else {
            return false
        }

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
        let appleGroupPrefix = join(homePath, "Library/Group Containers/group.com.apple.")
        return path.lowercased().hasPrefix(appleGroupPrefix.lowercased())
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
        realPath(of: url) ?? url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func caseInsensitiveEqual(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    private static func isPath(_ candidate: String, sameOrDescendantOf parent: String) -> Bool {
        caseInsensitiveEqual(candidate, parent) || isPath(candidate, strictDescendantOf: parent)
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
        base == "/" ? "/" + relative : base + "/" + relative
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
