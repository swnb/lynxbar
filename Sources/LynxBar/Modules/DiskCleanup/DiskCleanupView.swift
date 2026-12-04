import AppKit
import SwiftUI

/// Mole-style minimal 4-mode Disk Cleanup window (`760 × 520`, min `680 × 460`) supporting `Clean`, `Purge`, `Analyze`, and `Uninstall`.
struct DiskCleanupView: View {
    @ObservedObject var viewModel: DiskCleanupStudioViewModel
    @State private var showWhitelistPopover = false

    init(viewModel: DiskCleanupStudioViewModel) {
        self.viewModel = viewModel
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if viewModel.shouldShowFDABanner {
                fdaBanner
            }
            if let errorMessage = viewModel.executionErrorMessage {
                inlineErrorBanner(errorMessage)
            }
            Divider().overlay(Theme.divider)

            ZStack {
                activeModeContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if viewModel.showExecutionOverlay {
                    StudioExecutionOverlay(viewModel: viewModel)
                        .transition(.opacity)
                }
            }

            Divider().overlay(Theme.divider)
            bottomActionBar
        }
        .background(VisualEffectBackdrop(material: .windowBackground))
        .foregroundStyle(Theme.ink)
        .sheet(item: $viewModel.pendingPlan, onDismiss: viewModel.cancelPendingPlan) { plan in
            StudioConfirmationSheet(
                plan: plan,
                onCancel: viewModel.cancelPendingPlan,
                onConfirm: viewModel.confirmAndExecutePendingPlan
            )
        }
        .onChange(of: viewModel.showExecutionOverlay) { _, showing in
            if showing {
                showWhitelistPopover = false
            }
        }
        .onAppear {
            viewModel.switchMode(to: viewModel.mode, autoScan: true)
        }
    }

    // MARK: - Top Navigation Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            LynxSegmentedPill(
                options: DiskCleanupMode.allCases,
                selection: viewModel.mode,
                title: \.rawValue,
                minItemWidth: 64,
                itemHeight: 24,
                onSelect: { viewModel.switchMode(to: $0) }
            )
            .disabled(viewModel.isExecuting || viewModel.showExecutionOverlay)
            .accessibilityLabel("Disk cleanup mode")

            Spacer(minLength: 8)

            if let freeBytes = viewModel.primaryDiskFreeBytes {
                HStack(spacing: 5) {
                    Image(systemName: "internaldrive")
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(Theme.disk)
                        .accessibilityHidden(true)
                    Text(
                        String(
                            format: NSLocalizedString("%@ · %@ free", comment: ""),
                            viewModel.primaryDiskName,
                            Formatters.bytes(freeBytes)
                        )
                    )
                    .font(Theme.Font.microMono.weight(.medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Theme.controlTrack)
                .clipShape(Capsule(style: .circular))
            }

            Button {
                showWhitelistPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(Theme.Font.caption.weight(.semibold))
                    Text("Whitelist")
                        .font(Theme.Font.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if !viewModel.whitelistPaths.isEmpty {
                        Text("\(viewModel.whitelistPaths.count)")
                            .font(Theme.Font.microMono.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.selectionSoft)
                            .foregroundStyle(Theme.selection)
                            .clipShape(Capsule(style: .circular))
                    }
                }
                .foregroundStyle(Theme.secondaryInk)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .v2InteractiveSurface()
                .background(Theme.controlTrack)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isExecuting || viewModel.showExecutionOverlay)
            .popover(isPresented: $showWhitelistPopover, arrowEdge: .bottom) {
                WhitelistPopoverView(
                    paths: viewModel.whitelistPaths,
                    homeURL: viewModel.homeURL,
                    onRemove: viewModel.removeFromWhitelist
                )
            }
            .help(NSLocalizedString("Manage paths excluded from cleanup scans", comment: ""))

            CompactRefreshButton(
                isRefreshing: viewModel.isCurrentModeScanning,
                hasError: false,
                tint: Theme.disk,
                accessibilityLabel: NSLocalizedString("Rescan current view", comment: ""),
                helpText: NSLocalizedString("Rescan current view", comment: ""),
                action: viewModel.refreshCurrentMode
            )
            .disabled(viewModel.isExecuting || viewModel.showExecutionOverlay)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    // MARK: - Non-Blocking FDA & Inline Error Banners

    private var fdaBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield")
                .font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(Theme.warning)
                .accessibilityHidden(true)
            Text(
                viewModel.currentModeInaccessibleCount > 0
                    ? String(
                        format: NSLocalizedString(
                            "%lld protected folders were skipped without Full Disk Access.",
                            comment: ""
                        ),
                        Int64(viewModel.currentModeInaccessibleCount)
                    )
                    : NSLocalizedString(
                        "Some protected caches are skipped without Full Disk Access.",
                        comment: ""
                    )
            )
            .font(Theme.Font.micro)
            .foregroundStyle(Theme.secondaryInk)
            .lineLimit(1)
            Spacer(minLength: 6)
            Button("Grant Access") {
                viewModel.openFullDiskAccessSettings()
            }
            .buttonStyle(.link)
            .font(Theme.Font.micro.weight(.semibold))
            Button {
                viewModel.isFDABannerDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.mutedInk)
                    .frame(width: 18, height: 18)
                    .v2InteractiveSurface()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Theme.warning.opacity(0.08))
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.critical)
            Text(message)
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.critical)
                .lineLimit(2)
            Spacer(minLength: 6)
            Button {
                viewModel.executionErrorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.mutedInk)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Theme.critical.opacity(0.08))
    }

    // MARK: - Mode Switcher Body

    @ViewBuilder
    private var activeModeContent: some View {
        switch viewModel.mode {
        case .clean:
            CleanModeView(viewModel: viewModel)
        case .purge:
            PurgeModeView(viewModel: viewModel)
        case .analyze:
            AnalyzeModeView(viewModel: viewModel)
        case .uninstall:
            UninstallModeView(viewModel: viewModel)
        }
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        let summary = viewModel.selectionSummary
        return HStack(spacing: 10) {
            if summary.selectedCount > 0 {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            format: NSLocalizedString("Selected %lld items · Est. %@", comment: ""),
                            Int64(summary.selectedCount),
                            Formatters.bytes(summary.totalBytes)
                        )
                    )
                    .font(Theme.Font.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)

                    if summary.trashBytes > 0 && summary.commandBytes > 0 {
                        Text(
                            String(
                                format: NSLocalizedString("Trash %@ · Command %@", comment: ""),
                                Formatters.bytes(summary.trashBytes),
                                Formatters.bytes(summary.commandBytes)
                            )
                        )
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    } else if summary.hasManagedCommands {
                        Text("Runs fixed-argument developer tool commands after confirmation")
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Text("Items move to Trash first and stay recoverable until emptied")
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            } else {
                Text(idleBottomHint)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            LynxActionPillButton(
                title: "Open Trash",
                tint: Theme.secondaryInk,
                action: viewModel.openTrash
            )

            LynxActionPillButton(
                title: primaryActionTitle(hasCommands: summary.hasManagedCommands),
                tint: summary.hasManagedCommands ? Theme.warning : Theme.disk,
                isProminent: true,
                action: viewModel.prepareCleanupFromCurrentSelection
            )
            .disabled(summary.selectedCount == 0 || viewModel.isExecuting || viewModel.showExecutionOverlay)
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
        .background(Theme.dockSurface)
    }

    private var idleBottomHint: String {
        switch viewModel.mode {
        case .clean:
            return NSLocalizedString("Preview caches above and select safe items to clean.", comment: "")
        case .purge:
            return NSLocalizedString("Select dormant project artifacts to move to Trash.", comment: "")
        case .analyze:
            return NSLocalizedString("Explore folder sizes with arrows, Space to Quick Look, or select items to Trash.", comment: "")
        case .uninstall:
            return NSLocalizedString("Pick a third-party app to review its bundle and ~/Library data.", comment: "")
        }
    }

    private func primaryActionTitle(hasCommands: Bool) -> String {
        if hasCommands {
            return "Clean Selected…"
        }
        switch viewModel.mode {
        case .clean:
            return "Clean Selected…"
        case .purge, .analyze, .uninstall:
            return "Move to Trash…"
        }
    }
}

// MARK: - Whitelist Management Popover

private struct WhitelistPopoverView: View {
    let paths: [String]
    let homeURL: URL
    let onRemove: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Whitelist", systemImage: "shield.lefthalf.filled")
                    .font(Theme.Font.callout.weight(.semibold))
                Spacer()
                Text("\(paths.count)")
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
            }

            Text("Whitelisted paths are permanently skipped during Clean and Purge scans.")
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)

            Divider().overlay(Theme.divider)

            if paths.isEmpty {
                Text("No paths whitelisted yet.")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.mutedInk)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(paths, id: \.self) { path in
                            HStack(spacing: 8) {
                                Text(abbreviated(path))
                                    .font(Theme.Font.captionMono)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Button {
                                    onRemove(path)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .font(Theme.Font.callout)
                                        .foregroundStyle(Theme.secondaryInk)
                                }
                                .buttonStyle(.plain)
                                .help(NSLocalizedString("Remove from whitelist", comment: ""))
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func abbreviated(_ path: String) -> String {
        ProtectedPathGuard.abbreviatedPath(path, homeURL: homeURL)
    }
}

// MARK: - Confirmation Sheet (Trash + Exact Command Preview)

private struct StudioConfirmationSheet: View {
    let plan: PreparedStudioCleanupPlan
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: plan.hasManagedCommands ? "terminal.fill" : "trash.circle.fill")
                    .font(Theme.Font.title2)
                    .foregroundStyle(plan.hasManagedCommands ? Theme.warning : Theme.disk)
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        LocalizedStringKey(
                            plan.hasManagedCommands
                                ? "Confirm cleanup & tool commands"
                                : "Confirm move to Trash"
                        )
                    )
                        .font(Theme.Font.title3.weight(.semibold))
                    Text(
                        String(
                            format: NSLocalizedString("%lld tasks · Est. %@", comment: ""),
                            Int64(plan.tasks.count),
                            Formatters.bytes(plan.totalEstimatedBytes)
                        )
                    )
                    .font(Theme.Font.captionMono)
                    .foregroundStyle(Theme.secondaryInk)
                }
                Spacer()
            }

            if plan.estimatedTrashBytes > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.health)
                    Text(
                        String(
                            format: NSLocalizedString(
                                "File & cache targets (%@) move to Finder Trash and remain recoverable.",
                                comment: ""
                            ),
                            Formatters.bytes(plan.estimatedTrashBytes)
                        )
                    )
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.secondaryInk)
                }
            }

            if !plan.commandPreviews.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Exact commands to run directly (no shell)", systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.Font.caption.weight(.semibold))
                        .foregroundStyle(Theme.warning)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(plan.commandPreviews, id: \.self) { preview in
                            Text(preview)
                                .font(Theme.Font.captionMono)
                                .foregroundStyle(Theme.ink)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.controlTrack)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    Text("Managed tool cleanup commands purge caches directly and cannot be restored from Trash.")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                }
                .padding(10)
                .background(Theme.warning.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.tasks) { task in
                        HStack {
                            Text(task.title)
                                .font(Theme.Font.caption)
                                .lineLimit(1)
                            Spacer()
                            Text(Formatters.bytes(task.estimatedBytes))
                                .font(Theme.Font.captionMono)
                                .foregroundStyle(Theme.secondaryInk)
                        }
                    }
                }
            }
            .frame(maxHeight: 140)
            .padding(8)
            .background(Theme.cardFill)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))

            HStack {
                Spacer()
                LynxActionPillButton(title: "Cancel", tint: Theme.secondaryInk, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                LynxActionPillButton(
                    title: plan.hasManagedCommands ? "Confirm & Clean" : "Move to Trash",
                    tint: plan.hasManagedCommands ? Theme.warning : Theme.disk,
                    isProminent: true,
                    action: onConfirm
                )
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}

// MARK: - Live Execution & Verification Overlay

private struct StudioExecutionOverlay: View {
    @ObservedObject var viewModel: DiskCleanupStudioViewModel
    @State private var expandedLogTaskIDs: Set<String> = []

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                if viewModel.isExecuting {
                    ProgressView()
                        .controlSize(.small)
                    Text("Cleaning selected targets…")
                        .font(Theme.Font.callout.weight(.semibold))
                } else {
                    Image(systemName: "checkmark.seal.fill")
                        .font(Theme.Font.title3)
                        .foregroundStyle(Theme.health)
                    Text("Cleanup finished")
                        .font(Theme.Font.callout.weight(.semibold))
                }
                Spacer()
                if viewModel.isExecuting {
                    LynxActionPillButton(
                        title: "Stop",
                        tint: Theme.critical,
                        action: viewModel.stopActiveExecution
                    )
                }
            }

            if let verification = viewModel.capacityVerification, !viewModel.isExecuting {
                capacitySummaryCard(verification)
            }

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(viewModel.liveTaskStates) { task in
                        V2Card {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    statusIcon(for: task.phase)
                                    Text(task.title)
                                        .font(Theme.Font.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Spacer()
                                    if let err = task.errorMessage {
                                        Text(err)
                                            .font(Theme.Font.micro)
                                            .foregroundStyle(Theme.warning)
                                            .lineLimit(1)
                                    } else if task.trashedCount > 0 {
                                        Text(
                                            String(
                                                format: NSLocalizedString("%lld moved to Trash", comment: ""),
                                                Int64(task.trashedCount)
                                            )
                                        )
                                        .font(Theme.Font.microMono)
                                        .foregroundStyle(Theme.health)
                                    } else if let code = task.exitCode {
                                        Text(
                                            String(
                                                format: NSLocalizedString("Exit %d · %.1fs", comment: ""),
                                                code,
                                                task.duration
                                            )
                                        )
                                        .font(Theme.Font.microMono)
                                        .foregroundStyle(code == 0 ? Theme.health : Theme.critical)
                                    }

                                    if !task.logLines.isEmpty {
                                        Button {
                                            if expandedLogTaskIDs.contains(task.id) {
                                                expandedLogTaskIDs.remove(task.id)
                                            } else {
                                                expandedLogTaskIDs.insert(task.id)
                                            }
                                        } label: {
                                            Label(
                                                LocalizedStringKey(expandedLogTaskIDs.contains(task.id) ? "Hide Log" : "Log"),
                                                systemImage: expandedLogTaskIDs.contains(task.id) ? "chevron.up" : "terminal"
                                            )
                                            .font(Theme.Font.micro.weight(.medium))
                                            .foregroundStyle(Theme.selection)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }

                                if !task.logLines.isEmpty && (expandedLogTaskIDs.contains(task.id) || task.phase == .running) {
                                    ScrollView {
                                        Text(task.logLines.joined(separator: "\n"))
                                            .font(Theme.Font.microMono)
                                            .foregroundStyle(Theme.secondaryInk)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .textSelection(.enabled)
                                    }
                                    .frame(maxHeight: 96)
                                    .padding(6)
                                    .background(Theme.controlTrack)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                        }
                    }
                }
            }

            if !viewModel.isExecuting {
                HStack(spacing: 8) {
                    Spacer()
                    LynxActionPillButton(
                        title: "Open Trash",
                        tint: Theme.secondaryInk,
                        action: viewModel.openTrash
                    )
                    LynxActionPillButton(
                        title: "Rescan",
                        tint: Theme.disk,
                        action: { viewModel.dismissExecutionOverlay(rescan: true) }
                    )
                    LynxActionPillButton(
                        title: "Done",
                        tint: Theme.selection,
                        isProminent: true,
                        action: { viewModel.dismissExecutionOverlay(rescan: false) }
                    )
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VisualEffectBackdrop(material: .windowBackground))
    }

    private func capacitySummaryCard(_ verification: DiskCapacityVerification) -> some View {
        V2Card(accentTint: Theme.health) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Volume free space check")
                        .font(Theme.Font.caption.weight(.semibold))
                    Text("Items moved to Trash stay recoverable until Trash is emptied in Finder.")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                }
                Spacer()
                if let before = verification.beforeBytes, let after = verification.afterBytes {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(Formatters.bytes(before)) → \(Formatters.bytes(after))")
                            .font(Theme.Font.captionMono.weight(.semibold))
                            .monospacedDigit()
                        if let delta = verification.observedDelta, delta > 0 {
                            Text("+\(Formatters.bytes(UInt64(delta)))")
                                .font(Theme.Font.microMono.weight(.semibold))
                                .foregroundStyle(Theme.health)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func statusIcon(for phase: StudioLiveTaskState.Phase) -> some View {
        switch phase {
        case .queued:
            Image(systemName: "clock")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.mutedInk)
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .finished(let outcome):
            switch outcome {
            case .succeeded:
                Image(systemName: "checkmark.circle.fill")
                    .font(Theme.Font.callout)
                    .foregroundStyle(Theme.health)
            case .partial, .stale, .skippedRunning, .unavailable:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(Theme.Font.callout)
                    .foregroundStyle(Theme.warning)
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .font(Theme.Font.callout)
                    .foregroundStyle(Theme.critical)
            case .cancelled:
                Image(systemName: "stop.circle.fill")
                    .font(Theme.Font.callout)
                    .foregroundStyle(Theme.secondaryInk)
            }
        }
    }
}
