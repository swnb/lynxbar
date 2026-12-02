import AppKit
import SwiftUI

/// 应用级归因图标视图：优先使用 `.app` 路径缓存图标，其次使用活跃进程身份图标，最后按类别回退 SF Symbol。
struct AppAttributionIconView: View {
    let kind: AppAttributionKind
    let bundlePath: String?
    let sampleProcess: DisplayProcess?
    var size: CGFloat = 20

    var body: some View {
        Group {
            if let icon = resolvedIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
            } else {
                Image(systemName: fallbackSymbolName)
                    .resizable()
                    .scaledToFit()
                    .padding(3)
                    .foregroundStyle(Theme.secondaryInk)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// 按路径缓存 -> 活跃进程身份 -> 系统符号的顺序解析应用图标。
    private var resolvedIcon: NSImage? {
        if let bundlePath, let icon = ProcessIconCache.shared.icon(forBundlePath: bundlePath) {
            return icon
        }
        if let sampleProcess {
            if let identity = sampleProcess.identity {
                return ProcessIconCache.shared.icon(for: identity)
            }
            return ProcessIconCache.shared.icon(forPID: sampleProcess.pid)
        }
        return nil
    }

    /// 无法找到应用图标时按实体类别返回语义清晰的 SF Symbol。
    private var fallbackSymbolName: String {
        switch kind {
        case .application: return "app.fill"
        case .commandLine: return "terminal"
        case .systemDaemon: return "gearshape.2"
        }
    }
}

/// 近期大头应用详情弹窗：展示窗口累计 CPU 消耗、占比、观测覆盖说明及在线子进程列表，并可安全衔接 `ProcessRemediationSheet`。
struct CPUAppAttributionSheet: View {
    let entry: RecentAppCPUEntry
    let range: HistoryRange
    let observedDuration: TimeInterval
    let remediationContextProvider: @MainActor () -> ProcessRemediationContext
    var resolveActionProcess: @MainActor ([DisplayProcess]) -> DisplayProcess? = { $0.first }

    @Environment(\.dismiss) private var dismiss
    @State private var selectedProcessForRemediation: DisplayProcess?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    summaryCard
                    activeProcessesCard
                    actionsCard
                }
                .padding(16)
            }
        }
        .frame(width: 480, height: 460)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .sheet(item: $selectedProcessForRemediation) { process in
            ProcessRemediationSheet(
                process: process,
                contextProvider: remediationContextProvider
            )
        }
    }

    /// 顶部应用名称、分类与运行状态摘要栏。
    private var header: some View {
        HStack(spacing: 10) {
            AppAttributionIconView(
                kind: entry.key.kind,
                bundlePath: entry.bundlePath,
                sampleProcess: entry.primaryActionProcess ?? entry.activeProcesses.first,
                size: 28
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.displayName)
                    .font(Theme.Font.title3.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(kindLabelKey))
                        .font(Theme.Font.micro.weight(.medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Text("·")
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                    Text(LocalizedStringKey(entry.isRunningNow ? "Running" : "Exited"))
                        .font(Theme.Font.micro.weight(.semibold))
                        .foregroundStyle(entry.isRunningNow ? Theme.health : Theme.mutedInk)
                }
            }
            Spacer()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// 窗口累计 CPU 时间、平均整机占比、总消耗占比、峰值及观测覆盖度证据卡片。
    private var summaryCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 10) {
                Text(
                    String(
                        format: NSLocalizedString("CPU consumption (%@)", comment: ""),
                        range.rawValue
                    )
                )
                .font(Theme.Font.subheadline.weight(.semibold))

                HStack(spacing: 8) {
                    metricColumn("Window avg", Formatters.percent(entry.windowAverageRatio))
                    metricColumn("CPU time", Formatters.cpuTime(entry.cpuSeconds))
                    metricColumn("CPU share", Formatters.percent(entry.shareOfTotalCPU))
                    metricColumn("Peak", Formatters.percent(entry.peakRatio))
                }

                Text(
                    String(
                        format: NSLocalizedString(
                            "Observed %@ of %@ window · up to %lld process(es)",
                            comment: ""
                        ),
                        Formatters.compactDuration(observedDuration),
                        range.rawValue,
                        Int64(entry.maxProcessCount)
                    )
                )
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.secondaryInk)

                Text(identityDisplayText)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .textSelection(.enabled)
            }
            .padding(12)
        }
    }

    /// 在线活跃进程明细与安全处置入口，或已退出应用的只读说明。
    private var activeProcessesCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                if entry.isRunningNow {
                    HStack {
                        Text(
                            String(
                                format: NSLocalizedString("Active processes (%lld)", comment: ""),
                                Int64(entry.activeProcesses.count)
                            )
                        )
                        .font(Theme.Font.subheadline.weight(.semibold))
                        Spacer()
                        if entry.primaryActionProcess != nil || !entry.activeProcesses.isEmpty {
                            LynxActionPillButton(
                                title: "Inspect & Manage…",
                                tint: Theme.cpu,
                                isProminent: true
                            ) {
                                selectedProcessForRemediation = resolveActionProcess(entry.activeProcesses)
                                    ?? entry.primaryActionProcess
                                    ?? entry.activeProcesses.first
                            }
                        }
                    }

                    VStack(spacing: 0) {
                        ForEach(Array(entry.activeProcesses.prefix(8))) { process in
                            Button {
                                selectedProcessForRemediation = resolveActionProcess([process]) ?? process
                            } label: {
                                HStack(spacing: 8) {
                                    Text(process.name)
                                        .font(Theme.Font.caption.weight(.medium))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(1)
                                    Text("PID \(process.pid)")
                                        .font(Theme.Font.microMono)
                                        .foregroundStyle(Theme.mutedInk)
                                    Spacer(minLength: 4)
                                    Text(ProcessRowFormatter.cpuText(for: process))
                                        .font(Theme.Font.caption)
                                        .foregroundStyle(Theme.secondaryInk)
                                        .monospacedDigit()
                                    Text(Formatters.bytes(process.memoryBytes))
                                        .font(Theme.Font.caption)
                                        .foregroundStyle(Theme.mutedInk)
                                        .monospacedDigit()
                                        .frame(width: 64, alignment: .trailing)
                                }
                                .padding(.vertical, 5)
                                .padding(.horizontal, 6)
                                .v2InteractiveSurface()
                            }
                            .buttonStyle(.plain)
                            Divider().overlay(Theme.divider)
                        }
                    }
                } else {
                    Text("Application has exited")
                        .font(Theme.Font.subheadline.weight(.semibold))
                    Text("This application is no longer running. Figures above reflect its recorded CPU consumption during the selected observation window.")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.secondaryInk)
                }
            }
            .padding(12)
        }
    }

    /// 只读复制与系统 Activity Monitor 兜底操作卡片。
    private var actionsCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                Text("Inspect without changing the application")
                    .font(Theme.Font.subheadline.weight(.semibold))
                HStack(spacing: 8) {
                    Button("Copy Name") {
                        _ = ClipboardAction.copyToPasteboard(entry.displayName)
                    }
                    Button("Copy Identifier") {
                        _ = ClipboardAction.copyToPasteboard(identityDisplayText)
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

    /// 渲染单个统计指标列（标签 + 圆体等宽读数）。
    private func metricColumn(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(title))
                .font(Theme.Font.micro)
                .foregroundStyle(Theme.mutedInk)
            Text(value)
                .font(Theme.Font.subheadlineRounded.weight(.semibold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 返回实体类别对应的本地化文案键。
    private var kindLabelKey: String {
        switch entry.key.kind {
        case .application: return "Application"
        case .commandLine: return "Command-line tool"
        case .systemDaemon: return "System process"
        }
    }

    /// 展示并供复制的稳定归因标识或 `.app` 路径。
    private var identityDisplayText: String {
        entry.bundlePath ?? entry.key.rawKey
    }
}
