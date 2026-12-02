import AppKit
import SwiftUI

/// 网络进程详情弹窗：展示当前实时上下行速率、本次观测会话累计流量、按需读取的可执行路径，并支持无缝进入安全处置流程。
struct NetworkProcessDetailSheet: View {
    let usage: NetworkProcessProvider.Usage
    let sessionStartedAt: Date?
    let remediationContextProvider: @MainActor () -> ProcessRemediationContext
    private let executablePathLookup: (Int32) -> String?
    private let actionProcessResolver: @MainActor (NetworkProcessProvider.Usage) -> DisplayProcess?
    private let now: () -> Date

    @Environment(\.dismiss) private var dismiss
    @State private var executablePath: String?
    @State private var resolvedProcess: DisplayProcess?
    @State private var selectedProcessForRemediation: DisplayProcess?

    /// 构造网络进程详情弹窗；默认仅在展示时按需执行单次 `proc_pidpath` 与内核身份解析，无后台轮询。
    init(
        usage: NetworkProcessProvider.Usage,
        sessionStartedAt: Date?,
        remediationContextProvider: @escaping @MainActor () -> ProcessRemediationContext,
        executablePathLookup: ((Int32) -> String?)? = nil,
        actionProcessResolver: (@MainActor (NetworkProcessProvider.Usage) -> DisplayProcess?)? = nil,
        now: (() -> Date)? = nil
    ) {
        self.usage = usage
        self.sessionStartedAt = sessionStartedAt
        self.remediationContextProvider = remediationContextProvider
        self.executablePathLookup = executablePathLookup ?? { ProcessProvider.executablePath(for: $0) }
        self.actionProcessResolver = actionProcessResolver ?? { Self.resolveActionProcess(for: $0) }
        self.now = now ?? { Date() }
    }

    /// 按需单次读取目标 PID 的内核身份与 GUI 应用快照，构造可交给 `ProcessRemediationSheet` 评估资格的 `DisplayProcess`。
    @MainActor
    static func resolveActionProcess(
        for usage: NetworkProcessProvider.Usage,
        identityLookup: (Int32) -> ProcessKernelIdentity? = { ProcessProvider.identity(for: $0) },
        applicationLookup: @MainActor (Int32) -> RunningApplicationSnapshot? = {
            SystemRunningApplicationController().snapshot(for: $0)
        }
    ) -> DisplayProcess? {
        guard let kernelIdentity = identityLookup(usage.pid) else { return nil }
        let identity = ProcessProvider.ProcessIdentity(
            pid: kernelIdentity.pid,
            startTime: kernelIdentity.startTime.seconds
        )
        let actionTarget = applicationLookup(usage.pid).map {
            ProcessActionTarget(process: kernelIdentity, application: $0)
        }
        return DisplayProcess(
            pid: usage.pid,
            name: usage.name,
            cpuUsage: nil,
            memoryBytes: 0,
            identity: identity,
            actionTarget: actionTarget
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    activityCard
                    sessionTotalsCard
                    if let executablePath {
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
        .task(id: usage.pid) {
            executablePath = executablePathLookup(usage.pid)
            resolvedProcess = actionProcessResolver(usage)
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

    /// 实时下载/上传速率汇总卡片，并按需衔接 `Inspect & Manage…` 安全处置入口。
    private var activityCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Network activity")
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer()
                    if let resolvedProcess {
                        LynxActionPillButton(
                            title: "Inspect & Manage…",
                            tint: Theme.networkInput,
                            isProminent: true
                        ) {
                            selectedProcessForRemediation = resolvedProcess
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

    /// 本次观测会话内的累计下载与上传总量卡片。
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
                        value: Formatters.bytes(usage.sessionDownloadBytes),
                        tint: Theme.networkInput
                    )
                    metricColumn(
                        title: "Uploaded",
                        value: Formatters.bytes(usage.sessionUploadBytes),
                        tint: Theme.networkOutput
                    )
                }
            }
            .padding(12)
        }
    }

    /// 按需读取的进程可执行文件绝对路径（支持选中复制）。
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
