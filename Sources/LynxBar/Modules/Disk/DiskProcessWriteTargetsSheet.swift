import AppKit
import SwiftUI

/// 单进程「写入目标」检查视图模型，仅在 Sheet 打开期间按 2 秒周期轮询目标 PID 的可写文件句柄。
@MainActor
final class DiskProcessWriteTargetsViewModel: ObservableObject {
    @Published private(set) var snapshot: ProcessWriteTargetSnapshot?
    @Published private(set) var copiedPath: String?

    private(set) var process: DiskProcessProvider.Usage

    private let inspector: @Sendable (Int32, [String: ProcessWriteTarget]) async -> ProcessWriteTargetSnapshot
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private var previousTargetsByPath: [String: ProcessWriteTarget] = [:]
    private var task: Task<Void, Never>?
    private var copyResetTask: Task<Void, Never>?
    private var inspectionGeneration: UInt64 = 0

    /// 创建指定进程的写入目标检查视图模型。
    init(
        process: DiskProcessProvider.Usage,
        inspector: (@Sendable (Int32, [String: ProcessWriteTarget]) async -> ProcessWriteTargetSnapshot)? = nil,
        sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil
    ) {
        self.process = process
        self.inspector = inspector ?? { pid, previous in
            await Task.detached {
                DiskProcessProvider.inspectWriteTargets(
                    pid: pid,
                    previousTargets: previous
                )
            }.value
        }
        self.sleeper = sleeper ?? { interval in
            try await Task.sleep(for: .seconds(interval))
        }
    }

    /// 启动按需轮询：立即抓取首帧并每隔 2 秒更新可写文件与增长状态。
    func start() {
        guard task == nil else { return }
        inspectionGeneration &+= 1
        let generation = inspectionGeneration
        let pid = process.pid
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.inspectionGeneration == generation else { return }
                let prior = self.previousTargetsByPath
                let next = await self.inspector(pid, prior)
                guard !Task.isCancelled, self.inspectionGeneration == generation else { return }
                self.snapshot = next
                self.previousTargetsByPath = Dictionary(
                    uniqueKeysWithValues: next.targets.map { ($0.path, $0) }
                )
                // 进程已退出或权限受限时停止继续轮询。
                if next.state != .ready {
                    return
                }
                do {
                    try await self.sleeper(2)
                } catch {
                    return
                }
            }
        }
    }

    /// 当弹窗复用并切换到另一进程身份时，终止旧 PID 轮询、清空旧快照并立即切换目标进程重启抓取。
    func retarget(to nextProcess: DiskProcessProvider.Usage) {
        guard nextProcess.identity != process.identity else { return }
        stop()
        process = nextProcess
        snapshot = nil
        copiedPath = nil
        previousTargetsByPath = [:]
        start()
    }

    /// 关闭检查面板时立即终止轮询任务与复制反馈计时器。
    func stop() {
        inspectionGeneration &+= 1
        task?.cancel()
        task = nil
        copyResetTask?.cancel()
        copyResetTask = nil
    }

    /// 复制指定路径至系统剪贴板并展示限时“已复制”确认态。
    func copyPath(_ path: String) {
        guard ClipboardAction.copyToPasteboard(path) else { return }
        copiedPath = path
        copyResetTask?.cancel()
        copyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            if self?.copiedPath == path {
                self?.copiedPath = nil
            }
        }
    }

    /// 在 Finder 中定位该文件；若文件刚刚被进程关闭删除则回退打开其所在父目录。
    func revealInFinder(_ path: String) {
        let fileManager = FileManager.default
        let targetURL = URL(fileURLWithPath: path)
        if fileManager.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([targetURL])
            return
        }
        let parentURL = targetURL.deletingLastPathComponent()
        if fileManager.fileExists(atPath: parentURL.path) {
            NSWorkspace.shared.open(parentURL)
        }
    }
}

/// 进程磁盘写入目标检查弹窗，展示实时速率、本次会话单调累计读写总量、工作目录、启动命令与可执行路径、可写文件句柄以及就地退出/强制终止操作。
struct DiskProcessWriteTargetsSheet: View {
    let process: DiskProcessProvider.Usage
    let sessionStartedAt: Date?
    let executionContextInspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?

    @Environment(\.processRemediationCoordinator) private var coordinator

    /// 为选中的磁盘读写进程构造写入目标检查弹窗，支持传入实时会话累计字节、起始时间及可选执行上下文检查器。
    init(
        process: DiskProcessProvider.Usage,
        sessionStartedAt: Date? = nil,
        executionContextInspector: @escaping @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext? = {
            ProcessExecutionContextInspector.inspect(pid: $0, expectedIdentity: $1)
        }
    ) {
        self.process = process
        self.sessionStartedAt = sessionStartedAt
        self.executionContextInspector = executionContextInspector
    }

    var body: some View {
        DiskProcessWriteTargetsSheetContent(
            process: process,
            sessionStartedAt: sessionStartedAt,
            executionContextInspector: executionContextInspector,
            coordinator: coordinator ?? RemediationCoordinator()
        )
    }
}

private struct DiskProcessWriteTargetsSheetContent: View {
    let process: DiskProcessProvider.Usage
    let sessionStartedAt: Date?
    let executionContextInspector: @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?

    @StateObject private var viewModel: DiskProcessWriteTargetsViewModel
    @StateObject private var actionController: DirectProcessActionController
    @State private var directTarget: DirectProcessTarget?
    @State private var executionContext: ProcessExecutionContext?
    @State private var highWaterReadBytes: UInt64
    @State private var highWaterWriteBytes: UInt64
    @Environment(\.dismiss) private var dismiss

    @MainActor
    init(
        process: DiskProcessProvider.Usage,
        sessionStartedAt: Date?,
        executionContextInspector: @escaping @Sendable (Int32, ProcessProvider.ProcessIdentity?) -> ProcessExecutionContext?,
        coordinator: RemediationCoordinator
    ) {
        self.process = process
        self.sessionStartedAt = sessionStartedAt
        self.executionContextInspector = executionContextInspector
        _viewModel = StateObject(
            wrappedValue: DiskProcessWriteTargetsViewModel(process: process)
        )
        _actionController = StateObject(
            wrappedValue: DirectProcessActionController(coordinator: coordinator)
        )
        _highWaterReadBytes = State(initialValue: process.sessionReadBytes)
        _highWaterWriteBytes = State(initialValue: process.sessionWriteBytes)
    }

    private var displayedSessionReadBytes: UInt64 {
        max(highWaterReadBytes, process.sessionReadBytes)
    }

    private var displayedSessionWriteBytes: UInt64 {
        max(highWaterWriteBytes, process.sessionWriteBytes)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    DirectProcessStatusBanner(controller: actionController)
                    if displayedSessionReadBytes > 0 || displayedSessionWriteBytes > 0 || sessionStartedAt != nil {
                        sessionTotalsCard
                    }
                    if let cwd = viewModel.snapshot?.currentWorkingDirectory {
                        workingDirectoryCard(cwd: cwd)
                    }
                    SingleProcessExecutionContextCard(
                        context: executionContext,
                        fallbackExecutablePath: directTarget?.executablePath,
                        appKind: directTarget?.isGUIApplication == true ? .application : .commandLine,
                        showWorkingDirectory: false,
                        showExecutablePath: true,
                        tint: Theme.disk
                    )
                    openWritableFilesCard
                    scopeNoticeCard
                }
                .padding(14)
            }
            Divider().overlay(Theme.divider)
            footer
        }
        .frame(width: 460, height: 460)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .task(id: process.identity) {
            directTarget = DirectProcessTarget.resolve(pid: process.pid, fallbackName: process.name)
            let targetIdentity = process.identity
            let inspectFn = executionContextInspector
            let loaded = await Task.detached {
                inspectFn(targetIdentity.pid, targetIdentity)
            }.value
            guard !Task.isCancelled else { return }
            executionContext = loaded
        }
        .onAppear { viewModel.start() }
        .onDisappear { viewModel.stop() }
        .onChange(of: process.identity) { _, _ in
            highWaterReadBytes = process.sessionReadBytes
            highWaterWriteBytes = process.sessionWriteBytes
            executionContext = nil
            viewModel.retarget(to: process)
            directTarget = DirectProcessTarget.resolve(pid: process.pid, fallbackName: process.name)
        }
        .onChange(of: process.sessionReadBytes) { _, next in
            highWaterReadBytes = max(highWaterReadBytes, next)
        }
        .onChange(of: process.sessionWriteBytes) { _, next in
            highWaterWriteBytes = max(highWaterWriteBytes, next)
        }
        .directProcessConfirmationDialog(controller: actionController)
    }

    private var header: some View {
        HStack(spacing: 10) {
            ApplicationProcessIconView(pid: process.pid, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(process.name)
                        .font(Theme.Font.title3.weight(.semibold))
                        .lineLimit(1)
                    InlineCopyIconButton(
                        value: process.name,
                        helpKey: "Copy Name",
                        accessibilityLabelKey: "Copy Name"
                    )
                    Text("PID \(String(process.pid))")
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                    InlineCopyIconButton(
                        value: String(process.pid),
                        helpKey: "Copy PID",
                        accessibilityLabelKey: "Copy PID"
                    )
                }
                HStack(spacing: 10) {
                    Label(
                        Formatters.rate(process.readBytesPerSecond),
                        systemImage: "arrow.down.circle"
                    )
                    .foregroundStyle(Theme.diskRead)
                    Label(
                        Formatters.rate(process.writeBytesPerSecond),
                        systemImage: "arrow.up.circle"
                    )
                    .foregroundStyle(Theme.diskWrite)
                }
                .font(Theme.Font.captionMono)
                .monospacedDigit()
            }
            Spacer(minLength: 6)
            ActivityMonitorIconButton()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    /// 展示本次磁盘归因会话内该进程的单调累计读写总量，进程转空闲或退出后保持高水位不回退。
    private var sessionTotalsCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 6) {
                IconSectionHeader(
                    systemName: "chart.bar.doc.horizontal",
                    title: "Session I/O totals",
                    tint: Theme.disk,
                    accessibilityLabel: "Session disk I/O totals"
                ) {
                    if let sessionStartedAt {
                        Text(
                            String(
                                format: NSLocalizedString("Since %@", comment: ""),
                                Formatters.clockTime(sessionStartedAt)
                            )
                        )
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                        .monospacedDigit()
                    }
                }
                HStack(spacing: 16) {
                    HStack(spacing: 4) {
                        Text("Read")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.secondaryInk)
                        Text(Formatters.bytes(displayedSessionReadBytes))
                            .font(Theme.Font.captionMono.weight(.semibold))
                            .foregroundStyle(Theme.diskRead)
                            .monospacedDigit()
                    }
                    HStack(spacing: 4) {
                        Text("Write")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.secondaryInk)
                        Text(Formatters.bytes(displayedSessionWriteBytes))
                            .font(Theme.Font.captionMono.weight(.semibold))
                            .foregroundStyle(Theme.diskWrite)
                            .monospacedDigit()
                    }
                    Spacer()
                }
            }
            .padding(10)
        }
    }

    private func workingDirectoryCard(cwd: String) -> some View {
        V2Card {
            VStack(alignment: .leading, spacing: 6) {
                IconSectionHeader(
                    systemName: "folder",
                    title: "Working directory",
                    tint: Theme.disk,
                    accessibilityLabel: "Process working directory"
                ) {
                    HStack(spacing: 6) {
                        pathActionButton(
                            systemName: viewModel.copiedPath == cwd ? "checkmark" : "doc.on.doc",
                            helpText: viewModel.copiedPath == cwd ? "Copied" : "Copy path",
                            tint: viewModel.copiedPath == cwd ? Theme.health : Theme.secondaryInk,
                            action: { viewModel.copyPath(cwd) }
                        )
                        pathActionButton(
                            systemName: "arrow.up.forward.square",
                            helpText: "Reveal in Finder",
                            tint: Theme.secondaryInk,
                            action: { viewModel.revealInFinder(cwd) }
                        )
                    }
                }
                Text(DiskProcessProvider.abbreviatedPath(cwd))
                    .font(Theme.Font.captionMono)
                    .foregroundStyle(Theme.secondaryInk)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }
            .padding(10)
        }
    }

    private var openWritableFilesCard: some View {
        let targets = viewModel.snapshot?.targets ?? []
        return V2Card {
            VStack(alignment: .leading, spacing: 0) {
                IconSectionHeader(
                    systemName: "doc.badge.gearshape",
                    title: String(
                        format: NSLocalizedString("Open writable files (%lld)", comment: ""),
                        targets.count
                    ),
                    tint: Theme.diskWrite,
                    accessibilityLabel: "Open writable files"
                ) {
                    Label("Live snapshot", systemImage: "clock.arrow.circlepath")
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(Theme.mutedInk)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

                Divider().overlay(Theme.divider)

                if let snapshot = viewModel.snapshot {
                    switch snapshot.state {
                    case .exited:
                        emptyMessage("This process has exited.", tint: Theme.mutedInk)
                    case .permissionDenied:
                        emptyMessage(
                            "macOS restricts inspecting open files for this process.",
                            tint: Theme.warning
                        )
                    case .ready where snapshot.targets.isEmpty:
                        emptyMessage(
                            "No open writable files captured right now. Short-lived temporary writes may finish between snapshots.",
                            tint: Theme.mutedInk
                        )
                    case .ready:
                        VStack(spacing: 0) {
                            ForEach(Array(snapshot.targets.enumerated()), id: \.element.id) { index, target in
                                WriteTargetRow(
                                    target: target,
                                    sampledAt: snapshot.sampledAt,
                                    isCopied: viewModel.copiedPath == target.path,
                                    onCopy: { viewModel.copyPath(target.path) },
                                    onReveal: { viewModel.revealInFinder(target.path) }
                                )
                                if index < snapshot.targets.count - 1 {
                                    Divider().overlay(Theme.divider)
                                }
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Inspecting open writable files…")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.mutedInk)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(18)
                }
            }
        }
    }

    private var scopeNoticeCard: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.mutedInk)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text("Shows regular files currently opened with write access by this process. Exact per-file byte rates and transient temporary files are not exposed without root privileges.")
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 2)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let sampledAt = viewModel.snapshot?.sampledAt {
                Text(
                    String(
                        format: NSLocalizedString("Snapshot %@", comment: ""),
                        Formatters.clockTime(sampledAt)
                    )
                )
                .font(Theme.Font.microMono)
                .foregroundStyle(Theme.mutedInk)
            }
            Spacer(minLength: 4)
            if actionController.eligibility(for: directTarget).isEligible
                || directTarget.map({ actionController.isTerminated($0) }) == true {
                DirectProcessActionButtons(
                    target: directTarget,
                    controller: actionController
                )
            } else {
                DirectProcessIneligibilityNote(
                    target: directTarget,
                    controller: actionController
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func emptyMessage(_ key: LocalizedStringKey, tint: Color) -> some View {
        Text(key)
            .font(Theme.Font.caption)
            .foregroundStyle(tint)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(18)
    }

    private func pathActionButton(
        systemName: String,
        helpText: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(Theme.Font.caption.weight(.medium))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .v2InteractiveSurface()
        }
        .buttonStyle(.plain)
        .help(NSLocalizedString(helpText, comment: ""))
        .accessibilityLabel(LocalizedStringKey(helpText))
    }
}

private struct WriteTargetRow: View {
    let target: ProcessWriteTarget
    let sampledAt: Date
    let isCopied: Bool
    let onCopy: () -> Void
    let onReveal: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(target.isGrowing ? Theme.diskWrite : Theme.mutedInk.opacity(0.45))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(target.fileName)
                        .font(Theme.Font.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if target.isGrowing {
                        Text("Growing")
                            .font(Theme.Font.micro.weight(.semibold))
                            .foregroundStyle(Theme.diskWrite)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.diskWrite.opacity(0.14))
                            .clipShape(Capsule())
                    } else if let modifiedAt = target.lastModifiedAt {
                        Text(Formatters.relativeModifiedTime(modifiedAt, relativeTo: sampledAt))
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.mutedInk)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(Formatters.bytes(target.fileSizeBytes))
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.secondaryInk)
                        .monospacedDigit()
                }

                Text(target.displayDirectory)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack(spacing: 4) {
                Button(action: onCopy) {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(isCopied ? Theme.health : Theme.secondaryInk)
                        .frame(width: 22, height: 22)
                        .v2InteractiveSurface()
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString(isCopied ? "Copied" : "Copy path", comment: ""))
                .accessibilityLabel(LocalizedStringKey(isCopied ? "Copied" : "Copy path"))

                Button(action: onReveal) {
                    Image(systemName: "folder")
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .frame(width: 22, height: 22)
                        .v2InteractiveSurface()
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Reveal in Finder", comment: ""))
                .accessibilityLabel("Reveal in Finder")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(isHovered ? Theme.hoverFill : Color.clear)
        .onHover { isHovered = $0 }
    }
}
