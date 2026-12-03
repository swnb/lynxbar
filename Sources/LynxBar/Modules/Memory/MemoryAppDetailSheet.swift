import AppKit
import SwiftUI

/// 内存大头应用详情弹窗：展示应用物理内存总占用、占整机内存比例与按内存排序的活跃子进程列表，并按需衔接安全退出流程。
struct MemoryAppDetailSheet: View {
    let entry: LiveAppMemoryEntry
    let totalSystemMemory: UInt64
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
        .frame(width: 480, height: 450)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .sheet(item: $selectedProcessForRemediation) { process in
            ProcessRemediationSheet(
                process: process,
                contextProvider: remediationContextProvider
            )
        }
    }

    /// 顶部应用图标、名称、类别标签与关闭按钮。
    private var header: some View {
        HStack(spacing: 10) {
            AppAttributionIconView(
                kind: entry.key.kind,
                bundlePath: entry.bundlePath,
                sampleProcess: entry.primaryActionProcess ?? entry.processes.first,
                size: 28
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.displayName)
                    .font(Theme.Font.title3.weight(.semibold))
                    .lineLimit(1)
                Text(LocalizedStringKey(kindLabelKey))
                    .font(Theme.Font.micro.weight(.medium))
                    .foregroundStyle(Theme.secondaryInk)
            }
            Spacer()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// 应用级物理内存汇总指标卡：驻留总内存、占整机 RAM 比例、活跃进程数与稳定路径标识。
    private var summaryCard: some View {
        let share = entry.shareOfSystemMemory(totalSystemMemory: totalSystemMemory)
        return V2Card {
            VStack(alignment: .leading, spacing: 10) {
                Text("Memory footprint")
                    .font(Theme.Font.subheadline.weight(.semibold))

                HStack(spacing: 8) {
                    metricColumn("Resident", Formatters.bytes(entry.memoryBytes))
                    metricColumn("Share of RAM", Formatters.percent(share))
                    metricColumn("Processes", "\(entry.processCount)")
                    if let cpu = entry.cpuUsage {
                        metricColumn("CPU", Formatters.percent(cpu))
                    }
                }

                LynxProgressBar(value: share, tint: Theme.memory, height: 4)

                Text(identityDisplayText)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .textSelection(.enabled)
            }
            .padding(12)
        }
    }

    /// 按内存降序展示该应用名下的活跃子进程，并支持一键定位主 GUI 进程进入安全处置。
    private var activeProcessesCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(
                        String(
                            format: NSLocalizedString("Active processes (%lld)", comment: ""),
                            Int64(entry.processes.count)
                        )
                    )
                    .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer()
                    if entry.primaryActionProcess != nil || !entry.processes.isEmpty {
                        LynxActionPillButton(
                            title: "Inspect & Manage…",
                            tint: Theme.memory,
                            isProminent: true
                        ) {
                            selectedProcessForRemediation = resolveActionProcess(entry.processes)
                                ?? entry.primaryActionProcess
                                ?? entry.processes.first
                        }
                    }
                }

                VStack(spacing: 0) {
                    ForEach(Array(entry.processes.prefix(8))) { process in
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
                                Text(Formatters.bytes(process.memoryBytes))
                                    .font(Theme.Font.caption.weight(.semibold))
                                    .foregroundStyle(Theme.ink)
                                    .monospacedDigit()
                                Text(ProcessRowFormatter.cpuText(for: process))
                                    .font(Theme.Font.caption)
                                    .foregroundStyle(Theme.mutedInk)
                                    .monospacedDigit()
                                    .frame(width: 52, alignment: .trailing)
                            }
                            .padding(.vertical, 5)
                            .padding(.horizontal, 6)
                            .v2InteractiveSurface()
                        }
                        .buttonStyle(.plain)
                        Divider().overlay(Theme.divider)
                    }
                }
            }
            .padding(12)
        }
    }

    /// 只读复制与 Activity Monitor 兜底操作卡片。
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
