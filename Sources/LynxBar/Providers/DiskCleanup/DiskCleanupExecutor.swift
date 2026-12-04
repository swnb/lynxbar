import AppKit
import Darwin
import Foundation

// MARK: - Studio V2 Batch Execution Models

/// Single validated file or directory target scheduled for Trash-first removal in Studio V2 execution.
struct StudioTrashTarget: Sendable, Equatable {
    let url: URL
    let scope: TrashValidationScope
    let kind: CleanupTargetKind
    let expectedIdentity: DiskFileIdentity?
    let expectedFingerprint: DiskFileFingerprint?

    init(
        url: URL,
        scope: TrashValidationScope,
        kind: CleanupTargetKind,
        expectedIdentity: DiskFileIdentity? = nil,
        expectedFingerprint: DiskFileFingerprint? = nil
    ) {
        self.url = url
        self.scope = scope
        self.kind = kind
        self.expectedIdentity = expectedIdentity
        self.expectedFingerprint = expectedFingerprint
    }
}

/// Execution action associated with a single Studio cleanup task.
enum StudioCleanupAction: Sendable, Equatable {
    case moveToTrash([StudioTrashTarget])
    case managedCommand(ManagedCleanupCommand)
}

/// Single executable cleanup unit prepared from user selection across Clean, Purge, Analyze, or Uninstall.
struct StudioCleanupTask: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let estimatedBytes: UInt64
    let action: StudioCleanupAction
    let runningBundleIDToGuard: String?

    init(
        id: String,
        title: String,
        estimatedBytes: UInt64,
        action: StudioCleanupAction,
        runningBundleIDToGuard: String? = nil
    ) {
        self.id = id
        self.title = title
        self.estimatedBytes = estimatedBytes
        self.action = action
        self.runningBundleIDToGuard = runningBundleIDToGuard
    }
}

/// Immutable confirmed cleanup batch bound to a one-time `PreparedRemediation`.
struct PreparedStudioCleanupPlan: Identifiable, Sendable, Equatable {
    let remediation: PreparedRemediation
    let mode: DiskCleanupMode
    let tasks: [StudioCleanupTask]
    let estimatedTrashBytes: UInt64
    let estimatedCommandBytes: UInt64

    var id: UUID { remediation.id }
    var selectionID: UUID { remediation.selectionID }

    var hasManagedCommands: Bool {
        tasks.contains {
            if case .managedCommand = $0.action { return true }
            return false
        }
    }

    /// Required `RemediationRisk`: Trash-only batches use `.recoverable`; any managed command escalates to `.disruptive`.
    var requiredRisk: RemediationRisk {
        hasManagedCommands ? .disruptive : .recoverable
    }

    /// Exact fixed-argument command previews displayed in the confirmation modal.
    var commandPreviews: [String] {
        tasks.compactMap { task in
            if case .managedCommand(let cmd) = task.action {
                return cmd.commandPreview
            }
            return nil
        }
    }

    var totalEstimatedBytes: UInt64 {
        let (sum, overflow) = estimatedTrashBytes.addingReportingOverflow(estimatedCommandBytes)
        return overflow ? UInt64.max : sum
    }
}

/// Terminal outcome of an individual Studio cleanup task.
enum StudioItemOutcome: String, Sendable, Equatable {
    case succeeded
    case partial
    case stale
    case skippedRunning
    case unavailable
    case failed
    case cancelled
}

/// Live streaming event emitted while `DiskCleanupExecutor.executeStudioBatch` runs.
enum StudioTaskExecutionEvent: Sendable, Equatable {
    case taskStarted(taskID: String, title: String)
    case commandOutput(taskID: String, line: String)
    case taskFinished(StudioCleanupItemResult)
}

/// Audit result for one Studio cleanup task (Trash batch or managed command).
struct StudioCleanupItemResult: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let outcome: StudioItemOutcome
    let reclaimedBytesEstimate: UInt64
    let trashedCount: Int
    let exitCode: Int32?
    let duration: TimeInterval
    let logLines: [String]
    let errorMessage: String?
}

/// Aggregated result for a completed Studio V2 cleanup batch.
struct StudioCleanupBatchResult: Sendable, Equatable {
    let planID: UUID
    let items: [StudioCleanupItemResult]
    let reclaimedBytesEstimate: UInt64

    var completion: RemediationCompletion {
        guard !items.isEmpty else { return .failed }
        let succeeded = items.filter { $0.outcome == .succeeded }.count
        let partial = items.filter { $0.outcome == .partial }.count
        let cancelled = items.filter { $0.outcome == .cancelled }.count
        if succeeded == items.count {
            return .succeeded
        }
        if succeeded > 0 || partial > 0 {
            return .partial
        }
        if cancelled == items.count {
            return .cancelled
        }
        return .failed
    }
}

actor DiskCleanupExecutor {
    private let reader: any DiskDirectoryReading
    private let trash: any DiskTrashMoving
    private let ledger: SessionActionLedger
    private let commandRunner: any CleanupCommandRunning
    private let homeURL: URL
    private let runningBundleIDsProvider: @Sendable () -> Set<String>
    private let commandTimeout: TimeInterval
    private let now: @Sendable () -> Date
    private var consumedPlanIDs = Set<UUID>()

    init(
        reader: any DiskDirectoryReading,
        trash: any DiskTrashMoving,
        ledger: SessionActionLedger,
        commandRunner: any CleanupCommandRunning = CleanupCommandRunner(),
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        runningBundleIDsProvider: (@Sendable () -> Set<String>)? = nil,
        commandTimeout: TimeInterval = 120,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.reader = reader
        self.trash = trash
        self.ledger = ledger
        self.commandRunner = commandRunner
        self.homeURL = homeURL.standardizedFileURL
        self.runningBundleIDsProvider = runningBundleIDsProvider ?? {
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        }
        self.commandTimeout = max(0.5, commandTimeout)
        self.now = now
    }

    func execute(
        plan: PreparedCleanupPlan,
        permit: RemediationExecutionPermit
    ) async throws -> DiskCleanupBatchResult {
        try validate(plan: plan, permit: permit)
        guard consumedPlanIDs.insert(plan.id).inserted else {
            throw DiskCleanupError.alreadyExecuted
        }

        var results: [DiskCleanupItemResult] = []
        for (index, candidate) in plan.selectedCandidates.enumerated() {
            if Task.isCancelled {
                let remaining = plan.selectedCandidates[index...].map {
                    cancelledResult(for: $0)
                }
                for result in remaining {
                    await ledger.append(result, planID: plan.id)
                }
                results.append(contentsOf: remaining)
                break
            }

            let result = await executeOne(candidate, plan: plan)
            results.append(result)
            await ledger.append(result, planID: plan.id)
        }

        return DiskCleanupBatchResult(
            planID: plan.id,
            items: results,
            stagedBytes: saturatingSum(
                results.lazy
                    .filter { $0.status == .staged }
                    .map(\.stagedBytes)
            )
        )
    }

    // MARK: - Studio V2 Batch Execution (Trash + Managed Commands)

    /// Executes a confirmed Studio cleanup plan (Trash targets and/or fixed-argument developer commands) with live event streaming.
    func executeStudioBatch(
        plan: PreparedStudioCleanupPlan,
        permit: RemediationExecutionPermit,
        onEvent: (@Sendable (StudioTaskExecutionEvent) async -> Void)? = nil
    ) async throws -> StudioCleanupBatchResult {
        try validateStudio(plan: plan, permit: permit)
        guard consumedPlanIDs.insert(plan.id).inserted else {
            throw DiskCleanupError.alreadyExecuted
        }

        var results: [StudioCleanupItemResult] = []
        for (index, task) in plan.tasks.enumerated() {
            if Task.isCancelled {
                for remainingTask in plan.tasks[index...] {
                    let cancelled = StudioCleanupItemResult(
                        id: remainingTask.id,
                        title: remainingTask.title,
                        outcome: .cancelled,
                        reclaimedBytesEstimate: 0,
                        trashedCount: 0,
                        exitCode: nil,
                        duration: 0,
                        logLines: [],
                        errorMessage: nil
                    )
                    results.append(cancelled)
                    await recordStudioLedger(cancelled, planID: plan.id)
                    await onEvent?(.taskFinished(cancelled))
                }
                break
            }

            await onEvent?(.taskStarted(taskID: task.id, title: task.title))
            let itemResult = await executeStudioTask(task, onEvent: onEvent)
            results.append(itemResult)
            await recordStudioLedger(itemResult, planID: plan.id)
            await onEvent?(.taskFinished(itemResult))
        }

        let reclaimed = saturatingSum(results.lazy.map(\.reclaimedBytesEstimate))
        return StudioCleanupBatchResult(
            planID: plan.id,
            items: results,
            reclaimedBytesEstimate: reclaimed
        )
    }

    private func validateStudio(
        plan: PreparedStudioCleanupPlan,
        permit: RemediationExecutionPermit
    ) throws {
        guard plan.id == permit.preparedID,
              plan.remediation.evidenceVersion == permit.evidenceVersion,
              plan.selectionID == permit.selectionID,
              plan.remediation.risk == plan.requiredRisk,
              now() < plan.remediation.expiresAt,
              !plan.tasks.isEmpty else {
            throw DiskCleanupError.invalidExecutionPermit
        }
        let ids = plan.tasks.map(\.id)
        guard Set(ids).count == ids.count else {
            throw DiskCleanupError.invalidPreparedPlan
        }
    }

    /// Executes a single Studio task after checking running-app guards and revalidating every filesystem target.
    private func executeStudioTask(
        _ task: StudioCleanupTask,
        onEvent: (@Sendable (StudioTaskExecutionEvent) async -> Void)?
    ) async -> StudioCleanupItemResult {
        let startedAt = ProcessInfo.processInfo.systemUptime

        if let guardBundleID = task.runningBundleIDToGuard {
            let running = Set(runningBundleIDsProvider().map { $0.lowercased() })
            if running.contains(guardBundleID.lowercased()) {
                return StudioCleanupItemResult(
                    id: task.id,
                    title: task.title,
                    outcome: .skippedRunning,
                    reclaimedBytesEstimate: 0,
                    trashedCount: 0,
                    exitCode: nil,
                    duration: max(0, ProcessInfo.processInfo.systemUptime - startedAt),
                    logLines: [],
                    errorMessage: NSLocalizedString(
                        "Quit this app before moving it to Trash.",
                        comment: ""
                    )
                )
            }
        }

        switch task.action {
        case .moveToTrash(let targets):
            return await executeStudioTrashTargets(task: task, targets: targets, startedAt: startedAt)
        case .managedCommand(let command):
            return await executeStudioManagedCommand(task: task, command: command, startedAt: startedAt, onEvent: onEvent)
        }
    }

    private func executeStudioTrashTargets(
        task: StudioCleanupTask,
        targets: [StudioTrashTarget],
        startedAt: TimeInterval
    ) async -> StudioCleanupItemResult {
        var trashedCount = 0
        var failedCount = 0
        var staleCount = 0
        var lastError: String?

        for target in targets {
            if Task.isCancelled {
                return StudioCleanupItemResult(
                    id: task.id,
                    title: task.title,
                    outcome: trashedCount > 0 ? .partial : .cancelled,
                    reclaimedBytesEstimate: trashedCount > 0 ? task.estimatedBytes : 0,
                    trashedCount: trashedCount,
                    exitCode: nil,
                    duration: max(0, ProcessInfo.processInfo.systemUptime - startedAt),
                    logLines: [],
                    errorMessage: lastError
                )
            }

            guard ProtectedPathGuard.validateForTrash(
                url: target.url,
                scope: target.scope,
                homeURL: homeURL
            ) else {
                staleCount += 1
                continue
            }

            guard let currentStat = try? LocalDiskReadAdapter.readStat(at: target.url),
                  LocalDiskReadAdapter.kind(from: currentStat) != .symbolicLink else {
                staleCount += 1
                continue
            }

            let currentFingerprint = LocalDiskReadAdapter.fingerprint(from: currentStat)
            if let expectedFingerprint = target.expectedFingerprint {
                guard currentFingerprint == expectedFingerprint,
                      currentFingerprint.hardLinkCount == 1 else {
                    staleCount += 1
                    continue
                }
            } else if let expectedIdentity = target.expectedIdentity {
                guard currentFingerprint.identity == expectedIdentity else {
                    staleCount += 1
                    continue
                }
            }

            if target.kind == .directoryContentsOnly {
                guard LocalDiskReadAdapter.kind(from: currentStat) == .directory else {
                    staleCount += 1
                    continue
                }
                var openErrno: Int32 = 0
                let fd = target.url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
                    guard let cPath else {
                        openErrno = EINVAL
                        return -1
                    }
                    let descriptor = Darwin.open(cPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if descriptor < 0 {
                        openErrno = errno
                    }
                    return descriptor
                }
                guard fd >= 0 else {
                    if openErrno == ENOENT || openErrno == ELOOP || openErrno == ENOTDIR {
                        staleCount += 1
                    } else {
                        failedCount += 1
                        lastError = POSIXError(POSIXErrorCode(rawValue: openErrno) ?? .EIO).localizedDescription
                    }
                    continue
                }

                var openedStat = stat()
                guard Darwin.fstat(fd, &openedStat) == 0 else {
                    let err = errno
                    Darwin.close(fd)
                    failedCount += 1
                    lastError = POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO).localizedDescription
                    continue
                }
                guard openedStat.st_dev == currentStat.st_dev,
                      openedStat.st_ino == currentStat.st_ino else {
                    Darwin.close(fd)
                    staleCount += 1
                    continue
                }

                guard let resolvedTargetPath = target.url.withUnsafeFileSystemRepresentation({ cPath -> String? in
                    guard let cPath, let resolved = Darwin.realpath(cPath, nil) else { return nil }
                    defer { Darwin.free(resolved) }
                    return String(cString: resolved)
                }) else {
                    Darwin.close(fd)
                    staleCount += 1
                    continue
                }
                let resolvedTargetURL = URL(fileURLWithPath: resolvedTargetPath, isDirectory: true)
                guard isUnchangedNonSymlinkDirectory(at: target.url, matching: openedStat) else {
                    Darwin.close(fd)
                    staleCount += 1
                    continue
                }

                guard let dirStream = Darwin.fdopendir(fd) else {
                    let err = errno
                    Darwin.close(fd)
                    failedCount += 1
                    lastError = POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO).localizedDescription
                    continue
                }
                let childNames = enumerateDirectoryNames(from: dirStream)
                if childNames.isEmpty {
                    staleCount += 1
                    continue
                }

                var cancelledInLoop = false
                var swappedInLoop = false
                for name in childNames {
                    if Task.isCancelled {
                        cancelledInLoop = true
                        break
                    }
                    guard isUnchangedNonSymlinkDirectory(at: target.url, matching: openedStat) else {
                        staleCount += 1
                        swappedInLoop = true
                        break
                    }
                    let childURL = target.url.appendingPathComponent(name)
                    guard ProtectedPathGuard.validateForTrash(
                        url: childURL,
                        scope: .catalogRule(allowedParents: [resolvedTargetURL]),
                        homeURL: homeURL
                    ) else {
                        staleCount += 1
                        continue
                    }
                    guard isUnchangedNonSymlinkDirectory(at: target.url, matching: openedStat) else {
                        staleCount += 1
                        swappedInLoop = true
                        break
                    }
                    do {
                        _ = try await trash.moveToTrash(childURL)
                        trashedCount += 1
                    } catch {
                        let category = classify(error)
                        if category == .notFound {
                            staleCount += 1
                        } else {
                            failedCount += 1
                            lastError = error.localizedDescription
                        }
                    }
                }
                if cancelledInLoop || Task.isCancelled {
                    return StudioCleanupItemResult(
                        id: task.id,
                        title: task.title,
                        outcome: trashedCount > 0 ? .partial : .cancelled,
                        reclaimedBytesEstimate: trashedCount > 0 ? task.estimatedBytes : 0,
                        trashedCount: trashedCount,
                        exitCode: nil,
                        duration: max(0, ProcessInfo.processInfo.systemUptime - startedAt),
                        logLines: [],
                        errorMessage: lastError
                    )
                }
                if swappedInLoop {
                    return StudioCleanupItemResult(
                        id: task.id,
                        title: task.title,
                        outcome: trashedCount > 0 ? .partial : .stale,
                        reclaimedBytesEstimate: trashedCount > 0 ? task.estimatedBytes : 0,
                        trashedCount: trashedCount,
                        exitCode: nil,
                        duration: max(0, ProcessInfo.processInfo.systemUptime - startedAt),
                        logLines: [],
                        errorMessage: lastError
                    )
                }
            } else {
                do {
                    _ = try await trash.moveToTrash(target.url)
                    trashedCount += 1
                } catch {
                    let category = classify(error)
                    if category == .notFound {
                        staleCount += 1
                    } else {
                        failedCount += 1
                        lastError = error.localizedDescription
                    }
                }
            }
        }

        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
        let outcome: StudioItemOutcome
        if trashedCount > 0 && failedCount == 0 {
            outcome = .succeeded
        } else if trashedCount > 0 {
            outcome = .partial
        } else if failedCount > 0 {
            outcome = .failed
        } else {
            outcome = .stale
        }

        return StudioCleanupItemResult(
            id: task.id,
            title: task.title,
            outcome: outcome,
            reclaimedBytesEstimate: trashedCount > 0 ? task.estimatedBytes : 0,
            trashedCount: trashedCount,
            exitCode: nil,
            duration: elapsed,
            logLines: [],
            errorMessage: lastError
        )
    }

    private func executeStudioManagedCommand(
        task: StudioCleanupTask,
        command: ManagedCleanupCommand,
        startedAt: TimeInterval,
        onEvent: (@Sendable (StudioTaskExecutionEvent) async -> Void)?
    ) async -> StudioCleanupItemResult {
        var logs: [String] = []
        var outcome: StudioItemOutcome = .failed
        var exitCode: Int32?
        var errorMessage: String?

        let stream = commandRunner.run(command, timeout: commandTimeout)
        for await event in stream {
            switch event {
            case .started:
                break
            case .outputLine(let line):
                if logs.count >= CleanupCommandRunner.maxRetainedOutputLines {
                    logs.removeFirst()
                }
                logs.append(line)
                await onEvent?(.commandOutput(taskID: task.id, line: line))
            case .completed(let code, _):
                exitCode = code
                if code == 0 {
                    outcome = .succeeded
                } else {
                    outcome = .failed
                    errorMessage = String(
                        format: NSLocalizedString("Command exited with status %d.", comment: ""),
                        code
                    )
                }
            case .timedOut:
                outcome = .failed
                errorMessage = NSLocalizedString("Command timed out.", comment: "")
            case .cancelled:
                outcome = .cancelled
            case .unavailable(let reason):
                outcome = .unavailable
                errorMessage = reason
            }
        }

        if Task.isCancelled && outcome == .failed && exitCode == nil {
            outcome = .cancelled
        }

        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
        return StudioCleanupItemResult(
            id: task.id,
            title: task.title,
            outcome: outcome,
            reclaimedBytesEstimate: outcome == .succeeded ? task.estimatedBytes : 0,
            trashedCount: 0,
            exitCode: exitCode,
            duration: elapsed,
            logLines: logs,
            errorMessage: errorMessage
        )
    }

    /// Re-`lstat`s `url` and verifies it is still a real non-symlink directory with the exact same `(st_dev, st_ino)`.
    private func isUnchangedNonSymlinkDirectory(at url: URL, matching expected: stat) -> Bool {
        guard let latest = try? LocalDiskReadAdapter.readStat(at: url),
              LocalDiskReadAdapter.kind(from: latest) == .directory,
              latest.st_dev == expected.st_dev,
              latest.st_ino == expected.st_ino else {
            return false
        }
        return true
    }

    /// Reads direct entry names from an already-opened `DIR*` stream (closing it via `closedir`), skipping `.` and `..`.
    private func enumerateDirectoryNames(from dirStream: UnsafeMutablePointer<DIR>) -> [String] {
        defer { Darwin.closedir(dirStream) }
        var names: [String] = []
        while let entryPtr = Darwin.readdir(dirStream) {
            let nameLen = Int(entryPtr.pointee.d_namlen)
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { tuplePtr in
                tuplePtr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) { cStr in
                    String(cString: cStr)
                }
            }
            if name == "." || name == ".." || name.isEmpty {
                continue
            }
            names.append(name)
        }
        return names
    }

    private func recordStudioLedger(_ result: StudioCleanupItemResult, planID: UUID) async {
        let mappedStatus: DiskCleanupItemStatus
        switch result.outcome {
        case .succeeded, .partial:
            mappedStatus = .staged
        case .stale, .skippedRunning:
            mappedStatus = .stale
        case .cancelled:
            mappedStatus = .cancelled
        case .failed, .unavailable:
            mappedStatus = .failed
        }
        await ledger.append(
            DiskCleanupItemResult(
                candidateID: UUID(),
                displayName: result.title,
                status: mappedStatus,
                stagedBytes: result.reclaimedBytesEstimate,
                trashURL: nil,
                errorCategory: mappedStatus == .failed ? .unknown : nil
            ),
            planID: planID
        )
    }

    private func validate(
        plan: PreparedCleanupPlan,
        permit: RemediationExecutionPermit
    ) throws {
        guard plan.id == permit.preparedID,
              plan.remediation.evidenceVersion == permit.evidenceVersion,
              plan.scanSessionID == plan.remediation.evidenceVersion,
              plan.selectionID == permit.selectionID,
              plan.remediation.risk == .recoverable,
              plan.policyVersion == DiskScanPolicy.v1.version,
              now() < plan.remediation.expiresAt,
              !plan.selectedCandidates.isEmpty else {
            throw DiskCleanupError.invalidExecutionPermit
        }
        let candidateIDs = plan.selectedCandidates.map(\.id)
        guard Set(candidateIDs).count == candidateIDs.count,
              plan.selectedCandidates.allSatisfy({
                  $0.rootID == plan.root.id
              }),
              saturatingSum(
                  plan.selectedCandidates.lazy.map(
                      \.allocatedBytesEstimate
                  )
              ) == plan.estimatedBytes else {
            throw DiskCleanupError.invalidPreparedPlan
        }
    }

    /// Revalidates a single cleanup candidate against the root and moves it to Trash if unchanged.
    private func executeOne(
        _ candidate: DiskCleanupCandidate,
        plan: PreparedCleanupPlan
    ) async -> DiskCleanupItemResult {
        do {
            let currentRoot = try await reader.validateRoot(DiskScanRequest(
                rootURL: plan.root.canonicalURL,
                policy: .v1,
                requestedAt: now()
            ))
            guard currentRoot.canonicalURL.pathComponents
                    == plan.root.canonicalURL.pathComponents,
                  currentRoot.identity == plan.root.identity,
                  currentRoot.volumeID == plan.root.volumeID else {
                return staleResult(for: candidate)
            }

            let observation = try await reader.observe(
                DiskEntry(url: candidate.sourceURL)
            )
            guard isStillSameCandidate(
                observation,
                candidate: candidate,
                root: plan.root
            ) else {
                return staleResult(for: candidate)
            }

            let trashURL = try await trash.moveToTrash(candidate.sourceURL)
            return DiskCleanupItemResult(
                candidateID: candidate.id,
                displayName: candidate.sourceURL.lastPathComponent,
                status: .staged,
                stagedBytes: candidate.allocatedBytesEstimate,
                trashURL: trashURL,
                errorCategory: nil
            )
        } catch {
            let category = classify(error)
            if category == .notFound {
                Log.app.debug(
                    "Disk cleanup candidate missing during execution at \(candidate.sourceURL.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
                return staleResult(for: candidate)
            }
            Log.app.error(
                "Disk cleanup failed for \(candidate.sourceURL.path, privacy: .private) (\(String(describing: category), privacy: .public)): \(error.localizedDescription, privacy: .private)"
            )
            return DiskCleanupItemResult(
                candidateID: candidate.id,
                displayName: candidate.sourceURL.lastPathComponent,
                status: .failed,
                stagedBytes: 0,
                trashURL: nil,
                errorCategory: category
            )
        }
    }

    private func isStillSameCandidate(
        _ observation: DiskFileObservation,
        candidate: DiskCleanupCandidate,
        root: DiskScanRoot
    ) -> Bool {
        guard observation.kind == .regularFile,
              observation.isLocal,
              observation.isReadable,
              !observation.isHidden,
              !observation.isUbiquitous || observation.isDownloaded,
              DiskCleanupPolicyEvaluator.isDescendant(
                  observation.canonicalURL,
                  of: root.canonicalURL
              ),
              observation.canonicalURL.pathComponents
                == candidate.canonicalURL.pathComponents,
              observation.fingerprint == candidate.fingerprint,
              observation.fingerprint?.hardLinkCount == 1 else {
            return false
        }
        return true
    }

    private func staleResult(
        for candidate: DiskCleanupCandidate
    ) -> DiskCleanupItemResult {
        DiskCleanupItemResult(
            candidateID: candidate.id,
            displayName: candidate.sourceURL.lastPathComponent,
            status: .stale,
            stagedBytes: 0,
            trashURL: nil,
            errorCategory: nil
        )
    }

    private func cancelledResult(
        for candidate: DiskCleanupCandidate
    ) -> DiskCleanupItemResult {
        DiskCleanupItemResult(
            candidateID: candidate.id,
            displayName: candidate.sourceURL.lastPathComponent,
            status: .cancelled,
            stagedBytes: 0,
            trashURL: nil,
            errorCategory: nil
        )
    }

    private func classify(_ error: Error) -> DiskActionErrorCategory {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case Int(ENOENT):
                return .notFound
            case Int(EACCES), Int(EPERM):
                return .permissionDenied
            case Int(EROFS):
                return .readOnlyVolume
            case Int(EBUSY):
                return .busy
            default:
                return .unknown
            }
        }
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileNoSuchFileError:
                return .notFound
            case NSFileReadNoPermissionError,
                 NSFileWriteNoPermissionError:
                return .permissionDenied
            case NSFileWriteVolumeReadOnlyError:
                return .readOnlyVolume
            default:
                return .unknown
            }
        }
        if error as? DiskCleanupError == .sourceUnavailable {
            return .unavailable
        }
        return .unknown
    }

    private func saturatingSum<S: Sequence>(
        _ values: S
    ) -> UInt64 where S.Element == UInt64 {
        values.reduce(0) { partial, value in
            let (sum, overflow) = partial.addingReportingOverflow(value)
            return overflow ? UInt64.max : sum
        }
    }
}
