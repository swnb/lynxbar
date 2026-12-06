import AppKit
import Combine
import Foundation

/// Activity age filter for `Purge` mode project build artifacts.
enum PurgeActivityFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case over7Days = ">7d"
    case over30Days = ">30d"

    var id: Self { self }
}

/// Sub-view toggle inside `Analyze` mode (`Tree` vs `Large files`).
enum AnalyzeSubView: String, CaseIterable, Identifiable, Sendable {
    case tree = "Tree"
    case largeFiles = "Large files"

    var id: Self { self }
}

/// Live UI execution status for a single task inside an active or finished Studio cleanup batch.
struct StudioLiveTaskState: Identifiable, Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case queued
        case running
        case finished(StudioItemOutcome)
    }

    let id: String
    let title: String
    let estimatedBytes: UInt64
    let isManagedCommand: Bool
    var phase: Phase
    var logLines: [String]
    var exitCode: Int32?
    var duration: TimeInterval
    var trashedCount: Int
    var errorMessage: String?
}

/// Mode-aware bottom action bar selection totals.
struct StudioSelectionSummary: Equatable, Sendable {
    let selectedCount: Int
    let trashBytes: UInt64
    let commandBytes: UInt64
    let hasManagedCommands: Bool

    var totalBytes: UInt64 {
        let (sum, overflow) = trashBytes.addingReportingOverflow(commandBytes)
        return overflow ? UInt64.max : sum
    }
}

/// Unified `@MainActor` ViewModel coordinating the 4-mode Mole-style Disk Cleanup Studio (`Clean` / `Purge` / `Analyze` / `Uninstall`).
@MainActor
final class DiskCleanupStudioViewModel: ObservableObject {
    // MARK: - Top-Level Navigation & Environment State

    @Published var mode: DiskCleanupMode = .clean
    @Published private(set) var primaryDiskName: String = "Macintosh HD"
    @Published private(set) var primaryDiskFreeBytes: UInt64?
    @Published private(set) var hasFullDiskAccess: Bool
    @Published var isFDABannerDismissed = false
    @Published private(set) var whitelistPaths: [String] = []
    @Published private(set) var workspaceRoots: [String] = []

    // MARK: - Mode 1: Clean State

    @Published private(set) var cleanItems: [CleanupCandidateItem] = []
    @Published private(set) var isScanningClean = false
    @Published private(set) var hasScannedClean = false
    @Published private(set) var cleanInaccessibleCount = 0
    @Published var selectedCleanIDs: Set<String> = []
    @Published var expandedCleanGroups: Set<CleanupGroupKey> = [.developerCaches, .appAndBrowserCaches]

    // MARK: - Mode 2: Purge State

    @Published var purgeFilter: PurgeActivityFilter = .all
    @Published private(set) var purgeItems: [CleanupCandidateItem] = []
    @Published private(set) var isScanningPurge = false
    @Published private(set) var hasScannedPurge = false
    @Published private(set) var purgeInaccessibleCount = 0
    @Published var selectedPurgeIDs: Set<String> = []

    // MARK: - Mode 3: Analyze State

    @Published var analyzeSubView: AnalyzeSubView = .tree
    @Published private(set) var analyzeRootURL: URL
    @Published private(set) var analyzeTreeRoot: SpaceTreeNode?
    @Published private(set) var analyzeCurrentDirectoryURL: URL
    @Published private(set) var analyzeLargeFiles: [FastLargeFileEntry] = []
    @Published private(set) var analyzeProgress: FastTreeScanProgress?
    @Published private(set) var isScanningAnalyze = false
    @Published private(set) var hasScannedAnalyze = false
    @Published private(set) var analyzeInaccessibleCount = 0
    @Published private(set) var analyzeErrorMessage: String?
    @Published private(set) var analyzeSnapshotMetadata: AnalyzeSnapshotMetadata?
    @Published var analyzeFocusedRowID: String?
    @Published var selectedAnalyzeIDs: Set<String> = []

    // MARK: - Mode 4: Uninstall State

    @Published private(set) var uninstallApps: [InstalledAppCandidate] = []
    @Published private(set) var isScanningUninstall = false
    @Published private(set) var hasScannedUninstall = false
    @Published var uninstallSearchText: String = "" {
        didSet {
            syncUninstallSelectionToFilter()
        }
    }
    @Published private(set) var selectedUninstallAppID: String?
    @Published var selectedUninstallURLs: Set<URL> = []

    // MARK: - Confirmation, Execution & Post-Clean Verification

    @Published var pendingPlan: PreparedStudioCleanupPlan?
    @Published private(set) var isExecuting = false
    @Published private(set) var showExecutionOverlay = false
    @Published private(set) var activeTaskID: String?
    @Published private(set) var liveTaskStates: [StudioLiveTaskState] = []
    @Published private(set) var lastBatchResult: StudioCleanupBatchResult?
    @Published private(set) var capacityVerification: DiskCapacityVerification?
    @Published var executionErrorMessage: String?

    // MARK: - Dependencies & Active Tasks

    let homeURL: URL
    private let catalog: CleanupCatalog
    private let scanner: FastDiskScanner
    private let snapshotStore: any AnalyzeSnapshotStoring
    private let commandRunner: any CleanupCommandRunning
    private let uninstallInspector: AppUninstallInspector
    private let executor: DiskCleanupExecutor
    private let coordinator: RemediationCoordinator
    private let directoryPicker: any DiskCleanupDirectoryPicking
    private let fileRevealer: any DiskCleanupFileRevealing
    private let settings: Settings
    private let runningBundleIDsProvider: @Sendable () -> Set<String>
    private let runningAppNamesProvider: @Sendable () -> Set<String>
    private let freeSpaceProvider: @Sendable () async -> (name: String, freeBytes: UInt64?)
    private let fullDiskAccessProvider: @Sendable () -> Bool
    private let onCapacityChanged: (@MainActor () -> Void)?
    private let now: @Sendable () -> Date

    /// Saved parent navigation context pushed before drilling into a truncated `Analyze` package or deep subtree.
    private struct AnalyzeParentRootEntry: Equatable {
        let rootURL: URL
        let currentDirectoryURL: URL
        let focusedRowID: String?
    }

    /// Scalar capture metadata retained while an `Analyze` tree is open so post-Trash updates preserve original scan provenance.
    private struct ActiveAnalyzeSnapshotContext: Equatable {
        let capturedWithFullDiskAccess: Bool
        let skippedDatalessCount: Int
        let duration: TimeInterval
        let fsEventID: UInt64?
    }

    private var scanEvidenceVersions: [DiskCleanupMode: UUID] = [:]
    private var executionGeneration = UUID()
    private var analyzeScanGeneration = UUID()
    private var analyzeParentRootStack: [AnalyzeParentRootEntry] = []
    private var activeAnalyzeSnapshotContext: ActiveAnalyzeSnapshotContext?
    private var analyzeTrashabilityCache: [String: Bool] = [:]
    private var activePreparedPlanID: UUID?
    private var cleanScanTask: Task<Void, Never>?
    private var purgeScanTask: Task<Void, Never>?
    private var analyzeScanTask: Task<Void, Never>?
    private var uninstallScanTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var pickerTask: Task<Void, Never>?
    private var executionTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    /// Initializes the Studio ViewModel with injectable scan, snapshot cache, probe, uninstall, and execution dependencies.
    init(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        catalog: CleanupCatalog? = nil,
        scanner: FastDiskScanner = FastDiskScanner(),
        snapshotStore: any AnalyzeSnapshotStoring = AnalyzeSnapshotStore(),
        commandRunner: any CleanupCommandRunning = CleanupCommandRunner(),
        uninstallInspector: AppUninstallInspector? = nil,
        executor: DiskCleanupExecutor,
        coordinator: RemediationCoordinator,
        directoryPicker: any DiskCleanupDirectoryPicking,
        fileRevealer: any DiskCleanupFileRevealing,
        settings: Settings = .shared,
        runningBundleIDsProvider: (@Sendable () -> Set<String>)? = nil,
        runningAppNamesProvider: (@Sendable () -> Set<String>)? = nil,
        freeSpaceProvider: (@Sendable () async -> (name: String, freeBytes: UInt64?))? = nil,
        fullDiskAccessProvider: (@Sendable () -> Bool)? = nil,
        onCapacityChanged: (@MainActor () -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let standardizedHome = homeURL.standardizedFileURL
        self.homeURL = standardizedHome
        self.scanner = scanner
        self.snapshotStore = snapshotStore
        self.catalog = catalog ?? CleanupCatalog(homeURL: standardizedHome, scanner: scanner)
        self.commandRunner = commandRunner
        let injectedBundleProvider = runningBundleIDsProvider != nil
        self.runningBundleIDsProvider = runningBundleIDsProvider ?? {
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        }
        if let runningAppNamesProvider {
            self.runningAppNamesProvider = runningAppNamesProvider
        } else if injectedBundleProvider {
            self.runningAppNamesProvider = { [] }
        } else {
            self.runningAppNamesProvider = {
                var names = Set<String>()
                for app in NSWorkspace.shared.runningApplications {
                    if let localized = app.localizedName, !localized.isEmpty {
                        names.insert(localized)
                    }
                    if let execName = app.executableURL?.lastPathComponent, !execName.isEmpty {
                        names.insert(execName)
                    }
                    if let bundleName = app.bundleURL?.deletingPathExtension().lastPathComponent, !bundleName.isEmpty {
                        names.insert(bundleName)
                    }
                }
                return names
            }
        }
        self.uninstallInspector = uninstallInspector ?? AppUninstallInspector(
            homeURL: standardizedHome,
            scanner: scanner,
            runningBundleIDsProvider: self.runningBundleIDsProvider
        )
        self.executor = executor
        self.coordinator = coordinator
        self.directoryPicker = directoryPicker
        self.fileRevealer = fileRevealer
        self.settings = settings
        self.freeSpaceProvider = freeSpaceProvider ?? {
            await Task.detached(priority: .utility) {
                let snap = DiskProvider.sample()
                let primary = snap.primaryVolume
                return (
                    primary?.name ?? "Macintosh HD",
                    primary?.freeBytes
                )
            }.value
        }
        self.fullDiskAccessProvider = fullDiskAccessProvider ?? {
            FullDiskAccessProbe.hasFullDiskAccess(homeURL: standardizedHome)
        }
        self.onCapacityChanged = onCapacityChanged
        self.now = now

        self.analyzeRootURL = standardizedHome
        self.analyzeCurrentDirectoryURL = standardizedHome
        self.hasFullDiskAccess = self.fullDiskAccessProvider()
        self.whitelistPaths = settings.diskCleanupWhitelistPaths
        self.workspaceRoots = settings.diskCleanupWorkspaceRoots

        settings.$diskCleanupWhitelistPaths
            .sink { [weak self] paths in
                self?.whitelistPaths = paths
            }
            .store(in: &cancellables)
        settings.$diskCleanupWorkspaceRoots
            .sink { [weak self] roots in
                guard let self else { return }
                self.workspaceRoots = roots
                if roots.isEmpty {
                    self.purgeScanTask?.cancel()
                    self.purgeScanTask = nil
                    self.purgeItems = []
                    self.selectedPurgeIDs = []
                    self.hasScannedPurge = false
                    self.isScanningPurge = false
                    self.bumpEvidenceVersion(for: .purge)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Computed Presentation Helpers

    var isCurrentModeScanning: Bool {
        switch mode {
        case .clean: return isScanningClean
        case .purge: return isScanningPurge
        case .analyze: return isScanningAnalyze
        case .uninstall: return isScanningUninstall
        }
    }

    var currentModeInaccessibleCount: Int {
        switch mode {
        case .clean: return cleanInaccessibleCount
        case .purge: return purgeInaccessibleCount
        case .analyze: return analyzeInaccessibleCount
        case .uninstall: return 0
        }
    }

    var shouldShowFDABanner: Bool {
        !hasFullDiskAccess && !isFDABannerDismissed
    }

    /// Clean items grouped by category in canonical display order.
    func cleanItems(in group: CleanupGroupKey) -> [CleanupCandidateItem] {
        cleanItems.filter { $0.groupKey == group }
    }

    /// Total estimated bytes for a `Clean` group.
    func cleanGroupTotalBytes(_ group: CleanupGroupKey) -> UInt64 {
        saturatingSum(cleanItems(in: group).lazy.map(\.estimatedBytes))
    }

    /// Filtered `Purge` items respecting the active age filter (`All` / `>7d` / `>30d`).
    var filteredPurgeItems: [CleanupCandidateItem] {
        let current = now()
        return purgeItems.filter { item in
            switch purgeFilter {
            case .all:
                return true
            case .over7Days:
                guard let mod = item.lastModifiedAt else { return true }
                return current.timeIntervalSince(mod) >= 7 * 86_400
            case .over30Days:
                guard let mod = item.lastModifiedAt else { return true }
                return current.timeIntervalSince(mod) >= 30 * 86_400
            }
        }
    }

    /// Active directory node inside `Analyze` tree view.
    var analyzeCurrentNode: SpaceTreeNode? {
        guard let root = analyzeTreeRoot else { return nil }
        return root.node(at: analyzeCurrentDirectoryURL) ?? root
    }

    /// Breadcrumb chain from `analyzeTreeRoot` down to `analyzeCurrentDirectoryURL`.
    var analyzeBreadcrumbs: [SpaceTreeNode] {
        guard let root = analyzeTreeRoot else { return [] }
        return root.pathChain(to: analyzeCurrentDirectoryURL)
    }

    /// Visible rows in the active `Analyze` subview (`Tree` children or `Large files`).
    var analyzeVisibleTreeChildren: [SpaceTreeNode] {
        analyzeCurrentNode?.children ?? []
    }

    /// Currently focused URL in `Analyze` for Quick Look (`Space`) and Reveal in Finder (`⌘R`).
    var analyzeFocusedURL: URL? {
        guard let focusedID = analyzeFocusedRowID else { return nil }
        if analyzeSubView == .tree {
            return analyzeVisibleTreeChildren.first(where: { $0.id == focusedID })?.url
        }
        return analyzeLargeFiles.first(where: { $0.id == focusedID })?.url
    }

    /// Formats the relative age of an `Analyze` snapshot using the view model's clock.
    func formattedAnalyzeSnapshotAge(for metadata: AnalyzeSnapshotMetadata) -> String {
        AnalyzeSnapshotMetadata.formattedRelativeAge(from: metadata.capturedAt, relativeTo: now())
    }

    /// Third-party apps filtered by `uninstallSearchText`.
    var filteredUninstallApps: [InstalledAppCandidate] {
        let query = uninstallSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return uninstallApps }
        return uninstallApps.filter {
            $0.displayName.lowercased().contains(query) || $0.bundleID.lowercased().contains(query)
        }
    }

    /// Currently inspected third-party app in `Uninstall` mode.
    var selectedUninstallApp: InstalledAppCandidate? {
        if let id = selectedUninstallAppID,
           let match = filteredUninstallApps.first(where: { $0.id == id }) {
            return match
        }
        return filteredUninstallApps.first
    }

    /// Summary of currently selected targets for the bottom action bar.
    var selectionSummary: StudioSelectionSummary {
        switch mode {
        case .clean:
            let chosen = cleanItems.filter { selectedCleanIDs.contains($0.id) && $0.isSelectable }
            var trashBytes: UInt64 = 0
            var commandBytes: UInt64 = 0
            var hasCmd = false
            for item in chosen {
                if item.managedCommand != nil {
                    hasCmd = true
                    commandBytes = saturatingAdd(commandBytes, item.estimatedBytes)
                } else {
                    trashBytes = saturatingAdd(trashBytes, item.estimatedBytes)
                }
            }
            return StudioSelectionSummary(
                selectedCount: chosen.count,
                trashBytes: trashBytes,
                commandBytes: commandBytes,
                hasManagedCommands: hasCmd
            )

        case .purge:
            let chosen = filteredPurgeItems.filter { selectedPurgeIDs.contains($0.id) && $0.isSelectable }
            return StudioSelectionSummary(
                selectedCount: chosen.count,
                trashBytes: saturatingSum(chosen.lazy.map(\.estimatedBytes)),
                commandBytes: 0,
                hasManagedCommands: false
            )

        case .analyze:
            let bytes: UInt64
            let count: Int
            if analyzeSubView == .tree {
                let chosen = analyzeVisibleTreeChildren.filter {
                    selectedAnalyzeIDs.contains($0.id) && canTrashAnalyzeURL($0.url)
                }
                count = chosen.count
                bytes = saturatingSum(chosen.lazy.map(\.allocatedBytes))
            } else {
                let chosen = analyzeLargeFiles.filter {
                    selectedAnalyzeIDs.contains($0.id) && canTrashAnalyzeURL($0.url)
                }
                count = chosen.count
                bytes = saturatingSum(chosen.lazy.map(\.allocatedBytes))
            }
            return StudioSelectionSummary(
                selectedCount: count,
                trashBytes: bytes,
                commandBytes: 0,
                hasManagedCommands: false
            )

        case .uninstall:
            guard let app = selectedUninstallApp, !app.isRunning else {
                return StudioSelectionSummary(selectedCount: 0, trashBytes: 0, commandBytes: 0, hasManagedCommands: false)
            }
            var count = 0
            var bytes: UInt64 = 0
            if selectedUninstallURLs.contains(app.bundleURL) {
                count += 1
                bytes = saturatingAdd(bytes, app.bundleBytes)
            }
            for item in app.relatedItems where selectedUninstallURLs.contains(item.url) {
                count += 1
                bytes = saturatingAdd(bytes, item.allocatedBytes)
            }
            return StudioSelectionSummary(
                selectedCount: count,
                trashBytes: bytes,
                commandBytes: 0,
                hasManagedCommands: false
            )
        }
    }

    // MARK: - Mode Switching & Refresh Lifecycle

    /// Switches active Studio mode, cancels in-flight scans from inactive modes, and starts a scan when needed.
    func switchMode(to newMode: DiskCleanupMode, autoScan: Bool = true) {
        if newMode != .analyze {
            DiskCleanupQuickLookCoordinator.shared.dismissIfVisible()
        }
        cancelScansOutside(mode: newMode)
        mode = newMode
        refreshPrimaryDiskFreeSpace()
        hasFullDiskAccess = fullDiskAccessProvider()

        guard autoScan else { return }
        switch newMode {
        case .clean:
            if !hasScannedClean && !isScanningClean {
                scanClean()
            }
        case .purge:
            if !hasScannedPurge && !isScanningPurge && !workspaceRoots.isEmpty {
                scanPurge()
            }
        case .analyze:
            if !hasScannedAnalyze && !isScanningAnalyze && analyzeScanTask == nil {
                loadAnalyze(at: analyzeRootURL, policy: .cacheFirst())
            }
        case .uninstall:
            if !hasScannedUninstall && !isScanningUninstall {
                scanUninstall()
            }
        }
    }

    /// Cancels in-flight scans belonging to modes other than `activeMode` so tab switching never piles up concurrent workers.
    private func cancelScansOutside(mode activeMode: DiskCleanupMode) {
        if activeMode != .clean, cleanScanTask != nil {
            cleanScanTask?.cancel()
            cleanScanTask = nil
            isScanningClean = false
        }
        if activeMode != .purge, purgeScanTask != nil {
            purgeScanTask?.cancel()
            purgeScanTask = nil
            isScanningPurge = false
        }
        if activeMode != .analyze, analyzeScanTask != nil {
            analyzeScanGeneration = UUID()
            analyzeScanTask?.cancel()
            analyzeScanTask = nil
            isScanningAnalyze = false
            analyzeProgress = nil
        }
        if activeMode != .uninstall, uninstallScanTask != nil {
            uninstallScanTask?.cancel()
            uninstallScanTask = nil
            isScanningUninstall = false
        }
    }

    /// Re-runs the read-only scan for the currently visible mode and refreshes disk capacity & FDA status.
    func refreshCurrentMode() {
        refreshPrimaryDiskFreeSpace()
        hasFullDiskAccess = fullDiskAccessProvider()
        switch mode {
        case .clean:
            scanClean()
        case .purge:
            scanPurge()
        case .analyze:
            loadAnalyze(
                at: analyzeRootURL,
                policy: .forceLive,
                preserveParentStack: !analyzeParentRootStack.isEmpty,
                persistSnapshot: analyzeParentRootStack.isEmpty,
                restoreDirectoryURL: analyzeCurrentDirectoryURL
            )
        case .uninstall:
            scanUninstall()
        }
    }

    /// Refreshes primary volume free capacity shown in the top bar pill.
    func refreshPrimaryDiskFreeSpace() {
        let provider = freeSpaceProvider
        Task { [weak self] in
            let info = await provider()
            guard let self else { return }
            self.primaryDiskName = info.name
            self.primaryDiskFreeBytes = info.freeBytes
        }
    }

    /// Reports whether any scan results (especially the Analyze tree) are currently retained in memory.
    var hasCachedScanData: Bool {
        analyzeTreeRoot != nil
            || !analyzeLargeFiles.isEmpty
            || !cleanItems.isEmpty
            || !purgeItems.isEmpty
            || !uninstallApps.isEmpty
    }

    /// Cancels all in-flight work and drops cached scan trees and item lists so closing the window returns memory immediately.
    func releaseCachedDataOnWindowClose() {
        cancelActiveWork()
        analyzeTreeRoot = nil
        analyzeLargeFiles = []
        analyzeParentRootStack = []
        activeAnalyzeSnapshotContext = nil
        analyzeSnapshotMetadata = nil
        analyzeTrashabilityCache = [:]
        analyzeCurrentDirectoryURL = analyzeRootURL
        analyzeInaccessibleCount = 0
        analyzeErrorMessage = nil
        analyzeFocusedRowID = nil
        selectedAnalyzeIDs = []
        hasScannedAnalyze = false

        cleanItems = []
        cleanInaccessibleCount = 0
        selectedCleanIDs = []
        hasScannedClean = false

        purgeItems = []
        purgeInaccessibleCount = 0
        selectedPurgeIDs = []
        hasScannedPurge = false

        uninstallApps = []
        selectedUninstallAppID = nil
        selectedUninstallURLs = []
        hasScannedUninstall = false
    }

    /// Cancels all in-flight scans, pending plans, pickers, Quick Look, and active execution state.
    func cancelActiveWork() {
        executionGeneration = UUID()
        analyzeScanGeneration = UUID()
        cleanScanTask?.cancel()
        purgeScanTask?.cancel()
        analyzeScanTask?.cancel()
        uninstallScanTask?.cancel()
        prepareTask?.cancel()
        pickerTask?.cancel()
        executionTask?.cancel()
        cleanScanTask = nil
        purgeScanTask = nil
        analyzeScanTask = nil
        uninstallScanTask = nil
        prepareTask = nil
        pickerTask = nil
        executionTask = nil
        cancelPendingPlan()
        DiskCleanupQuickLookCoordinator.shared.dismissIfVisible()
        isScanningClean = false
        isScanningPurge = false
        isScanningAnalyze = false
        isScanningUninstall = false
        analyzeProgress = nil
        isExecuting = false
        showExecutionOverlay = false
        activeTaskID = nil
        liveTaskStates = []
        lastBatchResult = nil
        capacityVerification = nil
    }

    // MARK: - Mode 1: Clean Actions

    /// Runs a read-only dry-run scan across developer caches, app caches, AI models, and developer tool probes.
    func scanClean() {
        cleanScanTask?.cancel()
        isScanningClean = true
        executionErrorMessage = nil
        let whitelist = whitelistPaths
        let running = runningBundleIDsProvider()
        let runningNames = runningAppNamesProvider()
        let catalog = self.catalog
        let runner = self.commandRunner
        let home = self.homeURL
        let scanner = self.scanner

        cleanScanTask = Task { [weak self] in
            async let probes = runner.probeDeveloperTools(homeURL: home, scanner: scanner)
            let resolvedProbes = await probes
            guard !Task.isCancelled else { return }
            let result = await catalog.discoverCleanCandidates(
                whitelistPaths: whitelist,
                runningBundleIDs: running,
                runningAppNames: runningNames,
                toolProbes: resolvedProbes
            )
            guard !Task.isCancelled, let self else { return }
            self.cleanItems = result.items
            self.cleanInaccessibleCount = result.inaccessibleDirectoryCount
            self.hasScannedClean = true
            self.isScanningClean = false
            self.bumpEvidenceVersion(for: .clean)
            // Preserve valid selections; never auto-select caution/review items.
            let validIDs = Set(result.items.filter(\.isSelectable).map(\.id))
            self.selectedCleanIDs = self.selectedCleanIDs.intersection(validIDs)
        }
    }

    /// Toggles selection for a single `Clean` candidate.
    func toggleCleanSelection(_ item: CleanupCandidateItem) {
        guard item.isSelectable else { return }
        if selectedCleanIDs.contains(item.id) {
            selectedCleanIDs.remove(item.id)
        } else {
            selectedCleanIDs.insert(item.id)
        }
    }

    /// Selects or deselects all `.safeRebuildable` items inside `group` (never selects `reviewRequired` or `cautionData`).
    func toggleSelectSafeItems(inGroup group: CleanupGroupKey) {
        let eligibleIDs = Set(cleanItems(in: group).filter(\.isEligibleForBulkSafeSelect).map(\.id))
        guard !eligibleIDs.isEmpty else { return }
        if eligibleIDs.isSubset(of: selectedCleanIDs) {
            selectedCleanIDs.subtract(eligibleIDs)
        } else {
            selectedCleanIDs.formUnion(eligibleIDs)
        }
    }

    /// Toggles collapse/expand state of a `Clean` category group.
    func toggleGroupExpanded(_ group: CleanupGroupKey) {
        if expandedCleanGroups.contains(group) {
            expandedCleanGroups.remove(group)
        } else {
            expandedCleanGroups.insert(group)
        }
    }

    // MARK: - Mode 2: Purge Actions

    /// Opens a folder picker to register a new developer workspace root for `Purge` mode.
    func pickAndAddWorkspaceRoot() {
        guard !isExecuting && !showExecutionOverlay else { return }
        pickerTask?.cancel()
        pickerTask = Task { [weak self] in
            guard let self else { return }
            let url = await self.directoryPicker.chooseDirectory()
            guard !Task.isCancelled, !self.isExecuting, !self.showExecutionOverlay, let url else { return }
            self.addWorkspaceRoot(url)
        }
    }

    /// Scans ephemeral workspace roots for Purge mode (e.g. visual QA) without persisting to `Settings` / `UserDefaults`.
    func scanPurgeEphemeral(roots: [URL]) {
        workspaceRoots = roots.map { $0.standardizedFileURL.path }
        scanPurge()
    }

    /// Adds a workspace root path to `Settings.diskCleanupWorkspaceRoots` and triggers a `Purge` scan.
    func addWorkspaceRoot(_ url: URL) {
        let path = url.standardizedFileURL.path
        var next = settings.diskCleanupWorkspaceRoots
        next.append(path)
        settings.diskCleanupWorkspaceRoots = next
        workspaceRoots = settings.diskCleanupWorkspaceRoots
        scanPurge()
    }

    /// Removes a workspace root path from `Settings.diskCleanupWorkspaceRoots` and rescans remaining workspaces.
    func removeWorkspaceRoot(_ path: String) {
        let next = settings.diskCleanupWorkspaceRoots.filter {
            $0.caseInsensitiveCompare(path) != .orderedSame
        }
        settings.diskCleanupWorkspaceRoots = next
        workspaceRoots = settings.diskCleanupWorkspaceRoots
        if workspaceRoots.isEmpty {
            purgeScanTask?.cancel()
            purgeItems = []
            selectedPurgeIDs = []
            hasScannedPurge = false
            isScanningPurge = false
        } else {
            scanPurge()
        }
    }

    /// Scans all configured workspace roots for project build artifacts (`node_modules`, `target`, `.build`, etc.).
    func scanPurge() {
        purgeScanTask?.cancel()
        let roots = workspaceRoots.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard !roots.isEmpty else {
            purgeItems = []
            selectedPurgeIDs = []
            hasScannedPurge = true
            isScanningPurge = false
            return
        }
        isScanningPurge = true
        executionErrorMessage = nil
        let whitelist = whitelistPaths
        let catalog = self.catalog
        let currentDate = now()

        purgeScanTask = Task { [weak self] in
            let result = await catalog.discoverProjectArtifacts(
                workspaceRoots: roots,
                whitelistPaths: whitelist,
                activeThresholdDays: 7,
                now: currentDate
            )
            guard !Task.isCancelled, let self else { return }
            self.purgeItems = result.items
            self.purgeInaccessibleCount = result.inaccessibleDirectoryCount
            self.hasScannedPurge = true
            self.isScanningPurge = false
            self.bumpEvidenceVersion(for: .purge)
            let validIDs = Set(result.items.map(\.id))
            self.selectedPurgeIDs = self.selectedPurgeIDs.intersection(validIDs)
        }
    }

    /// Toggles selection for a single project artifact entry.
    func togglePurgeSelection(_ item: CleanupCandidateItem) {
        guard item.isSelectable else { return }
        if selectedPurgeIDs.contains(item.id) {
            selectedPurgeIDs.remove(item.id)
        } else {
            selectedPurgeIDs.insert(item.id)
        }
    }

    /// Selects or deselects all dormant (non-active, `>7d` unmodified) projects currently visible in `Purge`.
    func toggleSelectDormantProjects() {
        let dormantIDs = Set(filteredPurgeItems.filter(\.isEligibleForBulkSafeSelect).map(\.id))
        guard !dormantIDs.isEmpty else { return }
        if dormantIDs.isSubset(of: selectedPurgeIDs) {
            selectedPurgeIDs.subtract(dormantIDs)
        } else {
            selectedPurgeIDs.formUnion(dormantIDs)
        }
    }

    // MARK: - Mode 3: Analyze Actions & Keyboard Navigation

    /// Prompts the user to pick a custom directory to analyze with `FastDiskScanner`, preferring any valid disk snapshot first.
    func pickAndScanAnalyzeRoot() {
        guard !isExecuting && !showExecutionOverlay else { return }
        pickerTask?.cancel()
        pickerTask = Task { [weak self] in
            guard let self else { return }
            let url = await self.directoryPicker.chooseDirectory()
            guard !Task.isCancelled, !self.isExecuting, !self.showExecutionOverlay, let url else { return }
            self.selectAnalyzeRoot(url)
        }
    }

    /// Switches the top-level `Analyze` root to `url`, avoiding I/O when already loaded or loading from disk cache first.
    func selectAnalyzeRoot(_ url: URL) {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        if canonical == analyzeRootURL
            && hasScannedAnalyze
            && !isScanningAnalyze
            && analyzeParentRootStack.isEmpty
            && analyzeTreeRoot != nil {
            analyzeCurrentDirectoryURL = canonical
            selectedAnalyzeIDs = []
            analyzeFocusedRowID = analyzeVisibleTreeChildren.first?.id
            return
        }
        loadAnalyze(
            at: canonical,
            policy: .cacheFirst(),
            preserveParentStack: false,
            persistSnapshot: true
        )
    }

    /// Starts a forced live streaming `getattrlistbulk(2)` tree scan rooted at `url`, dropping any prior tree immediately.
    func scanAnalyze(at url: URL, preserveParentStack: Bool = false) {
        loadAnalyze(
            at: url,
            policy: .forceLive,
            preserveParentStack: preserveParentStack,
            persistSnapshot: !preserveParentStack
        )
    }

    /// Loads the `Analyze` directory tree rooted at `url` using either `.cacheFirst` disk snapshots or `.forceLive` scanning.
    func loadAnalyze(
        at url: URL,
        policy: AnalyzeLoadPolicy = .cacheFirst(),
        preserveParentStack: Bool = false,
        persistSnapshot: Bool = true,
        restoreDirectoryURL: URL? = nil,
        restoreFocusedRowID: String? = nil
    ) {
        analyzeScanTask?.cancel()
        let generation = UUID()
        analyzeScanGeneration = generation
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let currentFDA = fullDiskAccessProvider()
        hasFullDiskAccess = currentFDA

        if !preserveParentStack {
            analyzeParentRootStack = []
        }
        analyzeRootURL = canonical
        analyzeErrorMessage = nil
        analyzeProgress = nil
        selectedAnalyzeIDs = []

        if case .forceLive = policy {
            clearActiveAnalyzeTreeForLiveScan(canonicalRoot: canonical)
        }

        let scanner = self.scanner
        let store = self.snapshotStore
        let nowProvider = self.now
        let currentDate = nowProvider()

        analyzeScanTask = Task { [weak self] in
            if case .cacheFirst(let maxAge) = policy {
                if let loaded = await store.load(
                    forRootPath: canonical.path,
                    maxAge: maxAge,
                    now: currentDate
                ) {
                    guard !Task.isCancelled, let self, self.analyzeScanGeneration == generation else { return }
                    let needsFDAUpgrade = !loaded.snapshot.capturedWithFullDiskAccess
                        && currentFDA
                        && loaded.snapshot.result.inaccessibleDirectoryCount > 0
                    if !needsFDAUpgrade {
                        self.applyAnalyzeResult(
                            loaded.snapshot.result,
                            metadata: AnalyzeSnapshotMetadata(
                                capturedAt: loaded.snapshot.capturedAt,
                                isFromDiskCache: true,
                                isPossiblyStale: loaded.isPossiblyStale
                            ),
                            context: ActiveAnalyzeSnapshotContext(
                                capturedWithFullDiskAccess: loaded.snapshot.capturedWithFullDiskAccess,
                                skippedDatalessCount: loaded.snapshot.result.skippedDatalessCount,
                                duration: loaded.snapshot.result.duration,
                                fsEventID: loaded.snapshot.fsEventID
                            ),
                            restoreDirectoryURL: restoreDirectoryURL,
                            restoreFocusedRowID: restoreFocusedRowID
                        )
                        return
                    }
                }

                guard !Task.isCancelled, let self, self.analyzeScanGeneration == generation else { return }
                self.clearActiveAnalyzeTreeForLiveScan(canonicalRoot: canonical)
            }

            do {
                var didComplete = false
                for try await event in scanner.scanTree(at: canonical, now: currentDate) {
                    guard !Task.isCancelled, let self, self.analyzeScanGeneration == generation else { return }
                    switch event {
                    case .progress(let progress):
                        self.analyzeProgress = progress
                    case .completed(let result):
                        didComplete = true
                        let completedAt = nowProvider()
                        if persistSnapshot,
                           let identity = AnalyzeSnapshotStore.readDirectoryIdentity(at: result.rootNode.id) {
                            let snapshot = AnalyzeDiskSnapshot(
                                rootPath: result.rootNode.id,
                                rootDeviceID: identity.deviceID,
                                rootInode: identity.inode,
                                capturedAt: completedAt,
                                capturedWithFullDiskAccess: currentFDA,
                                fsEventID: nil,
                                result: result
                            )
                            await store.save(snapshot, now: completedAt)
                        }
                        guard !Task.isCancelled, self.analyzeScanGeneration == generation else { return }
                        self.applyAnalyzeResult(
                            result,
                            metadata: AnalyzeSnapshotMetadata(
                                capturedAt: completedAt,
                                isFromDiskCache: false,
                                isPossiblyStale: false
                            ),
                            context: ActiveAnalyzeSnapshotContext(
                                capturedWithFullDiskAccess: currentFDA,
                                skippedDatalessCount: result.skippedDatalessCount,
                                duration: result.duration,
                                fsEventID: nil
                            ),
                            restoreDirectoryURL: restoreDirectoryURL,
                            restoreFocusedRowID: restoreFocusedRowID
                        )
                    }
                }
                if !didComplete,
                   !Task.isCancelled,
                   let self,
                   self.analyzeScanGeneration == generation {
                    self.isScanningAnalyze = false
                    self.analyzeProgress = nil
                    self.analyzeScanTask = nil
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.analyzeScanGeneration == generation else { return }
                self.analyzeErrorMessage = error.localizedDescription
                self.isScanningAnalyze = false
                self.analyzeProgress = nil
                self.analyzeScanTask = nil
            }
        }
    }

    /// Releases the prior `Analyze` tree before a live scan begins to avoid 2x peak memory, and marks scanning active.
    private func clearActiveAnalyzeTreeForLiveScan(canonicalRoot: URL) {
        analyzeTreeRoot = nil
        analyzeLargeFiles = []
        analyzeTrashabilityCache = [:]
        analyzeSnapshotMetadata = nil
        activeAnalyzeSnapshotContext = nil
        analyzeInaccessibleCount = 0
        analyzeCurrentDirectoryURL = canonicalRoot
        analyzeFocusedRowID = nil
        hasScannedAnalyze = false
        isScanningAnalyze = true
    }

    /// Populates `Analyze` presentation state from either a validated disk snapshot or a freshly completed live scan.
    private func applyAnalyzeResult(
        _ result: FastTreeScanResult,
        metadata: AnalyzeSnapshotMetadata,
        context: ActiveAnalyzeSnapshotContext,
        restoreDirectoryURL: URL?,
        restoreFocusedRowID: String?
    ) {
        let rootNode = result.rootNode
        let resolvedDirectoryURL: URL
        if let restoreDirectoryURL,
           let matchedNode = rootNode.node(at: restoreDirectoryURL),
           matchedNode.isDirectory {
            resolvedDirectoryURL = matchedNode.url
        } else {
            resolvedDirectoryURL = rootNode.url
        }

        analyzeTreeRoot = rootNode
        analyzeCurrentDirectoryURL = resolvedDirectoryURL
        analyzeLargeFiles = result.largeFiles
        analyzeInaccessibleCount = result.inaccessibleDirectoryCount
        analyzeTrashabilityCache = [:]
        let visibleChildren = analyzeVisibleTreeChildren
        if let restoreFocusedRowID,
           visibleChildren.contains(where: { $0.id == restoreFocusedRowID }) {
            analyzeFocusedRowID = restoreFocusedRowID
        } else {
            analyzeFocusedRowID = visibleChildren.first?.id
        }
        analyzeSnapshotMetadata = metadata
        activeAnalyzeSnapshotContext = context
        analyzeProgress = nil
        hasScannedAnalyze = true
        isScanningAnalyze = false
        analyzeScanTask = nil
        bumpEvidenceVersion(for: .analyze)
    }

    /// Drills into a child directory inside `Analyze` tree view, triggering an ephemeral focused scan when descendants were pruned.
    func drillIntoAnalyzeNode(_ node: SpaceTreeNode) {
        guard node.isDirectory else { return }
        if node.hasUnloadedChildren {
            let entry = AnalyzeParentRootEntry(
                rootURL: analyzeRootURL,
                currentDirectoryURL: analyzeCurrentDirectoryURL,
                focusedRowID: node.id
            )
            if analyzeParentRootStack.last?.rootURL != analyzeRootURL {
                analyzeParentRootStack.append(entry)
            }
            loadAnalyze(
                at: node.url,
                policy: .forceLive,
                preserveParentStack: true,
                persistSnapshot: false
            )
            return
        }
        analyzeCurrentDirectoryURL = node.url
        selectedAnalyzeIDs = []
        analyzeFocusedRowID = node.children.first?.id
    }

    /// Navigates up one directory level inside `Analyze` tree view, restoring the parent root from disk cache when popping a deep drill.
    func navigateAnalyzeParent() {
        let chain = analyzeBreadcrumbs
        if chain.count >= 2 {
            let previousCurrent = chain[chain.count - 1]
            let parent = chain[chain.count - 2]
            analyzeCurrentDirectoryURL = parent.url
            selectedAnalyzeIDs = []
            analyzeFocusedRowID = previousCurrent.id
            return
        }
        if let entry = analyzeParentRootStack.popLast() {
            loadAnalyze(
                at: entry.rootURL,
                policy: .cacheFirst(),
                preserveParentStack: true,
                persistSnapshot: analyzeParentRootStack.isEmpty,
                restoreDirectoryURL: entry.currentDirectoryURL,
                restoreFocusedRowID: entry.focusedRowID
            )
        }
    }

    /// Jumps directly to a breadcrumb node inside `Analyze`.
    func selectAnalyzeBreadcrumb(_ node: SpaceTreeNode) {
        analyzeCurrentDirectoryURL = node.url
        selectedAnalyzeIDs = []
        analyzeFocusedRowID = node.children.first?.id
    }

    /// Moves keyboard focus up or down in the active `Analyze` list (`delta` = `-1` or `+1`).
    func moveAnalyzeFocus(delta: Int) {
        let ids: [String] = analyzeSubView == .tree
            ? analyzeVisibleTreeChildren.map(\.id)
            : analyzeLargeFiles.map(\.id)
        guard !ids.isEmpty else {
            analyzeFocusedRowID = nil
            return
        }
        guard let current = analyzeFocusedRowID,
              let idx = ids.firstIndex(of: current) else {
            analyzeFocusedRowID = delta >= 0 ? ids.first : ids.last
            return
        }
        let nextIndex = min(ids.count - 1, max(0, idx + delta))
        analyzeFocusedRowID = ids[nextIndex]
    }

    /// Drills into the currently focused directory row when pressing `→` or `Return`.
    func openFocusedAnalyzeNode() {
        guard analyzeSubView == .tree,
              let focusedID = analyzeFocusedRowID,
              let node = analyzeVisibleTreeChildren.first(where: { $0.id == focusedID }),
              node.isDirectory else {
            return
        }
        drillIntoAnalyzeNode(node)
    }

    /// Checks whether an item inside `Analyze` is permitted to be moved to Trash by `ProtectedPathGuard`, caching per path for the active scan.
    func canTrashAnalyzeURL(_ url: URL) -> Bool {
        let key = url.path
        if let cached = analyzeTrashabilityCache[key] {
            return cached
        }
        let allowed = ProtectedPathGuard.validateForTrash(
            url: url,
            scope: .analyzeSelection(scanRoot: analyzeRootURL),
            homeURL: homeURL
        )
        if analyzeTrashabilityCache.count > 4_096 {
            analyzeTrashabilityCache.removeAll(keepingCapacity: true)
        }
        analyzeTrashabilityCache[key] = allowed
        return allowed
    }

    /// Toggles Trash selection for an `Analyze` row when permitted by `ProtectedPathGuard`.
    func toggleAnalyzeSelection(id: String, url: URL) {
        guard canTrashAnalyzeURL(url) else { return }
        if selectedAnalyzeIDs.contains(id) {
            selectedAnalyzeIDs.remove(id)
        } else {
            selectedAnalyzeIDs.insert(id)
        }
    }

    // MARK: - Mode 4: Uninstall Actions

    /// Scans `/Applications` and `~/Applications` for third-party `.app` bundles and exact `~/Library` leftovers.
    func scanUninstall() {
        uninstallScanTask?.cancel()
        isScanningUninstall = true
        executionErrorMessage = nil
        let inspector = self.uninstallInspector
        let whitelist = self.whitelistPaths

        uninstallScanTask = Task { [weak self] in
            let apps = await inspector.discoverInstalledApps(whitelistPaths: whitelist)
            guard !Task.isCancelled, let self else { return }
            self.uninstallApps = apps
            self.hasScannedUninstall = true
            self.isScanningUninstall = false
            self.bumpEvidenceVersion(for: .uninstall)
            self.syncUninstallSelectionToFilter()
        }
    }

    /// Keeps `selectedUninstallAppID` and `selectedUninstallURLs` synchronized with `filteredUninstallApps`.
    private func syncUninstallSelectionToFilter() {
        let filtered = filteredUninstallApps
        if let existingID = selectedUninstallAppID,
           let match = filtered.first(where: { $0.id == existingID }) {
            let validURLs = Set([match.bundleURL] + match.relatedItems.map(\.url))
            if match.isRunning {
                selectedUninstallURLs = []
            } else if selectedUninstallURLs.isEmpty || !selectedUninstallURLs.isSubset(of: validURLs) {
                selectUninstallApp(match)
            }
            return
        }
        if let first = filtered.first {
            selectUninstallApp(first)
        } else {
            selectedUninstallAppID = nil
            selectedUninstallURLs = []
        }
    }

    /// Focuses an app in `Uninstall` mode, defaulting checkboxes to its bundle + related items when not running.
    func selectUninstallApp(_ app: InstalledAppCandidate) {
        selectedUninstallAppID = app.id
        if app.isRunning {
            selectedUninstallURLs = []
        } else {
            var urls = Set<URL>([app.bundleURL])
            for item in app.relatedItems {
                urls.insert(item.url)
            }
            selectedUninstallURLs = urls
        }
    }

    /// Toggles inclusion of a single bundle or related `~/Library` item for the selected app.
    func toggleUninstallURL(_ url: URL) {
        guard let app = selectedUninstallApp, !app.isRunning else { return }
        if selectedUninstallURLs.contains(url) {
            selectedUninstallURLs.remove(url)
        } else {
            selectedUninstallURLs.insert(url)
        }
    }

    // MARK: - Whitelist, Finder Reveal & System Actions

    /// Permanently adds a path to the user whitelist and removes or trims matching targets across Clean, Purge, and Uninstall.
    func addToWhitelist(_ url: URL) {
        let normalized = ProtectedPathGuard.normalizedPath(url.path, homeURL: homeURL)
        guard !normalized.isEmpty else { return }
        var next = settings.diskCleanupWhitelistPaths
        next.append(normalized)
        settings.diskCleanupWhitelistPaths = next
        whitelistPaths = settings.diskCleanupWhitelistPaths

        var trimmedMultiURLCleanItem = false
        cleanItems = cleanItems.compactMap { item in
            switch item.strategy {
            case .moveToTrash(let urls, let kind):
                let remaining = urls.filter {
                    !ProtectedPathGuard.isWhitelisted($0, whitelistPaths: whitelistPaths, homeURL: homeURL)
                }
                if remaining.isEmpty {
                    return nil
                }
                if remaining.count < urls.count {
                    trimmedMultiURLCleanItem = true
                    return CleanupCandidateItem(
                        id: item.id,
                        ruleID: item.ruleID,
                        mode: item.mode,
                        groupKey: item.groupKey,
                        title: item.title,
                        subtitle: remaining.first.map {
                            ProtectedPathGuard.abbreviatedPath($0.path, homeURL: homeURL)
                        } ?? item.subtitle,
                        primaryURL: remaining.first,
                        relatedURLs: remaining,
                        estimatedBytes: item.estimatedBytes,
                        itemCount: item.itemCount,
                        lastModifiedAt: item.lastModifiedAt,
                        risk: item.risk,
                        strategy: .moveToTrash(urls: remaining, kind: kind),
                        isProtectedActive: item.isProtectedActive,
                        notesKey: item.notesKey
                    )
                }
                return item
            case .managedCommand, .informationalOnly:
                if let primary = item.primaryURL,
                   ProtectedPathGuard.isWhitelisted(primary, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                    return nil
                }
                return item
            }
        }

        purgeItems = purgeItems.compactMap { item in
            if let projectPath = item.notesKey,
               ProtectedPathGuard.isWhitelisted(
                   URL(fileURLWithPath: projectPath, isDirectory: true),
                   whitelistPaths: whitelistPaths,
                   homeURL: homeURL
               ) {
                return nil
            }
            if case .moveToTrash(let urls, let kind) = item.strategy {
                let remaining = urls.filter {
                    !ProtectedPathGuard.isWhitelisted($0, whitelistPaths: whitelistPaths, homeURL: homeURL)
                }
                if remaining.isEmpty {
                    return nil
                }
                if remaining.count < urls.count {
                    return CleanupCandidateItem(
                        id: item.id,
                        ruleID: item.ruleID,
                        mode: item.mode,
                        groupKey: item.groupKey,
                        title: item.title,
                        subtitle: remaining.map(\.lastPathComponent).joined(separator: " · "),
                        primaryURL: remaining.first,
                        relatedURLs: remaining,
                        estimatedBytes: item.estimatedBytes,
                        itemCount: item.itemCount,
                        lastModifiedAt: item.lastModifiedAt,
                        risk: item.risk,
                        strategy: .moveToTrash(urls: remaining, kind: kind),
                        isProtectedActive: item.isProtectedActive,
                        notesKey: item.notesKey
                    )
                }
            }
            return item
        }

        uninstallApps = uninstallApps.compactMap { app in
            if ProtectedPathGuard.isWhitelisted(app.bundleURL, whitelistPaths: whitelistPaths, homeURL: homeURL) {
                return nil
            }
            let remainingRelated = app.relatedItems.filter {
                !ProtectedPathGuard.isWhitelisted($0.url, whitelistPaths: whitelistPaths, homeURL: homeURL)
            }
            if remainingRelated.count == app.relatedItems.count {
                return app
            }
            return InstalledAppCandidate(
                id: app.id,
                bundleURL: app.bundleURL,
                bundleID: app.bundleID,
                displayName: app.displayName,
                version: app.version,
                bundleBytes: app.bundleBytes,
                relatedItems: remainingRelated,
                isRunning: app.isRunning
            )
        }
        selectedUninstallURLs = selectedUninstallURLs.filter {
            !ProtectedPathGuard.isWhitelisted($0, whitelistPaths: whitelistPaths, homeURL: homeURL)
        }
        syncUninstallSelectionToFilter()

        let cleanValid = Set(cleanItems.map(\.id))
        selectedCleanIDs = selectedCleanIDs.intersection(cleanValid)
        let purgeValid = Set(purgeItems.map(\.id))
        selectedPurgeIDs = selectedPurgeIDs.intersection(purgeValid)

        bumpEvidenceVersion(for: .clean)
        bumpEvidenceVersion(for: .purge)
        bumpEvidenceVersion(for: .uninstall)

        if trimmedMultiURLCleanItem && !isExecuting && !showExecutionOverlay {
            scanClean()
        }
    }

    /// Removes a path from the user whitelist, invalidates cached scan flags, and rescans the active mode when idle.
    func removeFromWhitelist(_ path: String) {
        let next = settings.diskCleanupWhitelistPaths.filter {
            $0.caseInsensitiveCompare(path) != .orderedSame
        }
        settings.diskCleanupWhitelistPaths = next
        whitelistPaths = settings.diskCleanupWhitelistPaths

        hasScannedClean = false
        hasScannedPurge = false
        hasScannedUninstall = false
        bumpEvidenceVersion(for: .clean)
        bumpEvidenceVersion(for: .purge)
        bumpEvidenceVersion(for: .uninstall)

        guard !isExecuting && !showExecutionOverlay else { return }
        switch mode {
        case .clean:
            scanClean()
        case .purge:
            if !workspaceRoots.isEmpty {
                scanPurge()
            }
        case .uninstall:
            scanUninstall()
        case .analyze:
            break
        }
    }

    /// Reveals `url` in Finder via the single `DiskCleanupFileRevealing` boundary.
    func revealInFinder(_ url: URL) {
        fileRevealer.reveal(url)
    }

    /// Opens the user's Finder Trash folder without triggering TCC enumeration.
    func openTrash() {
        DiskVolumeActions.openTrash()
    }

    /// Opens macOS System Settings directly to the Full Disk Access privacy pane.
    func openFullDiskAccessSettings() {
        FullDiskAccessProbe.openSettings()
    }

    // MARK: - Confirmation Preparation & Live Execution

    /// Prepares a one-time `PreparedStudioCleanupPlan` for the active mode's current selection.
    func prepareCleanupFromCurrentSelection() {
        guard !isExecuting && !showExecutionOverlay else { return }
        executionErrorMessage = nil
        let built = buildTasksForCurrentMode()
        guard !built.tasks.isEmpty else { return }

        prepareTask?.cancel()
        cancelPendingPlan()

        let hasCmd = built.tasks.contains {
            if case .managedCommand = $0.action { return true }
            return false
        }
        let risk: RemediationRisk = hasCmd ? .disruptive : .recoverable
        let activeMode = mode
        let evidence = evidenceVersion(for: activeMode)
        let selectionID = UUID()
        let currentDate = now()
        let prepareGeneration = executionGeneration

        prepareTask = Task { [weak self] in
            guard let self else { return }
            let prepared = await self.coordinator.prepare(
                kind: .diskReclamation,
                evidenceVersion: evidence,
                selectionID: selectionID,
                risk: risk,
                now: currentDate
            )
            guard !Task.isCancelled,
                  self.executionGeneration == prepareGeneration,
                  !self.isExecuting,
                  !self.showExecutionOverlay else {
                try? await self.coordinator.cancel(preparedID: prepared.id)
                return
            }
            self.activePreparedPlanID = prepared.id
            self.pendingPlan = PreparedStudioCleanupPlan(
                remediation: prepared,
                mode: activeMode,
                tasks: built.tasks,
                estimatedTrashBytes: built.trashBytes,
                estimatedCommandBytes: built.commandBytes
            )
        }
    }

    /// Cancels the currently pending confirmation sheet (including Esc/swipe dismissals where `pendingPlan` was already cleared).
    func cancelPendingPlan() {
        let planID = pendingPlan?.id ?? activePreparedPlanID
        pendingPlan = nil
        activePreparedPlanID = nil
        guard let planID else { return }
        Task { [coordinator] in
            try? await coordinator.cancel(preparedID: planID)
        }
    }

    /// Confirms the prepared plan via `RemediationCoordinator`, executes Trash + commands with live logs, and verifies capacity.
    func confirmAndExecutePendingPlan() {
        DiskCleanupQuickLookCoordinator.shared.dismissIfVisible()
        guard let plan = pendingPlan, !isExecuting else { return }
        pendingPlan = nil
        activePreparedPlanID = nil
        executionErrorMessage = nil
        lastBatchResult = nil
        capacityVerification = nil
        isExecuting = true

        let runGeneration = UUID()
        executionGeneration = runGeneration
        let liveEvidenceVersion = evidenceVersion(for: plan.mode)

        let initialTaskStates = plan.tasks.map { task in
            let isCmd: Bool
            if case .managedCommand = task.action { isCmd = true } else { isCmd = false }
            return StudioLiveTaskState(
                id: task.id,
                title: task.title,
                estimatedBytes: task.estimatedBytes,
                isManagedCommand: isCmd,
                phase: .queued,
                logLines: [],
                exitCode: nil,
                duration: 0,
                trashedCount: 0,
                errorMessage: nil
            )
        }

        let coordinator = self.coordinator
        let executor = self.executor
        let freeProvider = self.freeSpaceProvider
        let currentDate = now()

        executionTask = Task { [weak self] in
            guard let self, self.executionGeneration == runGeneration else { return }
            let permit: RemediationExecutionPermit
            do {
                permit = try await coordinator.confirm(
                    preparedID: plan.id,
                    evidenceVersion: liveEvidenceVersion,
                    selectionID: plan.selectionID,
                    risk: plan.requiredRisk,
                    now: currentDate
                )
            } catch {
                guard self.executionGeneration == runGeneration else { return }
                self.isExecuting = false
                self.showExecutionOverlay = false
                self.activeTaskID = nil
                self.liveTaskStates = []
                self.executionErrorMessage = error.localizedDescription
                return
            }

            guard self.executionGeneration == runGeneration else {
                try? await coordinator.beginVerification(permit)
                try? await coordinator.finish(permit, completion: .cancelled)
                return
            }

            self.liveTaskStates = initialTaskStates
            self.showExecutionOverlay = true

            let beforeSpace = await freeProvider().freeBytes
            guard self.executionGeneration == runGeneration else {
                try? await coordinator.beginVerification(permit)
                try? await coordinator.finish(permit, completion: .cancelled)
                return
            }

            let batchResult: StudioCleanupBatchResult
            do {
                batchResult = try await executor.executeStudioBatch(
                    plan: plan,
                    permit: permit
                ) { [weak self] event in
                    await MainActor.run {
                        guard let self, self.executionGeneration == runGeneration else { return }
                        self.applyExecutionEvent(event)
                    }
                }
            } catch {
                try? await coordinator.beginVerification(permit)
                try? await coordinator.finish(permit, completion: .failed)
                guard self.executionGeneration == runGeneration else { return }
                self.isExecuting = false
                self.showExecutionOverlay = false
                self.activeTaskID = nil
                self.executionErrorMessage = error.localizedDescription
                return
            }

            try? await coordinator.beginVerification(permit)
            let afterInfo = await freeProvider()
            try? await coordinator.finish(permit, completion: batchResult.completion)

            guard self.executionGeneration == runGeneration else { return }
            self.primaryDiskName = afterInfo.name
            self.primaryDiskFreeBytes = afterInfo.freeBytes
            self.capacityVerification = DiskCapacityVerification(
                beforeBytes: beforeSpace,
                afterBytes: afterInfo.freeBytes
            )
            let didModifyDisk = batchResult.items.contains {
                $0.outcome == .succeeded || $0.outcome == .partial
            }
            if didModifyDisk {
                self.onCapacityChanged?()
                await self.reconcileAnalyzeCacheAfterCleanup(plan: plan, result: batchResult)
            }

            guard self.executionGeneration == runGeneration else { return }
            self.activeTaskID = nil
            self.lastBatchResult = batchResult
            self.isExecuting = false
            self.clearSucceededSelections(for: plan, result: batchResult)
        }
    }

    /// Cancels an in-progress cleanup batch (`Stop` button).
    func stopActiveExecution() {
        executionTask?.cancel()
    }

    /// Closes the execution overlay and optionally rescans the active mode.
    func dismissExecutionOverlay(rescan: Bool) {
        guard !isExecuting else { return }
        showExecutionOverlay = false
        lastBatchResult = nil
        capacityVerification = nil
        liveTaskStates = []
        if rescan {
            refreshCurrentMode()
        }
    }

    // MARK: - Private Helpers

    private func applyExecutionEvent(_ event: StudioTaskExecutionEvent) {
        switch event {
        case .taskStarted(let taskID, _):
            activeTaskID = taskID
            if let idx = liveTaskStates.firstIndex(where: { $0.id == taskID }) {
                liveTaskStates[idx].phase = .running
            }
        case .commandOutput(let taskID, let line):
            if let idx = liveTaskStates.firstIndex(where: { $0.id == taskID }) {
                if liveTaskStates[idx].logLines.count >= CleanupCommandRunner.maxRetainedOutputLines {
                    liveTaskStates[idx].logLines.removeFirst()
                }
                liveTaskStates[idx].logLines.append(line)
            }
        case .taskFinished(let result):
            if let idx = liveTaskStates.firstIndex(where: { $0.id == result.id }) {
                liveTaskStates[idx].phase = .finished(result.outcome)
                liveTaskStates[idx].logLines = result.logLines
                liveTaskStates[idx].exitCode = result.exitCode
                liveTaskStates[idx].duration = result.duration
                liveTaskStates[idx].trashedCount = result.trashedCount
                liveTaskStates[idx].errorMessage = result.errorMessage
            }
        }
    }

    /// Returns the active evidence version UUID for `targetMode`, initializing one lazily if absent.
    private func evidenceVersion(for targetMode: DiskCleanupMode) -> UUID {
        if let existing = scanEvidenceVersions[targetMode] {
            return existing
        }
        let created = UUID()
        scanEvidenceVersions[targetMode] = created
        return created
    }

    /// Advances the per-mode evidence version token so any prior confirmation plan for `targetMode` becomes stale.
    private func bumpEvidenceVersion(for targetMode: DiskCleanupMode) {
        scanEvidenceVersions[targetMode] = UUID()
    }

    /// Prunes the active `Analyze` tree and persists the updated snapshot after Analyze Trash, or flags snapshots stale after other cleanup modes.
    private func reconcileAnalyzeCacheAfterCleanup(
        plan: PreparedStudioCleanupPlan,
        result: StudioCleanupBatchResult
    ) async {
        if plan.mode != .analyze {
            await snapshotStore.markDiskMutated(at: now())
            if let meta = analyzeSnapshotMetadata {
                analyzeSnapshotMetadata = AnalyzeSnapshotMetadata(
                    capturedAt: meta.capturedAt,
                    isFromDiskCache: meta.isFromDiskCache,
                    isPossiblyStale: true
                )
            }
            return
        }

        let succeededIDs = Set(result.items.filter { $0.outcome == .succeeded }.map(\.id))
        var removedTargets: [AnalyzeRemovedTarget] = []
        var removedPaths = Set<String>()

        for task in plan.tasks where succeededIDs.contains(task.id) {
            guard case .moveToTrash(let targets) = task.action else { continue }
            for target in targets {
                let targetPath = target.url.standardizedFileURL.path
                removedPaths.insert(targetPath)
                if let node = analyzeTreeRoot?.node(at: target.url) {
                    removedTargets.append(AnalyzeRemovedTarget(
                        path: node.id,
                        allocatedBytes: node.allocatedBytes,
                        logicalBytes: node.logicalBytes,
                        itemCount: node.itemCount
                    ))
                } else if let large = analyzeLargeFiles.first(where: { $0.id == targetPath }) {
                    removedTargets.append(AnalyzeRemovedTarget(
                        path: large.id,
                        allocatedBytes: large.allocatedBytes,
                        logicalBytes: large.logicalBytes,
                        itemCount: 1
                    ))
                } else {
                    removedTargets.append(AnalyzeRemovedTarget(
                        path: targetPath,
                        allocatedBytes: task.estimatedBytes,
                        logicalBytes: task.estimatedBytes,
                        itemCount: 1
                    ))
                }
            }
        }

        guard let root = analyzeTreeRoot, !removedTargets.isEmpty else {
            await snapshotStore.markDiskMutated(at: now())
            if let meta = analyzeSnapshotMetadata {
                analyzeSnapshotMetadata = AnalyzeSnapshotMetadata(
                    capturedAt: meta.capturedAt,
                    isFromDiskCache: meta.isFromDiskCache,
                    isPossiblyStale: true
                )
            }
            return
        }

        let prunedRoot = root.pruning(removedTargets: removedTargets)
        let prunedLargeFiles = SpaceTreeNode.filterLargeFiles(analyzeLargeFiles, removingPaths: removedPaths)
        analyzeTreeRoot = prunedRoot
        analyzeLargeFiles = prunedLargeFiles
        analyzeInaccessibleCount = prunedRoot.inaccessibleDirectoryCount
        if prunedRoot.node(at: analyzeCurrentDirectoryURL) == nil {
            analyzeCurrentDirectoryURL = prunedRoot.url
        }
        let validIDs = analyzeSubView == .tree
            ? analyzeVisibleTreeChildren.map(\.id)
            : analyzeLargeFiles.map(\.id)
        if let focused = analyzeFocusedRowID, !validIDs.contains(focused) {
            analyzeFocusedRowID = validIDs.first
        }
        analyzeTrashabilityCache = [:]
        bumpEvidenceVersion(for: .analyze)

        if analyzeParentRootStack.isEmpty {
            if let identity = AnalyzeSnapshotStore.readDirectoryIdentity(at: prunedRoot.id) {
                let savedAt = now()
                let originalCapturedAt = analyzeSnapshotMetadata?.capturedAt ?? savedAt
                let context = activeAnalyzeSnapshotContext
                let updatedResult = FastTreeScanResult(
                    rootNode: prunedRoot,
                    largeFiles: prunedLargeFiles,
                    scannedItems: prunedRoot.itemCount,
                    inaccessibleDirectoryCount: prunedRoot.inaccessibleDirectoryCount,
                    skippedDatalessCount: context?.skippedDatalessCount ?? 0,
                    duration: context?.duration ?? 0
                )
                let updatedSnapshot = AnalyzeDiskSnapshot(
                    rootPath: prunedRoot.id,
                    rootDeviceID: identity.deviceID,
                    rootInode: identity.inode,
                    capturedAt: originalCapturedAt,
                    capturedWithFullDiskAccess: context?.capturedWithFullDiskAccess ?? hasFullDiskAccess,
                    fsEventID: context?.fsEventID,
                    result: updatedResult
                )
                await snapshotStore.save(updatedSnapshot, now: savedAt)
            }
        } else {
            await snapshotStore.markDiskMutated(at: now())
        }
    }

    private func clearSucceededSelections(
        for plan: PreparedStudioCleanupPlan,
        result: StudioCleanupBatchResult
    ) {
        let succeededIDs = Set(result.items.filter { $0.outcome == .succeeded }.map(\.id))
        guard !succeededIDs.isEmpty else { return }

        switch plan.mode {
        case .clean:
            selectedCleanIDs.subtract(succeededIDs)
        case .purge:
            selectedPurgeIDs.subtract(succeededIDs)
        case .analyze:
            selectedAnalyzeIDs.subtract(succeededIDs)
        case .uninstall:
            let succeededURLs = Set(
                plan.tasks
                    .filter { succeededIDs.contains($0.id) }
                    .flatMap { task -> [URL] in
                        if case .moveToTrash(let targets) = task.action {
                            return targets.map(\.url)
                        }
                        return []
                    }
            )
            selectedUninstallURLs.subtract(succeededURLs)
        }
    }

    private func buildTasksForCurrentMode() -> (tasks: [StudioCleanupTask], trashBytes: UInt64, commandBytes: UInt64) {
        var tasks: [StudioCleanupTask] = []
        var trashBytes: UInt64 = 0
        var commandBytes: UInt64 = 0

        switch mode {
        case .clean:
            let chosen = cleanItems.filter { selectedCleanIDs.contains($0.id) && $0.isSelectable }
            for item in chosen {
                let localizedTitle = NSLocalizedString(item.title, comment: "")
                switch item.strategy {
                case .informationalOnly:
                    continue
                case .managedCommand(let cmd):
                    tasks.append(StudioCleanupTask(
                        id: item.id,
                        title: localizedTitle,
                        estimatedBytes: item.estimatedBytes,
                        action: .managedCommand(cmd)
                    ))
                    commandBytes = saturatingAdd(commandBytes, item.estimatedBytes)
                case .moveToTrash(let urls, let kind):
                    let targets = urls.map { url -> StudioTrashTarget in
                        let parent = url.deletingLastPathComponent()
                        return StudioTrashTarget(
                            url: url,
                            scope: .catalogRule(allowedParents: [parent]),
                            kind: kind,
                            expectedIdentity: currentIdentity(at: url)
                        )
                    }
                    tasks.append(StudioCleanupTask(
                        id: item.id,
                        title: localizedTitle,
                        estimatedBytes: item.estimatedBytes,
                        action: .moveToTrash(targets)
                    ))
                    trashBytes = saturatingAdd(trashBytes, item.estimatedBytes)
                }
            }

        case .purge:
            let roots = workspaceRoots.map { URL(fileURLWithPath: $0, isDirectory: true) }
            let chosen = filteredPurgeItems.filter { selectedPurgeIDs.contains($0.id) && $0.isSelectable }
            for item in chosen {
                guard case .moveToTrash(let urls, let kind) = item.strategy else { continue }
                let targets = urls.compactMap { url -> StudioTrashTarget? in
                    guard let owningRoot = roots.first(where: {
                        ProtectedPathGuard.validateForTrash(
                            url: url,
                            scope: .projectArtifact(workspaceRoot: $0),
                            homeURL: homeURL
                        )
                    }) else { return nil }
                    return StudioTrashTarget(
                        url: url,
                        scope: .projectArtifact(workspaceRoot: owningRoot),
                        kind: kind,
                        expectedIdentity: currentIdentity(at: url)
                    )
                }
                guard !targets.isEmpty else { continue }
                tasks.append(StudioCleanupTask(
                    id: item.id,
                    title: "\(item.title) (\(item.subtitle))",
                    estimatedBytes: item.estimatedBytes,
                    action: .moveToTrash(targets)
                ))
                trashBytes = saturatingAdd(trashBytes, item.estimatedBytes)
            }

        case .analyze:
            if analyzeSubView == .tree {
                let chosen = analyzeVisibleTreeChildren.filter {
                    selectedAnalyzeIDs.contains($0.id) && canTrashAnalyzeURL($0.url)
                }
                for node in chosen {
                    let target = makeAnalyzeTrashTarget(url: node.url, isDirectory: node.isDirectory)
                    tasks.append(StudioCleanupTask(
                        id: node.id,
                        title: node.name,
                        estimatedBytes: node.allocatedBytes,
                        action: .moveToTrash([target])
                    ))
                    trashBytes = saturatingAdd(trashBytes, node.allocatedBytes)
                }
            } else {
                let chosen = analyzeLargeFiles.filter {
                    selectedAnalyzeIDs.contains($0.id) && canTrashAnalyzeURL($0.url)
                }
                for entry in chosen {
                    let target = makeAnalyzeTrashTarget(url: entry.url, isDirectory: false)
                    tasks.append(StudioCleanupTask(
                        id: entry.id,
                        title: entry.name,
                        estimatedBytes: entry.allocatedBytes,
                        action: .moveToTrash([target])
                    ))
                    trashBytes = saturatingAdd(trashBytes, entry.allocatedBytes)
                }
            }

        case .uninstall:
            guard let app = selectedUninstallApp, !app.isRunning else { break }
            var targets: [StudioTrashTarget] = []
            var bytes: UInt64 = 0
            if selectedUninstallURLs.contains(app.bundleURL) {
                targets.append(StudioTrashTarget(
                    url: app.bundleURL,
                    scope: .appUninstall(
                        bundleURL: app.bundleURL,
                        bundleID: app.bundleID,
                        appDisplayName: app.displayName
                    ),
                    kind: .appBundleAndLeftovers,
                    expectedIdentity: currentIdentity(at: app.bundleURL)
                ))
                bytes = saturatingAdd(bytes, app.bundleBytes)
            }
            for item in app.relatedItems where selectedUninstallURLs.contains(item.url) {
                targets.append(StudioTrashTarget(
                    url: item.url,
                    scope: .appUninstall(
                        bundleURL: app.bundleURL,
                        bundleID: app.bundleID,
                        appDisplayName: app.displayName
                    ),
                    kind: .appBundleAndLeftovers,
                    expectedIdentity: currentIdentity(at: item.url)
                ))
                bytes = saturatingAdd(bytes, item.allocatedBytes)
            }
            if !targets.isEmpty {
                tasks.append(StudioCleanupTask(
                    id: "uninstall:\(app.bundleID)",
                    title: app.displayName,
                    estimatedBytes: bytes,
                    action: .moveToTrash(targets),
                    runningBundleIDToGuard: app.bundleID
                ))
                trashBytes = saturatingAdd(trashBytes, bytes)
            }
        }

        return (tasks, trashBytes, commandBytes)
    }

    private func makeAnalyzeTrashTarget(url: URL, isDirectory: Bool) -> StudioTrashTarget {
        if isDirectory {
            return StudioTrashTarget(
                url: url,
                scope: .analyzeSelection(scanRoot: analyzeRootURL),
                kind: .rebuildableDirectory,
                expectedIdentity: currentIdentity(at: url)
            )
        }
        let fingerprint = (try? LocalDiskReadAdapter.readStat(at: url)).map(LocalDiskReadAdapter.fingerprint(from:))
        return StudioTrashTarget(
            url: url,
            scope: .analyzeSelection(scanRoot: analyzeRootURL),
            kind: .regularFile,
            expectedIdentity: fingerprint?.identity,
            expectedFingerprint: fingerprint
        )
    }

    private func currentIdentity(at url: URL) -> DiskFileIdentity? {
        guard let st = try? LocalDiskReadAdapter.readStat(at: url) else { return nil }
        return LocalDiskReadAdapter.fingerprint(from: st).identity
    }

    private func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }

    private func saturatingSum<S: Sequence>(_ values: S) -> UInt64 where S.Element == UInt64 {
        values.reduce(0, saturatingAdd)
    }
}
