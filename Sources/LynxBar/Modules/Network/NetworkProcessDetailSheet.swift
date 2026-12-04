import AppKit
import SwiftUI

/// 网络进程详情页单次检查结果：仅在内核身份与 `nettop` 进程名核验一致时才绑定可执行路径与安全处置对象。
struct NetworkProcessInspectionResult: Sendable {
    let executablePath: String?
    let actionProcess: DisplayProcess?
    let directTarget: DirectProcessTarget?

    init(
        executablePath: String?,
        actionProcess: DisplayProcess?,
        directTarget: DirectProcessTarget? = nil
    ) {
        self.executablePath = executablePath
        self.actionProcess = actionProcess
        self.directTarget = directTarget
    }
}

/// 绑定 `(pid, rawProcessName)` 的检查触发键，防止同 PID 被新进程复用后继续沿用旧进程的路径与身份。
private struct NetworkProcessInspectionKey: Hashable {
    let pid: Int32
    let rawProcessName: String
}

/// 网络进程详情弹窗：展示实时上下行速率、会话累计流量、按需核验的可执行路径，
/// 并支持内联复制名称/PID/路径与就地「退出 / 强制终止」。
struct NetworkProcessDetailSheet: View {
    let usage: NetworkProcessProvider.Usage
    let sessionStartedAt: Date?
    let remediationContextProvider: @MainActor () -> ProcessRemediationContext
    private let inspector: @MainActor (NetworkProcessProvider.Usage) -> NetworkProcessInspectionResult
    private let now: () -> Date

    @Environment(\.processRemediationCoordinator) private var coordinator

    /// 构造网络进程详情弹窗；默认仅在展示时按需执行单次身份核验、`proc_pidpath` 与常驻内存读取，无后台轮询。
    init(
        usage: NetworkProcessProvider.Usage,
        sessionStartedAt: Date?,
        remediationContextProvider: @escaping @MainActor () -> ProcessRemediationContext,
        inspector: (@MainActor (NetworkProcessProvider.Usage) -> NetworkProcessInspectionResult)? = nil,
        now: (() -> Date)? = nil
    ) {
        self.usage = usage
        self.sessionStartedAt = sessionStartedAt
        self.remediationContextProvider = remediationContextProvider
        self.inspector = inspector ?? { Self.inspectProcess(for: $0) }
        self.now = now ?? { Date() }
    }

    var body: some View {
        NetworkProcessDetailContentView(
            usage: usage,
            sessionStartedAt: sessionStartedAt,
            inspector: inspector,
            now: now,
            coordinator: coordinator ?? RemediationCoordinator()
        )
    }

    /// 核验内核进程名、应用本地化名或可执行文件名是否与 `nettop` 原始进程名一致（兼容 `nettop` / `pbi_name` 截断），防止 PID 复用错绑。
    static func matchesProcessIdentity(
        usage: NetworkProcessProvider.Usage,
        kernelIdentity: ProcessKernelIdentity,
        application: RunningApplicationSnapshot?,
        executablePath: String?
    ) -> Bool {
        let observedRaw = usage.rawProcessName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !observedRaw.isEmpty else { return false }

        var candidates: [String] = [kernelIdentity.name]
        if let path = executablePath {
            let basename = URL(fileURLWithPath: path).lastPathComponent
            if !basename.isEmpty { candidates.append(basename) }
        }
        if let localized = application?.localizedName, !localized.isEmpty {
            candidates.append(localized)
        }
        if let executableName = application?.executableURL?.lastPathComponent, !executableName.isEmpty {
            candidates.append(executableName)
        }

        return candidates.contains { rawCandidate in
            let candidate = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !candidate.isEmpty else { return false }
            return candidate == observedRaw
                || candidate.hasPrefix(observedRaw)
                || observedRaw.hasPrefix(candidate)
        }
    }

    /// 按需单次读取并核验目标 PID 的应用快照、内核身份、可执行路径与真实常驻内存。
    /// 遵循与 `SystemRunningApplicationController` 一致的采集顺序：先获取 GUI 应用对象，再读内核身份，最后核验进程名一致性。
    @MainActor
    static func inspectProcess(
        for usage: NetworkProcessProvider.Usage,
        applicationLookup: @MainActor (Int32) -> RunningApplicationSnapshot? = {
            SystemRunningApplicationController().snapshot(for: $0)
        },
        identityLookup: (Int32) -> ProcessKernelIdentity? = { ProcessProvider.identity(for: $0) },
        executablePathLookup: (Int32) -> String? = { ProcessProvider.executablePath(for: $0) },
        memoryBytesLookup: (Int32) -> UInt64? = { ProcessProvider.residentMemoryBytes(for: $0) }
    ) -> NetworkProcessInspectionResult {
        // 严格先采集 GUI 应用快照再读内核身份，与 SystemRunningApplicationController 保持一致顺序。
        let application = applicationLookup(usage.pid)
        guard let kernelIdentity = identityLookup(usage.pid) else {
            return NetworkProcessInspectionResult(executablePath: nil, actionProcess: nil, directTarget: nil)
        }
        let path = executablePathLookup(usage.pid)
        guard matchesProcessIdentity(
            usage: usage,
            kernelIdentity: kernelIdentity,
            application: application,
            executablePath: path
        ) else {
            return NetworkProcessInspectionResult(executablePath: nil, actionProcess: nil, directTarget: nil)
        }

        let directTarget = DirectProcessTarget(
            identity: kernelIdentity,
            displayName: usage.name,
            application: application,
            executablePath: path ?? application?.executableURL?.standardizedFileURL.path
        )

        // 仅在能够读取真实常驻内存时才构造 DisplayProcess，绝不伪造 0 B 内存；但 CLI/GUI 直接终止目标不依赖常驻内存读数。
        guard let residentBytes = memoryBytesLookup(usage.pid) else {
            return NetworkProcessInspectionResult(
                executablePath: path,
                actionProcess: nil,
                directTarget: directTarget
            )
        }

        let identity = ProcessProvider.ProcessIdentity(
            pid: kernelIdentity.pid,
            startTime: kernelIdentity.startTime.seconds
        )
        let actionTarget = application.map {
            ProcessActionTarget(process: kernelIdentity, application: $0)
        }
        let displayProcess = DisplayProcess(
            pid: usage.pid,
            name: usage.name,
            cpuUsage: nil,
            memoryBytes: residentBytes,
            identity: identity,
            actionTarget: actionTarget
        )
        return NetworkProcessInspectionResult(
            executablePath: path,
            actionProcess: displayProcess,
            directTarget: directTarget
        )
    }
}

/// 网络进程详情内部内容视图，持有与宿主共享 `RemediationCoordinator` 的就地进程控制状态机。
private struct NetworkProcessDetailContentView: View {
    let usage: NetworkProcessProvider.Usage
    let sessionStartedAt: Date?
    let inspector: @MainActor (NetworkProcessProvider.Usage) -> NetworkProcessInspectionResult
    let now: () -> Date

    @Environment(\.dismiss) private var dismiss
    @StateObject private var actionController: DirectProcessActionController
    @State private var inspectionResult = NetworkProcessInspectionResult(
        executablePath: nil,
        actionProcess: nil,
        directTarget: nil
    )
    @State private var highWaterDownloadBytes: UInt64
    @State private var highWaterUploadBytes: UInt64

    @MainActor
    init(
        usage: NetworkProcessProvider.Usage,
        sessionStartedAt: Date?,
        inspector: @escaping @MainActor (NetworkProcessProvider.Usage) -> NetworkProcessInspectionResult,
        now: @escaping () -> Date,
        coordinator: RemediationCoordinator
    ) {
        self.usage = usage
        self.sessionStartedAt = sessionStartedAt
        self.inspector = inspector
        self.now = now
        _actionController = StateObject(
            wrappedValue: DirectProcessActionController(coordinator: coordinator)
        )
        _highWaterDownloadBytes = State(initialValue: usage.sessionDownloadBytes)
        _highWaterUploadBytes = State(initialValue: usage.sessionUploadBytes)
    }

    private var inspectionKey: NetworkProcessInspectionKey {
        NetworkProcessInspectionKey(pid: usage.pid, rawProcessName: usage.rawProcessName)
    }

    private var displayedSessionDownloadBytes: UInt64 {
        max(highWaterDownloadBytes, usage.sessionDownloadBytes)
    }

    private var displayedSessionUploadBytes: UInt64 {
        max(highWaterUploadBytes, usage.sessionUploadBytes)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    activityCard
                    sessionTotalsCard
                    if let executablePath = inspectionResult.executablePath {
                        executablePathCard(executablePath)
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 460, height: 390)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .task(id: inspectionKey) {
            highWaterDownloadBytes = usage.sessionDownloadBytes
            highWaterUploadBytes = usage.sessionUploadBytes
            inspectionResult = inspector(usage)
        }
        .onChange(of: usage.sessionDownloadBytes) { _, newValue in
            if newValue > highWaterDownloadBytes {
                highWaterDownloadBytes = newValue
            }
        }
        .onChange(of: usage.sessionUploadBytes) { _, newValue in
            if newValue > highWaterUploadBytes {
                highWaterUploadBytes = newValue
            }
        }
        .directProcessConfirmationDialog(controller: actionController)
    }

    /// 顶部进程图标、名称（带内联复制）、PID（带内联复制）、活动监视器快捷图标与关闭按钮。
    private var header: some View {
        HStack(spacing: 10) {
            ApplicationProcessIconView(pid: usage.pid, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(usage.name)
                        .font(Theme.Font.title3.weight(.semibold))
                        .lineLimit(1)
                    InlineCopyIconButton(
                        value: usage.name,
                        helpKey: "Copy Name",
                        accessibilityLabelKey: "Copy Name"
                    )
                }
                HStack(spacing: 4) {
                    Text("PID \(String(usage.pid))")
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.secondaryInk)
                    InlineCopyIconButton(
                        value: String(usage.pid),
                        helpKey: "Copy PID",
                        accessibilityLabelKey: "Copy PID"
                    )
                }
            }
            Spacer(minLength: 6)
            ActivityMonitorIconButton()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// 实时下载/上传速率汇总卡片，并在通过身份核验后直接提供「退出 / 强制终止」操作。
    private var activityCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Network activity")
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    DirectProcessActionButtons(
                        target: inspectionResult.directTarget,
                        controller: actionController
                    )
                }

                DirectProcessIneligibilityNote(
                    target: inspectionResult.directTarget,
                    controller: actionController
                )

                DirectProcessStatusBanner(controller: actionController)

                HStack(spacing: 8) {
                    metricColumn(
                        title: "Download",
                        value: Formatters.rate(usage.downloadBytesPerSecond),
                        tint: Theme.networkInput
                    )
                    metricColumn(
                        title: "Upload",
                        value: Formatters.rate(usage.uploadBytesPerSecond),
                        tint: Theme.networkOutput
                    )
                }
            }
            .padding(12)
        }
    }

    /// 本次观测会话内的累计下载与上传总量卡片（保持单调不回退）。
    private var sessionTotalsCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(sessionSectionTitle)
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer()
                    Label("External traffic", systemImage: "arrow.up.right")
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(Theme.mutedInk)
                }
                HStack(spacing: 8) {
                    metricColumn(
                        title: "Downloaded",
                        value: Formatters.bytes(displayedSessionDownloadBytes),
                        tint: Theme.networkInput
                    )
                    metricColumn(
                        title: "Uploaded",
                        value: Formatters.bytes(displayedSessionUploadBytes),
                        tint: Theme.networkOutput
                    )
                }
            }
            .padding(12)
        }
    }

    /// 按需读取并通过身份核验的进程可执行文件绝对路径（附带内联复制与访达定位图标）。
    private func executablePathCard(_ path: String) -> some View {
        V2Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Text("Executable path")
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    InlineCopyIconButton(
                        value: path,
                        helpKey: "Copy path",
                        accessibilityLabelKey: "Copy path"
                    )
                    if path.hasPrefix("/") {
                        InlineRevealIconButton(path: path)
                    }
                }
                Text(path)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.secondaryInk)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    /// 渲染单个统计指标列（标签 + 语义色圆体等宽数值）。
    private func metricColumn(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(title))
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
            Text(value)
                .font(Theme.Font.subheadlineRounded.weight(.semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 根据本次归因会话起始时间生成标题（含已观测时长），缺省时显示通用标题。
    private var sessionSectionTitle: String {
        guard let sessionStartedAt else {
            return NSLocalizedString("Session total", comment: "")
        }
        let elapsed = now().timeIntervalSince(sessionStartedAt)
        guard elapsed.isFinite, elapsed >= 1 else {
            return NSLocalizedString("Session total", comment: "")
        }
        return String(
            format: NSLocalizedString("Session (%@)", comment: ""),
            Formatters.compactDuration(elapsed)
        )
    }
}
