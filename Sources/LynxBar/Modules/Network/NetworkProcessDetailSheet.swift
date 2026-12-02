import AppKit
import SwiftUI

/// 网络进程详情页单次检查结果：仅在内核身份与 `nettop` 进程名核验一致时才绑定可执行路径与安全处置对象。
struct NetworkProcessInspectionResult: Sendable {
    let executablePath: String?
    let actionProcess: DisplayProcess?
}

/// 绑定 `(pid, rawProcessName)` 的检查触发键，防止同 PID 被新进程复用后继续沿用旧进程的路径与身份。
private struct NetworkProcessInspectionKey: Hashable {
    let pid: Int32
    let rawProcessName: String
}

/// 网络进程详情弹窗：展示当前实时上下行速率、本次观测会话累计流量、按需核验后的可执行路径，并支持无缝进入安全处置流程。
struct NetworkProcessDetailSheet: View {
    let usage: NetworkProcessProvider.Usage
    let sessionStartedAt: Date?
    let remediationContextProvider: @MainActor () -> ProcessRemediationContext
    private let inspector: @MainActor (NetworkProcessProvider.Usage) -> NetworkProcessInspectionResult
    private let now: () -> Date

    @Environment(\.dismiss) private var dismiss
    @State private var inspectionResult = NetworkProcessInspectionResult(
        executablePath: nil,
        actionProcess: nil
    )
    @State private var highWaterDownloadBytes: UInt64 = 0
    @State private var highWaterUploadBytes: UInt64 = 0
    @State private var selectedProcessForRemediation: DisplayProcess?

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
        _highWaterDownloadBytes = State(initialValue: usage.sessionDownloadBytes)
        _highWaterUploadBytes = State(initialValue: usage.sessionUploadBytes)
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
            return NetworkProcessInspectionResult(executablePath: nil, actionProcess: nil)
        }
        let path = executablePathLookup(usage.pid)
        guard matchesProcessIdentity(
            usage: usage,
            kernelIdentity: kernelIdentity,
            application: application,
            executablePath: path
        ) else {
            return NetworkProcessInspectionResult(executablePath: nil, actionProcess: nil)
        }

        // 仅在能够读取真实常驻内存时才构造用于 ProcessRemediationSheet 的 DisplayProcess，绝不伪造 0 B 内存。
        guard let residentBytes = memoryBytesLookup(usage.pid) else {
            return NetworkProcessInspectionResult(executablePath: path, actionProcess: nil)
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
        return NetworkProcessInspectionResult(executablePath: path, actionProcess: displayProcess)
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
                    actionsCard
                }
                .padding(16)
            }
        }
        .frame(width: 460, height: 420)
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
        .sheet(item: $selectedProcessForRemediation) { process in
            ProcessRemediationSheet(
                process: process,
                contextProvider: remediationContextProvider
            )
        }
    }

    /// 顶部进程图标、名称、PID 与关闭按钮。
    private var header: some View {
        HStack(spacing: 10) {
            ApplicationProcessIconView(pid: usage.pid, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(usage.name)
                    .font(Theme.Font.title3.weight(.semibold))
                    .lineLimit(1)
                Text("PID \(usage.pid)")
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.secondaryInk)
            }
            Spacer()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// 实时下载/上传速率汇总卡片，并在通过身份核验与真实内存读取后衔接 `Inspect & Manage…` 入口。
    private var activityCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Network activity")
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer()
                    if let actionProcess = inspectionResult.actionProcess {
                        LynxActionPillButton(
                            title: "Inspect & Manage…",
                            tint: Theme.networkInput,
                            isProminent: true
                        ) {
                            selectedProcessForRemediation = actionProcess
                        }
                    }
                }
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

    /// 按需读取并通过身份核验的进程可执行文件绝对路径（支持选中复制）。
    private func executablePathCard(_ path: String) -> some View {
        V2Card {
            VStack(alignment: .leading, spacing: 6) {
                Text("Executable path")
                    .font(Theme.Font.subheadline.weight(.semibold))
                Text(path)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.secondaryInk)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    /// 只读复制与系统 Activity Monitor 跳转卡片。
    private var actionsCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                Text("Inspect without changing the process")
                    .font(Theme.Font.subheadline.weight(.semibold))
                HStack(spacing: 8) {
                    Button("Copy Name") {
                        _ = ClipboardAction.copyToPasteboard(usage.name)
                    }
                    Button("Copy PID") {
                        _ = ClipboardAction.copyToPasteboard(String(usage.pid))
                    }
                    Button("Open Activity Monitor") {
                        ActivityMonitor.open()
                    }
                }
            }
            .font(Theme.Font.caption)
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
