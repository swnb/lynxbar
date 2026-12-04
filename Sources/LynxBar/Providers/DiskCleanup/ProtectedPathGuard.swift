import AppKit
import Darwin
import Foundation

// MARK: - Protected Path Guard

/// Scope context under which a URL is validated prior to any Trash operation.
enum TrashValidationScope: Sendable, Equatable {
    case catalogRule(allowedParents: [URL])
    case projectArtifact(workspaceRoot: URL)
    case analyzeSelection(scanRoot: URL)
    case appUninstall(bundleURL: URL, bundleID: String, appDisplayName: String? = nil)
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
        "/Library/Keychains",
        "/Library/Security",
        "/Library/LaunchDaemons",
        "/Library/LaunchAgents",
        "/Library/Extensions",
        "/Library/Application Support/com.apple.TCC",
        "/private/var/db",
        "/var/db",
        "/private/var/vm",
        "/var/vm",
        "/private/var/root",
        "/var/root",
        "/private/var/protected",
        "/var/protected",
    ]

    /// System container roots that may never be trashed themselves.
    private static let protectedExactSystemPaths: [String] = [
        "/",
        "/Applications",
        "/Library",
        "/Users",
        "/private",
        "/private/var",
        "/var",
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
        "Library/Accounts",
        "Library/Cookies",
        "Library/Passwords",
        "Library/Mail",
        "Library/Messages",
        "Library/Photos",
        "Library/Safari",
        "Library/Mobile Documents",
        "Library/CloudStorage",
        "Library/Application Support/AddressBook",
        "Library/Application Support/MobileSync",
        "Library/Application Support/CloudDocs",
    ]

    /// Home-relative root folders that may never be trashed as a whole (individual non-protected children may be allowed by scope).
    private static let protectedHomeRelativeExactRoots: [String] = [
        "",
        "Library",
        "Library/Application Support",
        "Library/Caches",
        "Library/Containers",
        "Library/Group Containers",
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

    /// Abbreviates paths under `homeURL` with a leading `~`, returning `"~"` for `homeURL` itself.
    static func abbreviatedPath(
        _ rawPath: String,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let homePath = homeURL.standardizedFileURL.path
        if caseInsensitiveEqual(path, homePath) {
            return "~"
        }
        if let range = path.range(of: homePath + "/", options: [.anchored, .caseInsensitive]) {
            return "~/" + String(path[range.upperBound...])
        }
        return path
    }

    /// Returns `true` if `url` itself or any protected ancestor forbids trashing `url`.
    static func isProtectedPath(
        _ url: URL,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let rawPath = url.path
        let standardized = url.standardizedFileURL
        let canonical = standardized.resolvingSymlinksInPath()
        let real = realPath(of: url)
        let homeStandard = homeURL.standardizedFileURL
        let homeCanonical = homeStandard.resolvingSymlinksInPath()

        if isProtectedSinglePath(rawPath, homePath: homeStandard.path)
            || isProtectedSinglePath(standardized.path, homePath: homeStandard.path)
            || isProtectedSinglePath(canonical.path, homePath: homeCanonical.path)
            || isProtectedSinglePath(canonical.path, homePath: homeStandard.path) {
            return true
        }
        if let real {
            return isProtectedSinglePath(real, homePath: homeCanonical.path)
                || isProtectedSinglePath(real, homePath: homeStandard.path)
        }
        return false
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
                isVerifiedInsideScope(
                    url: standardized,
                    resolvedPath: resolvedPath,
                    scopeBase: parent,
                    allowEqual: true
                )
            }

        case .projectArtifact(let workspaceRoot):
            return isVerifiedInsideScope(
                url: standardized,
                resolvedPath: resolvedPath,
                scopeBase: workspaceRoot,
                allowEqual: false
            )

        case .analyzeSelection(let scanRoot):
            return isVerifiedInsideScope(
                url: standardized,
                resolvedPath: resolvedPath,
                scopeBase: scanRoot,
                allowEqual: false
            )

        case .appUninstall(let bundleURL, let bundleID, let appDisplayName):
            guard let validBundleID = AppUninstallInspector.validatedBundleIdentifier(bundleID),
                  let bundleReal = verifiedNonSymlinkDirectoryRealPath(for: bundleURL) else {
                return false
            }
            guard bundleURL.standardizedFileURL.pathExtension.lowercased() == "app",
                  URL(fileURLWithPath: bundleReal).pathExtension.lowercased() == "app" else {
                return false
            }
            let systemApps = URL(fileURLWithPath: "/Applications", isDirectory: true)
            let userApps = homeURL.standardizedFileURL.appendingPathComponent("Applications", isDirectory: true)
            let bundleInAllowedApps = isVerifiedInsideScope(
                url: bundleURL,
                resolvedPath: bundleReal,
                scopeBase: systemApps,
                allowEqual: false
            ) || isVerifiedInsideScope(
                url: bundleURL,
                resolvedPath: bundleReal,
                scopeBase: userApps,
                allowEqual: false
            )
            guard bundleInAllowedApps else { return false }

            if caseInsensitiveEqual(resolvedPath, bundleReal) {
                return isVerifiedInsideScope(
                    url: standardized,
                    resolvedPath: resolvedPath,
                    scopeBase: systemApps,
                    allowEqual: false
                ) || isVerifiedInsideScope(
                    url: standardized,
                    resolvedPath: resolvedPath,
                    scopeBase: userApps,
                    allowEqual: false
                )
            }

            let lowerBundle = validBundleID.lowercased()
            let lowerDisplay = appDisplayName
                .flatMap { AppUninstallInspector.validatedSafeDisplayName($0) }?
                .lowercased()

            for rel in uninstallLibrarySubdirectories {
                let libSubdir = homeURL.standardizedFileURL.appendingPathComponent(rel, isDirectory: true)
                guard let libSubdirReal = verifiedNonSymlinkDirectoryRealPath(for: libSubdir),
                      isVerifiedInsideScope(
                          url: standardized,
                          resolvedPath: resolvedPath,
                          scopeBase: libSubdir,
                          allowEqual: false
                      ),
                      let relComponents = relativePathComponents(of: resolvedPath, under: libSubdirReal),
                      let topComponent = relComponents.first else {
                    continue
                }
                let lowerTop = topComponent.lowercased()
                if lowerTop.hasPrefix("com.apple.") || lowerTop == AppUninstallInspector.selfBundleID {
                    return false
                }
                if matchesUninstallTopComponent(
                    lowerTop,
                    inLibraryRelativeDir: rel,
                    lowerBundleID: lowerBundle,
                    lowerSafeDisplayName: lowerDisplay
                ) {
                    return true
                }
            }
            return false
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
        if isPath(path, strictDescendantOf: "/Users")
            && !isPath(path, sameOrDescendantOf: homePath) {
            return true
        }
        let appleGroupPrefix = join(homePath, "Library/Group Containers/group.com.apple.")
        return path.lowercased().hasPrefix(appleGroupPrefix.lowercased())
    }

    /// Confirms that `baseURL` exists as a real non-symlink directory (`lstat`) and returns its canonical `realpath`.
    private static func verifiedNonSymlinkDirectoryRealPath(for baseURL: URL) -> String? {
        let standardizedBase = baseURL.standardizedFileURL
        var st = stat()
        let rc = standardizedBase.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &st)
        }
        guard rc == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return realPath(of: standardizedBase)
    }

    /// Verifies that `scopeBase` is an existing non-symlink directory and that `url` lies within it with no symlink ancestors.
    private static func isVerifiedInsideScope(
        url: URL,
        resolvedPath: String,
        scopeBase: URL,
        allowEqual: Bool
    ) -> Bool {
        guard let baseReal = verifiedNonSymlinkDirectoryRealPath(for: scopeBase) else {
            return false
        }
        let withinReal = allowEqual
            ? isPath(resolvedPath, sameOrDescendantOf: baseReal)
            : isPath(resolvedPath, strictDescendantOf: baseReal)
        guard withinReal else {
            return false
        }
        if caseInsensitiveEqual(resolvedPath, baseReal) {
            return allowEqual
        }
        guard let relComponents = relativePathComponents(of: resolvedPath, under: baseReal) else {
            return false
        }

        let standardized = url.standardizedFileURL
        let rawComponents = standardized.pathComponents.filter { $0 != "/" }
        guard rawComponents.count >= relComponents.count else {
            return false
        }
        let trailingComponents = Array(rawComponents.suffix(relComponents.count))
        for (lhs, rhs) in zip(trailingComponents, relComponents) {
            if !caseInsensitiveEqual(lhs, rhs) {
                return false
            }
        }

        var basePrefixURL = standardized
        for _ in 0..<relComponents.count {
            basePrefixURL.deleteLastPathComponent()
        }
        guard let prefixReal = verifiedNonSymlinkDirectoryRealPath(for: basePrefixURL),
              caseInsensitiveEqual(prefixReal, baseReal) else {
            return false
        }

        var cursorURL = basePrefixURL
        for component in trailingComponents {
            cursorURL.appendPathComponent(component)
            var compStat = stat()
            let rc = cursorURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
                guard let cPath else { return -1 }
                return Darwin.lstat(cPath, &compStat)
            }
            guard rc == 0, (compStat.st_mode & S_IFMT) != S_IFLNK else {
                return false
            }
        }
        return true
    }

    private static func relativePathComponents(of candidate: String, under parent: String) -> [String]? {
        let prefix = parent == "/" ? "/" : (parent.hasSuffix("/") ? parent : parent + "/")
        guard let range = candidate.range(of: prefix, options: [.anchored, .caseInsensitive]) else {
            return nil
        }
        let remainder = candidate[range.upperBound...]
        let components = remainder.split(separator: "/").map(String.init)
        return components.isEmpty ? nil : components
    }

    private static func matchesUninstallTopComponent(
        _ lowerTop: String,
        inLibraryRelativeDir rel: String,
        lowerBundleID: String,
        lowerSafeDisplayName: String?
    ) -> Bool {
        switch rel {
        case "Library/Application Support", "Library/Caches", "Library/Logs":
            if lowerTop == lowerBundleID {
                return true
            }
            if let lowerSafeDisplayName, lowerTop == lowerSafeDisplayName {
                return true
            }
            return false
        case "Library/Containers", "Library/WebKit":
            return lowerTop == lowerBundleID
        case "Library/HTTPStorages":
            return lowerTop == lowerBundleID || lowerTop == "\(lowerBundleID).binarycookies"
        case "Library/Preferences":
            return lowerTop == "\(lowerBundleID).plist"
        case "Library/Saved Application State":
            return lowerTop == "\(lowerBundleID).savedstate"
        default:
            return false
        }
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
