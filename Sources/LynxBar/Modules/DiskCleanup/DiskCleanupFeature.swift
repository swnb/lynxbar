import AppKit

/// Owns the Disk Cleanup Studio window controller, unified 4-mode view model, and remediation demand bridge.
@MainActor
final class DiskCleanupFeature {
    let viewModel: DiskCleanupStudioViewModel
    // Keep alive while RemediationCoordinator holds weak closures to it.
    private let remediationDemandBridge: RemediationDemandBridge
    private lazy var windowController = DiskCleanupWindowController(
        viewModel: viewModel
    )

    /// Wires the native 4-mode cleanup engine, single Trash/command executor, and post-cleanup capacity callback.
    init(
        demandCoordinator: MonitoringDemandCoordinator,
        onCapacityChanged: (@MainActor () -> Void)? = nil
    ) {
        let reader = LocalDiskReadAdapter()
        let ledger = SessionActionLedger()
        let remediationDemandBridge = RemediationDemandBridge(
            demandCoordinator: demandCoordinator
        )
        let coordinator = RemediationCoordinator(
            onBeginVerification: { [weak remediationDemandBridge] preparedID, kind in
                await remediationDemandBridge?.begin(preparedID: preparedID, kind: kind)
            },
            onEndVerification: { [weak remediationDemandBridge] preparedID in
                await remediationDemandBridge?.end(preparedID: preparedID)
            }
        )
        let commandRunner = CleanupCommandRunner()
        let scanner = FastDiskScanner()
        let executor = DiskCleanupExecutor(
            reader: reader,
            trash: LocalDiskTrashAdapter(),
            ledger: ledger,
            commandRunner: commandRunner
        )
        self.remediationDemandBridge = remediationDemandBridge
        self.viewModel = DiskCleanupStudioViewModel(
            scanner: scanner,
            snapshotStore: AnalyzeSnapshotStore(),
            commandRunner: commandRunner,
            executor: executor,
            coordinator: coordinator,
            directoryPicker: LocalDiskCleanupDirectoryPicker(),
            fileRevealer: LocalDiskCleanupFileRevealer(),
            onCapacityChanged: onCapacityChanged
        )
    }

    /// Reports whether the Disk Cleanup Studio window is currently visible on screen.
    var isWindowVisible: Bool {
        isWindowControllerCreated && (windowController.window?.isVisible ?? false)
    }

    /// Releases cached scan trees when the cleanup window is closed (safe to invoke from memory watchdogs).
    func releaseCachedDataIfHidden() {
        guard !isWindowVisible else { return }
        viewModel.releaseCachedDataOnWindowClose()
    }

    private var isWindowControllerCreated = false

    /// Opens the `760 × 520` Disk Cleanup window in the requested mode (`Clean` by default).
    func showWindow(mode: DiskCleanupMode = .clean) {
        isWindowControllerCreated = true
        viewModel.switchMode(to: mode, autoScan: true)
        windowController.present()
    }

    /// Cancels active work, releases cached scan data, and closes the cleanup window during application termination.
    func shutdown() {
        viewModel.releaseCachedDataOnWindowClose()
        if isWindowControllerCreated {
            windowController.close()
        }
    }
}
