import AppKit
import os
import Quartz
import SwiftUI

// MARK: - Mode 1: Clean

struct CleanModeView: View {
    @ObservedObject var viewModel: DiskCleanupStudioViewModel

    private let cleanGroupOrder: [CleanupGroupKey] = [
        .developerCaches,
        .appAndBrowserCaches,
        .localAIModels,
        .trashAndSnapshots,
    ]

    var body: some View {
        if viewModel.isScanningClean && viewModel.cleanItems.isEmpty {
            StudioLoadingPlaceholder(title: "Scanning caches and developer tools…")
        } else {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(cleanGroupOrder) { group in
                        let items = viewModel.cleanItems(in: group)
                        if !items.isEmpty {
                            cleanGroupCard(group: group, items: items)
                        }
                    }
                    if viewModel.hasScannedClean && viewModel.cleanItems.isEmpty {
                        StudioEmptyPlaceholder(
                            systemName: "sparkles",
                            title: "Everything looks clean",
                            subtitle: "No rebuildable cache or developer clutter above threshold was found."
                        )
                    }
                }
                .padding(14)
            }
        }
    }

    private func cleanGroupCard(group: CleanupGroupKey, items: [CleanupCandidateItem]) -> some View {
        let isExpanded = viewModel.expandedCleanGroups.contains(group)
        let safeEligible = items.filter(\.isEligibleForBulkSafeSelect)
        let allSafeSelected = !safeEligible.isEmpty
            && safeEligible.allSatisfy { viewModel.selectedCleanIDs.contains($0.id) }
        let totalBytes = viewModel.cleanGroupTotalBytes(group)

        return V2Card {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button {
                        viewModel.toggleGroupExpanded(group)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(Theme.Font.micro.weight(.semibold))
                                .foregroundStyle(Theme.secondaryInk)
                                .frame(width: 12)
                            Image(systemName: groupIcon(for: group))
                                .font(Theme.Font.callout.weight(.semibold))
                                .foregroundStyle(groupTint(for: group))
                            Text(LocalizedStringKey(group.rawValue))
                                .font(Theme.Font.callout.weight(.semibold))
                                .foregroundStyle(Theme.ink)
                            if group == .localAIModels {
                                Text("Manual only")
                                    .font(Theme.Font.micro)
                                    .foregroundStyle(Theme.mutedInk)
                            }
                        }
                        .v2InteractiveSurface()
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(LocalizedStringKey(isExpanded ? "Expanded" : "Collapsed"))

                    Spacer(minLength: 6)

                    if totalBytes > 0 {
                        Text(Formatters.bytes(totalBytes))
                            .font(Theme.Font.captionMono.weight(.semibold))
                            .foregroundStyle(Theme.secondaryInk)
                            .monospacedDigit()
                    }

                    if !safeEligible.isEmpty {
                        Button(LocalizedStringKey(allSafeSelected ? "Clear safe" : "Select safe")) {
                            viewModel.toggleSelectSafeItems(inGroup: group)
                        }
                        .buttonStyle(.plain)
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(Theme.selection)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.selectionSoft)
                        .clipShape(Capsule(style: .circular))
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 36)

                if isExpanded {
                    Divider().overlay(Theme.divider)
                    VStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 {
                                Divider().overlay(Theme.divider)
                            }
                            CleanCandidateRow(
                                item: item,
                                isSelected: viewModel.selectedCleanIDs.contains(item.id),
                                onToggle: { viewModel.toggleCleanSelection(item) },
                                onReveal: { url in viewModel.revealInFinder(url) },
                                onWhitelist: { url in viewModel.addToWhitelist(url) }
                            )
                        }
                    }
                }
            }
        }
    }

    private func groupIcon(for group: CleanupGroupKey) -> String {
        switch group {
        case .developerCaches: return "hammer.fill"
        case .appAndBrowserCaches: return "square.stack.3d.up.fill"
        case .localAIModels: return "cpu"
        case .trashAndSnapshots: return "clock.arrow.circlepath"
        default: return "folder"
        }
    }

    private func groupTint(for group: CleanupGroupKey) -> Color {
        switch group {
        case .developerCaches: return Theme.disk
        case .appAndBrowserCaches: return Theme.selection
        case .localAIModels: return Theme.aiUsage
        case .trashAndSnapshots: return Theme.secondaryInk
        default: return Theme.disk
        }
    }
}

private struct CleanCandidateRow: View {
    let item: CleanupCandidateItem
    let isSelected: Bool
    let onToggle: () -> Void
    let onReveal: (URL) -> Void
    let onWhitelist: (URL) -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            if item.isSelectable {
                Button(action: onToggle) {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                        .font(Theme.Font.body)
                        .foregroundStyle(isSelected ? Theme.selection : Theme.mutedInk)
                        .frame(width: 20, height: 20)
                        .v2InteractiveSurface()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(LocalizedStringKey(item.title))
                .accessibilityValue(LocalizedStringKey(isSelected ? "Selected" : "Not selected"))
            } else {
                Image(systemName: "info.circle")
                    .font(Theme.Font.callout)
                    .foregroundStyle(Theme.mutedInk)
                    .frame(width: 20, height: 20)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(item.title))
                    .font(Theme.Font.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(item.managedCommand != nil ? Theme.Font.microMono : Theme.Font.micro)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let notesKey = item.notesKey, !notesKey.isEmpty {
                    Text(LocalizedStringKey(notesKey))
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if item.isSelectable { onToggle() }
            }

            Spacer(minLength: 8)

            if item.estimatedBytes > 0 {
                Text(Formatters.bytes(item.estimatedBytes))
                    .font(Theme.Font.captionMono.weight(.semibold))
                    .monospacedDigit()
            }

            if item.isSelectable {
                RiskBadge(risk: item.risk)
                StrategyBadge(isCommand: item.managedCommand != nil)
            }

            if let url = item.primaryURL {
                HStack(spacing: 4) {
                    RowIconButton(
                        systemName: "folder",
                        help: NSLocalizedString("Reveal in Finder", comment: ""),
                        action: { onReveal(url) }
                    )
                    RowIconButton(
                        systemName: "shield.slash",
                        help: NSLocalizedString("Add to whitelist", comment: ""),
                        action: { onWhitelist(url) }
                    )
                }
                .opacity(isHovered ? 1 : 0.7)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isHovered ? Theme.hoverFill : Color.clear)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Mode 2: Purge

struct PurgeModeView: View {
    @ObservedObject var viewModel: DiskCleanupStudioViewModel

    var body: some View {
        VStack(spacing: 0) {
            workspaceToolbar
            Divider().overlay(Theme.divider)

            if viewModel.workspaceRoots.isEmpty {
                StudioEmptyPlaceholder(
                    systemName: "folder.badge.plus",
                    title: "Add a code workspace to scan",
                    subtitle: "Scan project folders for rebuildable node_modules, target, .build, dist, Pods, and .venv directories.",
                    actionTitle: "Add Workspace Folder",
                    action: viewModel.pickAndAddWorkspaceRoot
                )
            } else if viewModel.isScanningPurge && viewModel.purgeItems.isEmpty {
                StudioLoadingPlaceholder(title: "Scanning workspaces for project artifacts…")
            } else if viewModel.filteredPurgeItems.isEmpty {
                StudioEmptyPlaceholder(
                    systemName: "checkmark.circle",
                    title: "No matching project artifacts",
                    subtitle: "Try switching the age filter or adding another code folder."
                )
            } else {
                ScrollView {
                    V2Card {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(viewModel.filteredPurgeItems.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 {
                                    Divider().overlay(Theme.divider)
                                }
                                PurgeProjectRow(
                                    item: item,
                                    isSelected: viewModel.selectedPurgeIDs.contains(item.id),
                                    onToggle: { viewModel.togglePurgeSelection(item) },
                                    onReveal: { url in viewModel.revealInFinder(url) },
                                    onWhitelist: { url in viewModel.addToWhitelist(url) }
                                )
                            }
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    private var workspaceToolbar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(viewModel.workspaceRoots, id: \.self) { rootPath in
                        let displayPath = abbreviatedPath(rootPath)
                        HStack(spacing: 4) {
                            Text(displayPath)
                                .font(Theme.Font.microMono)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 220, alignment: .leading)
                            Button {
                                viewModel.removeWorkspaceRoot(rootPath)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(Theme.Font.micro.weight(.semibold))
                                    .foregroundStyle(Theme.mutedInk)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove workspace")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.controlTrack)
                        .clipShape(Capsule(style: .circular))
                        .help(displayPath)
                    }
                }
            }

            Button {
                viewModel.pickAndAddWorkspaceRoot()
            } label: {
                Label("Add folder", systemImage: "plus")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.selection)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Theme.selectionSoft)
                    .clipShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)

            LynxSegmentedPill(
                options: PurgeActivityFilter.allCases,
                selection: viewModel.purgeFilter,
                title: \.rawValue,
                minItemWidth: 38,
                itemHeight: 20,
                onSelect: { viewModel.purgeFilter = $0 }
            )

            if !viewModel.filteredPurgeItems.filter(\.isEligibleForBulkSafeSelect).isEmpty {
                Button("Select dormant") {
                    viewModel.toggleSelectDormantProjects()
                }
                .buttonStyle(.plain)
                .font(Theme.Font.micro.weight(.semibold))
                .foregroundStyle(Theme.selection)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Theme.selectionSoft)
                .clipShape(Capsule(style: .circular))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private func abbreviatedPath(_ path: String) -> String {
        ProtectedPathGuard.abbreviatedPath(path, homeURL: viewModel.homeURL)
    }
}

private struct PurgeProjectRow: View {
    let item: CleanupCandidateItem
    let isSelected: Bool
    let onToggle: () -> Void
    let onReveal: (URL) -> Void
    let onWhitelist: (URL) -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onToggle) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(Theme.Font.body)
                    .foregroundStyle(isSelected ? Theme.selection : Theme.mutedInk)
                    .frame(width: 20, height: 20)
                    .v2InteractiveSurface()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.title)
            .accessibilityValue(LocalizedStringKey(isSelected ? "Selected" : "Not selected"))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(Theme.Font.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(item.subtitle)
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.disk)
                        .lineLimit(1)
                }
                if let projectPath = item.notesKey {
                    Text(projectPath)
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)

            Spacer(minLength: 8)

            if item.isProtectedActive {
                Text("Active (<7d)")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.health)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.health.opacity(0.14))
                    .clipShape(Capsule(style: .circular))
            } else if let mod = item.lastModifiedAt {
                Text(Formatters.relativeModifiedTime(mod))
                    .font(Theme.Font.micro)
                    .foregroundStyle(Theme.mutedInk)
            }

            Text(Formatters.bytes(item.estimatedBytes))
                .font(Theme.Font.captionMono.weight(.semibold))
                .monospacedDigit()
                .frame(minWidth: 64, alignment: .trailing)

            if let url = item.primaryURL {
                HStack(spacing: 4) {
                    RowIconButton(
                        systemName: "folder",
                        help: NSLocalizedString("Reveal in Finder", comment: ""),
                        action: { onReveal(url) }
                    )
                    RowIconButton(
                        systemName: "shield.slash",
                        help: NSLocalizedString("Add to whitelist", comment: ""),
                        action: { onWhitelist(url) }
                    )
                }
                .opacity(isHovered ? 1 : 0.7)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isHovered ? Theme.hoverFill : Color.clear)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Mode 3: Analyze (Tree + Large Files + Keyboard Navigation + Quick Look)

struct AnalyzeModeView: View {
    @ObservedObject var viewModel: DiskCleanupStudioViewModel
    @FocusState private var isListFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isKeyboardNavigationEnabled: Bool {
        !viewModel.showExecutionOverlay && viewModel.pendingPlan == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            analyzeToolbar
            Divider().overlay(Theme.divider)

            if viewModel.isScanningAnalyze {
                analyzeScanningState
            } else if let error = viewModel.analyzeErrorMessage {
                StudioEmptyPlaceholder(
                    systemName: "exclamationmark.triangle",
                    title: "Scan unavailable",
                    subtitle: error,
                    actionTitle: "Choose Folder",
                    action: viewModel.pickAndScanAnalyzeRoot
                )
            } else if viewModel.analyzeSubView == .tree {
                analyzeTreeContent
            } else {
                analyzeLargeFilesContent
            }

            Divider().overlay(Theme.divider)
            keyboardHintsBar
        }
        .focusable()
        .focused($isListFocused)
        .focusEffectDisabled()
        .onAppear {
            if isKeyboardNavigationEnabled {
                isListFocused = true
            }
        }
        .onChange(of: viewModel.analyzeFocusedRowID) { _, _ in
            DiskCleanupQuickLookCoordinator.shared.updatePreviewIfVisible(for: viewModel.analyzeFocusedURL)
        }
        .onChange(of: viewModel.analyzeSubView) { _, _ in
            DiskCleanupQuickLookCoordinator.shared.updatePreviewIfVisible(for: viewModel.analyzeFocusedURL)
        }
        .onChange(of: viewModel.isScanningAnalyze) { wasScanning, isNowScanning in
            if wasScanning && !isNowScanning && isKeyboardNavigationEnabled {
                isListFocused = true
            }
        }
        .onChange(of: viewModel.showExecutionOverlay) { _, showing in
            if !showing && viewModel.pendingPlan == nil {
                isListFocused = true
            }
        }
        .onChange(of: viewModel.pendingPlan == nil) { _, isNil in
            if isNil && !viewModel.showExecutionOverlay {
                isListFocused = true
            }
        }
        .onKeyPress(.upArrow) {
            guard isKeyboardNavigationEnabled else { return .ignored }
            viewModel.moveAnalyzeFocus(delta: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard isKeyboardNavigationEnabled else { return .ignored }
            viewModel.moveAnalyzeFocus(delta: 1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard isKeyboardNavigationEnabled else { return .ignored }
            viewModel.openFocusedAnalyzeNode()
            return .handled
        }
        .onKeyPress(.return) {
            guard isKeyboardNavigationEnabled else { return .ignored }
            viewModel.openFocusedAnalyzeNode()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard isKeyboardNavigationEnabled else { return .ignored }
            viewModel.navigateAnalyzeParent()
            return .handled
        }
        .onKeyPress(.delete) {
            guard isKeyboardNavigationEnabled else { return .ignored }
            viewModel.navigateAnalyzeParent()
            return .handled
        }
        .onKeyPress(.space) {
            guard isKeyboardNavigationEnabled else { return .ignored }
            if let url = viewModel.analyzeFocusedURL {
                DiskCleanupQuickLookCoordinator.shared.togglePreview(for: url)
                return .handled
            }
            return .ignored
        }
        .background {
            Button("") {
                guard isKeyboardNavigationEnabled, let url = viewModel.analyzeFocusedURL else { return }
                viewModel.revealInFinder(url)
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!isKeyboardNavigationEnabled || viewModel.analyzeFocusedURL == nil)
            .opacity(0)
            .frame(width: 0, height: 0)
        }
    }

    private var analyzeToolbar: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Home (~)") {
                    viewModel.selectAnalyzeRoot(viewModel.homeURL)
                }
                Button("Library (~/Library)") {
                    viewModel.selectAnalyzeRoot(viewModel.homeURL.appendingPathComponent("Library", isDirectory: true))
                }
                Button("Macintosh HD (/)") {
                    viewModel.selectAnalyzeRoot(URL(fileURLWithPath: "/", isDirectory: true))
                }
                Divider()
                Button("Choose Folder…") {
                    viewModel.pickAndScanAnalyzeRoot()
                }
            } label: {
                Label(viewModel.analyzeRootURL.lastPathComponent.isEmpty ? "/" : viewModel.analyzeRootURL.lastPathComponent, systemImage: "folder.fill")
                    .font(Theme.Font.caption.weight(.semibold))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if viewModel.analyzeSubView == .tree && viewModel.analyzeBreadcrumbs.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        let subCrumbs = Array(viewModel.analyzeBreadcrumbs.dropFirst())
                        ForEach(Array(subCrumbs.enumerated()), id: \.element.id) { idx, crumb in
                            Image(systemName: "chevron.right")
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.mutedInk)
                            Button(crumb.name) {
                                viewModel.selectAnalyzeBreadcrumb(crumb)
                            }
                            .buttonStyle(.plain)
                            .font(Theme.Font.micro.weight(idx == subCrumbs.count - 1 ? .semibold : .regular))
                            .foregroundStyle(idx == subCrumbs.count - 1 ? Theme.ink : Theme.secondaryInk)
                        }
                    }
                }
            } else {
                Spacer()
            }

            LynxSegmentedPill(
                options: AnalyzeSubView.allCases,
                selection: viewModel.analyzeSubView,
                title: \.rawValue,
                minItemWidth: 56,
                itemHeight: 20,
                onSelect: { subView in
                    viewModel.analyzeSubView = subView
                    viewModel.selectedAnalyzeIDs = []
                    viewModel.analyzeFocusedRowID = subView == .tree
                        ? viewModel.analyzeVisibleTreeChildren.first?.id
                        : viewModel.analyzeLargeFiles.first?.id
                    if isKeyboardNavigationEnabled {
                        isListFocused = true
                    }
                }
            )
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
    }

    private var analyzeScanningState: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Scanning disk layout…")
                .font(Theme.Font.callout.weight(.semibold))
            if let progress = viewModel.analyzeProgress {
                Text(
                    String(
                        format: NSLocalizedString("%lld items · %@", comment: ""),
                        Int64(progress.scannedItems),
                        Formatters.bytes(progress.scannedBytes)
                    )
                )
                .font(Theme.Font.captionMono)
                .foregroundStyle(Theme.secondaryInk)
                .monospacedDigit()
                Text(progress.currentPath)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 460)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var analyzeTreeContent: some View {
        let children = viewModel.analyzeVisibleTreeChildren
        let parentTotal = max(1, viewModel.analyzeCurrentNode?.allocatedBytes ?? 1)
        return Group {
            if children.isEmpty {
                StudioEmptyPlaceholder(
                    systemName: "folder",
                    title: "Empty folder",
                    subtitle: "No readable files or subfolders inside this directory."
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        V2Card {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(children.enumerated()), id: \.element.id) { idx, node in
                                    if idx > 0 {
                                        Divider().overlay(Theme.divider)
                                    }
                                    let fraction = Double(node.allocatedBytes) / Double(parentTotal)
                                    let canTrash = viewModel.canTrashAnalyzeURL(node.url)
                                    AnalyzeTreeRow(
                                        node: node,
                                        fraction: fraction,
                                        isFocusedRow: viewModel.analyzeFocusedRowID == node.id,
                                        isSelectedForTrash: viewModel.selectedAnalyzeIDs.contains(node.id),
                                        canTrash: canTrash,
                                        onFocus: {
                                            viewModel.analyzeFocusedRowID = node.id
                                            if isKeyboardNavigationEnabled {
                                                isListFocused = true
                                            }
                                        },
                                        onOpen: { viewModel.drillIntoAnalyzeNode(node) },
                                        onToggleTrash: { viewModel.toggleAnalyzeSelection(id: node.id, url: node.url) },
                                        onQuickLook: { DiskCleanupQuickLookCoordinator.shared.togglePreview(for: node.url) },
                                        onReveal: { viewModel.revealInFinder(node.url) }
                                    )
                                    .id(node.id)
                                }
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: viewModel.analyzeFocusedRowID) { _, focusedID in
                        guard let focusedID else { return }
                        if reduceMotion {
                            proxy.scrollTo(focusedID, anchor: .center)
                        } else {
                            withAnimation(.easeInOut(duration: 0.12)) {
                                proxy.scrollTo(focusedID, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    private var analyzeLargeFilesContent: some View {
        Group {
            if viewModel.analyzeLargeFiles.isEmpty {
                StudioEmptyPlaceholder(
                    systemName: "doc.text.magnifyingglass",
                    title: "No large files found",
                    subtitle: "Files over 100 MB (or over 50 MB and 90+ days old) appear here."
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        V2Card {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(viewModel.analyzeLargeFiles.enumerated()), id: \.element.id) { idx, file in
                                    if idx > 0 {
                                        Divider().overlay(Theme.divider)
                                    }
                                    let canTrash = viewModel.canTrashAnalyzeURL(file.url)
                                    AnalyzeLargeFileRow(
                                        file: file,
                                        displayParentPath: ProtectedPathGuard.abbreviatedPath(
                                            file.parentPath,
                                            homeURL: viewModel.homeURL
                                        ),
                                        isFocusedRow: viewModel.analyzeFocusedRowID == file.id,
                                        isSelectedForTrash: viewModel.selectedAnalyzeIDs.contains(file.id),
                                        canTrash: canTrash,
                                        onFocus: {
                                            viewModel.analyzeFocusedRowID = file.id
                                            if isKeyboardNavigationEnabled {
                                                isListFocused = true
                                            }
                                        },
                                        onToggleTrash: { viewModel.toggleAnalyzeSelection(id: file.id, url: file.url) },
                                        onQuickLook: { DiskCleanupQuickLookCoordinator.shared.togglePreview(for: file.url) },
                                        onReveal: { viewModel.revealInFinder(file.url) }
                                    )
                                    .id(file.id)
                                }
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: viewModel.analyzeFocusedRowID) { _, focusedID in
                        guard let focusedID else { return }
                        if reduceMotion {
                            proxy.scrollTo(focusedID, anchor: .center)
                        } else {
                            withAnimation(.easeInOut(duration: 0.12)) {
                                proxy.scrollTo(focusedID, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Bottom hint bar displaying keyboard shortcuts, optional snapshot freshness status, and current folder totals.
    private var keyboardHintsBar: some View {
        HStack(spacing: 8) {
            Text("↑↓ Select · → Open · ← Back · Space Quick Look · ⌘R Finder")
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if !viewModel.isScanningAnalyze, let meta = viewModel.analyzeSnapshotMetadata {
                analyzeFreshnessBadge(meta)
            }
            if let current = viewModel.analyzeCurrentNode {
                Text(
                    String(
                        format: NSLocalizedString("%@ · %lld items", comment: ""),
                        Formatters.bytes(current.allocatedBytes),
                        Int64(current.itemCount)
                    )
                )
                .font(Theme.Font.microMono)
                .foregroundStyle(Theme.secondaryInk)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 24)
    }

    /// Renders either an amber refresh pill when disk contents changed or a muted snapshot age indicator on disk-cache hits.
    @ViewBuilder
    private func analyzeFreshnessBadge(_ meta: AnalyzeSnapshotMetadata) -> some View {
        if meta.isPossiblyStale {
            Button {
                viewModel.refreshCurrentMode()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.clockwise")
                        .font(Theme.Font.micro.weight(.semibold))
                    Text("Disk changed · Refresh")
                        .font(Theme.Font.micro.weight(.semibold))
                }
                .foregroundStyle(Theme.warning)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Theme.warning.opacity(0.14))
                .clipShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isExecuting || viewModel.showExecutionOverlay)
            .help(NSLocalizedString("Disk contents changed since this snapshot was captured. Click to scan live.", comment: ""))
        } else if meta.isFromDiskCache {
            let ageText = viewModel.formattedAnalyzeSnapshotAge(for: meta)
            Text(
                String(
                    format: NSLocalizedString("Snapshot · %@", comment: ""),
                    ageText
                )
            )
            .font(Theme.Font.micro)
            .foregroundStyle(Theme.mutedInk)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .help(NSLocalizedString("Loaded from local disk snapshot. Press Rescan to scan live.", comment: ""))
        }
    }
}

private struct AnalyzeTreeRow: View {
    let node: SpaceTreeNode
    let fraction: Double
    let isFocusedRow: Bool
    let isSelectedForTrash: Bool
    let canTrash: Bool
    let onFocus: () -> Void
    let onOpen: () -> Void
    let onToggleTrash: () -> Void
    let onQuickLook: () -> Void
    let onReveal: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleTrash) {
                Image(systemName: isSelectedForTrash ? "checkmark.square.fill" : "square")
                    .font(Theme.Font.callout)
                    .foregroundStyle(
                        !canTrash ? Theme.mutedInk.opacity(0.35)
                            : (isSelectedForTrash ? Theme.selection : Theme.mutedInk)
                    )
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .disabled(!canTrash)
            .accessibilityLabel(node.name)
            .accessibilityValue(LocalizedStringKey(isSelectedForTrash ? "Selected" : "Not selected"))
            .help(
                canTrash
                    ? NSLocalizedString("Select to move to Trash", comment: "")
                    : NSLocalizedString("Protected path cannot be moved to Trash", comment: "")
            )

            Image(systemName: node.isDirectory ? "folder.fill" : "doc.fill")
                .font(Theme.Font.callout)
                .foregroundStyle(node.isDirectory ? Theme.disk : Theme.secondaryInk)
                .frame(width: 16)

            Text(node.name)
                .font(Theme.Font.subheadline.weight(node.isDirectory ? .medium : .regular))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 120, maxWidth: 210, alignment: .leading)

            LynxProgressBar(value: fraction, tint: node.isDirectory ? Theme.disk : Theme.selection, height: 5)
                .frame(minWidth: 80, maxWidth: .infinity)

            Text(Formatters.percent(fraction))
                .font(Theme.Font.microMono)
                .foregroundStyle(Theme.mutedInk)
                .monospacedDigit()
                .frame(width: 38, alignment: .trailing)

            Text(Formatters.bytes(node.allocatedBytes))
                .font(Theme.Font.captionMono.weight(.semibold))
                .monospacedDigit()
                .frame(width: 68, alignment: .trailing)

            HStack(spacing: 2) {
                RowIconButton(
                    systemName: "eye",
                    help: NSLocalizedString("Quick Look (Space)", comment: ""),
                    action: onQuickLook
                )
                RowIconButton(
                    systemName: "folder",
                    help: NSLocalizedString("Reveal in Finder (⌘R)", comment: ""),
                    action: onReveal
                )
            }
            .opacity(isHovered || isFocusedRow ? 1 : 0.6)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(isFocusedRow ? Theme.selectionSoft : (isHovered ? Theme.hoverFill : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onFocus()
            if node.isDirectory { onOpen() } else { onQuickLook() }
        }
        .onTapGesture(count: 1) {
            onFocus()
        }
        .onHover { isHovered = $0 }
    }
}

private struct AnalyzeLargeFileRow: View {
    let file: FastLargeFileEntry
    let displayParentPath: String
    let isFocusedRow: Bool
    let isSelectedForTrash: Bool
    let canTrash: Bool
    let onFocus: () -> Void
    let onToggleTrash: () -> Void
    let onQuickLook: () -> Void
    let onReveal: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleTrash) {
                Image(systemName: isSelectedForTrash ? "checkmark.square.fill" : "square")
                    .font(Theme.Font.callout)
                    .foregroundStyle(
                        !canTrash ? Theme.mutedInk.opacity(0.35)
                            : (isSelectedForTrash ? Theme.selection : Theme.mutedInk)
                    )
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .disabled(!canTrash)
            .accessibilityLabel(file.name)
            .accessibilityValue(LocalizedStringKey(isSelectedForTrash ? "Selected" : "Not selected"))
            .help(
                canTrash
                    ? NSLocalizedString("Select to move to Trash", comment: "")
                    : NSLocalizedString("Protected path cannot be moved to Trash", comment: "")
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(Theme.Font.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(displayParentPath)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Text(Formatters.relativeModifiedTime(file.modifiedAt))
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)

            Text(Formatters.bytes(file.allocatedBytes))
                .font(Theme.Font.captionMono.weight(.semibold))
                .monospacedDigit()
                .frame(width: 68, alignment: .trailing)

            HStack(spacing: 2) {
                RowIconButton(
                    systemName: "eye",
                    help: NSLocalizedString("Quick Look (Space)", comment: ""),
                    action: onQuickLook
                )
                RowIconButton(
                    systemName: "folder",
                    help: NSLocalizedString("Reveal in Finder (⌘R)", comment: ""),
                    action: onReveal
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(isFocusedRow ? Theme.selectionSoft : (isHovered ? Theme.hoverFill : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onQuickLook)
        .onTapGesture(count: 1, perform: onFocus)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Mode 4: Uninstall

struct UninstallModeView: View {
    @ObservedObject var viewModel: DiskCleanupStudioViewModel

    var body: some View {
        if viewModel.isScanningUninstall && viewModel.uninstallApps.isEmpty {
            StudioLoadingPlaceholder(title: "Scanning installed third-party apps…")
        } else if viewModel.hasScannedUninstall && viewModel.uninstallApps.isEmpty {
            StudioEmptyPlaceholder(
                systemName: "app.dashed",
                title: "No third-party applications found",
                subtitle: "Third-party apps in /Applications and ~/Applications appear here."
            )
        } else {
            HStack(spacing: 0) {
                leftAppList
                    .frame(width: 248)
                Divider().overlay(Theme.divider)
                rightDetailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var leftAppList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.mutedInk)
                TextField("Search apps…", text: $viewModel.uninstallSearchText)
                    .textFieldStyle(.plain)
                    .font(Theme.Font.caption)
                if !viewModel.uninstallSearchText.isEmpty {
                    Button {
                        viewModel.uninstallSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.mutedInk)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Theme.controlTrack)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .padding(10)

            Divider().overlay(Theme.divider)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(viewModel.filteredUninstallApps) { app in
                        let isSelected = viewModel.selectedUninstallApp?.id == app.id
                        Button {
                            viewModel.selectUninstallApp(app)
                        } label: {
                            HStack(spacing: 8) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: app.bundleURL.path))
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 24, height: 24)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(app.displayName)
                                            .font(Theme.Font.subheadline.weight(.medium))
                                            .lineLimit(1)
                                        if app.isRunning {
                                            Circle()
                                                .fill(Theme.health)
                                                .frame(width: 6, height: 6)
                                                .help(NSLocalizedString("Currently running", comment: ""))
                                        }
                                    }
                                    Text(Formatters.bytes(app.totalBytes))
                                        .font(Theme.Font.microMono)
                                        .foregroundStyle(Theme.secondaryInk)
                                        .monospacedDigit()
                                }
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .v2InteractiveSurface()
                            .background(isSelected ? Theme.selectionSoft : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityLabel(
                            app.isRunning
                                ? "\(app.displayName), \(NSLocalizedString("Currently running", comment: ""))"
                                : app.displayName
                        )
                        .accessibilityValue(Formatters.bytes(app.totalBytes))
                    }
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private var rightDetailPane: some View {
        if let app = viewModel.selectedUninstallApp {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.bundleURL.path))
                        .resizable()
                        .scaledToFit()
                        .frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(app.displayName)
                                .font(Theme.Font.title3.weight(.semibold))
                                .lineLimit(1)
                            if let version = app.version {
                                Text("v\(version)")
                                    .font(Theme.Font.microMono)
                                    .foregroundStyle(Theme.mutedInk)
                            }
                        }
                        Text(app.bundleID)
                            .font(Theme.Font.microMono)
                            .foregroundStyle(Theme.mutedInk)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(Formatters.bytes(app.totalBytes))
                        .font(Theme.Font.calloutMono.weight(.semibold))
                        .monospacedDigit()
                }
                .padding(14)

                if app.isRunning {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.warning)
                        Text("This app is currently running. Quit it before moving files to Trash.")
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.warning)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.warning.opacity(0.10))
                }

                Divider().overlay(Theme.divider)

                ScrollView {
                    V2Card {
                        VStack(spacing: 0) {
                            UninstallItemRow(
                                title: app.bundleURL.lastPathComponent,
                                subtitle: ProtectedPathGuard.abbreviatedPath(
                                    app.bundleURL.path,
                                    homeURL: viewModel.homeURL
                                ),
                                category: "Application",
                                bytes: app.bundleBytes,
                                isSelected: viewModel.selectedUninstallURLs.contains(app.bundleURL),
                                isDisabled: app.isRunning,
                                onToggle: { viewModel.toggleUninstallURL(app.bundleURL) },
                                onReveal: { viewModel.revealInFinder(app.bundleURL) }
                            )
                            ForEach(app.relatedItems) { related in
                                Divider().overlay(Theme.divider)
                                UninstallItemRow(
                                    title: related.displayName,
                                    subtitle: ProtectedPathGuard.abbreviatedPath(
                                        related.url.path,
                                        homeURL: viewModel.homeURL
                                    ),
                                    category: related.category,
                                    bytes: related.allocatedBytes,
                                    isSelected: viewModel.selectedUninstallURLs.contains(related.url),
                                    isDisabled: app.isRunning,
                                    onToggle: { viewModel.toggleUninstallURL(related.url) },
                                    onReveal: { viewModel.revealInFinder(related.url) }
                                )
                            }
                        }
                    }
                    .padding(14)
                }
            }
        } else {
            StudioEmptyPlaceholder(
                systemName: "app.dashed",
                title: "Select an application",
                subtitle: "Choose an app on the left to inspect its bundle and ~/Library data."
            )
        }
    }
}

private struct UninstallItemRow: View {
    let title: String
    let subtitle: String
    let category: String
    let bytes: UInt64
    let isSelected: Bool
    let isDisabled: Bool
    let onToggle: () -> Void
    let onReveal: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggle) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(Theme.Font.callout)
                    .foregroundStyle(isDisabled ? Theme.mutedInk.opacity(0.4) : (isSelected ? Theme.selection : Theme.mutedInk))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
            .accessibilityLabel(title)
            .accessibilityValue(LocalizedStringKey(isSelected ? "Selected" : "Not selected"))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(Theme.Font.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(LocalizedStringKey(category))
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Theme.controlTrack)
                        .clipShape(Capsule(style: .circular))
                }
                Text(subtitle)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Text(Formatters.bytes(bytes))
                .font(Theme.Font.captionMono.weight(.semibold))
                .monospacedDigit()

            RowIconButton(
                systemName: "folder",
                help: NSLocalizedString("Reveal in Finder", comment: ""),
                action: onReveal
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

// MARK: - Shared Badges, Row Controls & Placeholders

private struct RiskBadge: View {
    let risk: CleanupRiskLevel

    var body: some View {
        Text(LocalizedStringKey(label))
            .font(Theme.Font.micro.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14))
            .clipShape(Capsule(style: .circular))
    }

    private var label: String {
        switch risk {
        case .safeRebuildable: return "Rebuildable"
        case .reviewRequired: return "Review"
        case .cautionData: return "Caution"
        }
    }

    private var color: Color {
        switch risk {
        case .safeRebuildable: return Theme.health
        case .reviewRequired: return Theme.warning
        case .cautionData: return Theme.critical
        }
    }
}

private struct StrategyBadge: View {
    let isCommand: Bool

    var body: some View {
        Text(LocalizedStringKey(isCommand ? "Command" : "Trash"))
            .font(Theme.Font.micro.weight(.medium))
            .foregroundStyle(Theme.secondaryInk)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.controlTrack)
            .clipShape(Capsule(style: .circular))
    }
}

private struct RowIconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.secondaryInk)
                .frame(width: 24, height: 24)
                .v2InteractiveSurface()
                .background(Theme.hoverFill)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct StudioLoadingPlaceholder: View {
    let title: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text(LocalizedStringKey(title))
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.secondaryInk)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct StudioEmptyPlaceholder: View {
    let systemName: String
    let title: String
    let subtitle: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemName)
                .font(Theme.Font.largeTitle)
                .foregroundStyle(Theme.mutedInk)
            Text(LocalizedStringKey(title))
                .font(Theme.Font.callout.weight(.semibold))
            Text(LocalizedStringKey(subtitle))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.secondaryInk)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if let actionTitle, let action {
                LynxActionPillButton(
                    title: actionTitle,
                    tint: Theme.selection,
                    isProminent: true,
                    action: action
                )
                .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Native Quick Look Coordinator (`Space` Preview in Analyze Mode)

/// Manages macOS `QLPreviewPanel` display for the focused file or directory in `Analyze` mode.
final class DiskCleanupQuickLookCoordinator: NSObject, QLPreviewPanelDataSource, @unchecked Sendable {
    static let shared = DiskCleanupQuickLookCoordinator()
    private let currentURL = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// Opens, updates, or toggles macOS Quick Look for `url` without stealing key focus from the cleanup window.
    @MainActor
    func togglePreview(for url: URL) {
        guard let panel = QLPreviewPanel.shared() else { return }
        let previous = currentURL.withLock { $0 }
        if panel.isVisible, previous == url {
            panel.orderOut(nil)
            return
        }
        currentURL.withLock { $0 = url }
        panel.dataSource = self
        panel.reloadData()
        panel.orderFront(nil)
    }

    /// Updates the Quick Look preview item in place when the panel is already visible and row focus changes.
    @MainActor
    func updatePreviewIfVisible(for url: URL?) {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(),
              panel.isVisible else {
            return
        }
        guard let url else {
            panel.orderOut(nil)
            currentURL.withLock { $0 = nil }
            return
        }
        let previous = currentURL.withLock { $0 }
        guard previous != url else { return }
        currentURL.withLock { $0 = url }
        panel.dataSource = self
        panel.reloadData()
    }

    /// Dismisses the shared Quick Look panel if it has already been instantiated and is currently visible.
    @MainActor
    func dismissIfVisible() {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(),
              panel.isVisible else {
            return
        }
        panel.orderOut(nil)
        currentURL.withLock { $0 = nil }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        currentURL.withLock { $0 == nil ? 0 : 1 }
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard index == 0, let url = currentURL.withLock({ $0 }) else { return nil }
        return url as NSURL
    }
}
