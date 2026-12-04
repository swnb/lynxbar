import AppKit
import SwiftUI

/// 内存大头应用详情弹窗：展示应用物理内存总占用、占整机内存比例、按内存排序的活跃子进程，
/// 并在弹窗内直接提供内联复制与应用级/子进程级「退出 / 强制终止」操作。
struct MemoryAppDetailSheet: View {
    let entry: LiveAppMemoryEntry
    let totalSystemMemory: UInt64
    let remediationContextProvider: @MainActor () -> ProcessRemediationContext
    var resolveActionProcess: @MainActor ([DisplayProcess]) -> DisplayProcess? = { $0.first }

    @Environment(\.processRemediationCoordinator) private var coordinator

    var body: some View {
        MemoryAppDetailContentView(
            entry: entry,
            totalSystemMemory: totalSystemMemory,
            resolveActionProcess: resolveActionProcess,
            coordinator: coordinator ?? RemediationCoordinator()
        )
    }
}

/// 内存详情弹窗内部内容视图，持有与宿主共享 `RemediationCoordinator` 的就地进程控制状态机。
private struct MemoryAppDetailContentView: View {
    let entry: LiveAppMemoryEntry
    let totalSystemMemory: UInt64
    let resolveActionProcess: @MainActor ([DisplayProcess]) -> DisplayProcess?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var actionController: DirectProcessActionController
    @State private var primaryTarget: DirectProcessTarget?
    @State private var rowTargets: [Int32: DirectProcessTarget] = [:]

    @MainActor
    init(
        entry: LiveAppMemoryEntry,
        totalSystemMemory: UInt64,
        resolveActionProcess: @escaping @MainActor ([DisplayProcess]) -> DisplayProcess?,
        coordinator: RemediationCoordinator
    ) {
        self.entry = entry
        self.totalSystemMemory = totalSystemMemory
        self.resolveActionProcess = resolveActionProcess
        _actionController = StateObject(
            wrappedValue: DirectProcessActionController(coordinator: coordinator)
        )
    }

    private var processResolutionKey: [Int32] {
        entry.processes.prefix(8).map(\.pid)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    summaryCard
                    activeProcessesCard
                }
                .padding(16)
            }
        }
        .frame(width: 480, height: 430)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .task(id: processResolutionKey) {
            resolveTargets()
        }
        .directProcessConfirmationDialog(controller: actionController)
    }

    /// 顶部应用图标、名称（带内联复制）、类别标签、活动监视器快捷图标与关闭按钮。
    private var header: some View {
        HStack(spacing: 10) {
            AppAttributionIconView(
                kind: entry.key.kind,
                bundlePath: entry.bundlePath,
                sampleProcess: entry.primaryActionProcess ?? entry.processes.first,
                size: 28
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(entry.displayName)
                        .font(Theme.Font.title3.weight(.semibold))
                        .lineLimit(1)
                    InlineCopyIconButton(
                        value: entry.displayName,
                        helpKey: "Copy Name",
                        accessibilityLabelKey: "Copy Name"
                    )
                }
                Text(LocalizedStringKey(kindLabelKey))
                    .font(Theme.Font.micro.weight(.medium))
                    .foregroundStyle(Theme.secondaryInk)
            }
            Spacer(minLength: 6)
            ActivityMonitorIconButton()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// 应用级物理内存汇总指标卡：驻留总内存、占整机 RAM 比例、活跃进程数与带内联复制/定位的路径标识。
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

                HStack(spacing: 4) {
                    Text(identityDisplayText)
                        .font(Theme.Font.microMono)
                        .foregroundStyle(Theme.mutedInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    InlineCopyIconButton(
                        value: identityDisplayText,
                        helpKey: "Copy Identifier",
                        accessibilityLabelKey: "Copy Identifier"
                    )
                    if identityDisplayText.hasPrefix("/") {
                        InlineRevealIconButton(path: identityDisplayText)
                    }
                }
            }
            .padding(12)
        }
    }

    /// 活跃子进程列表卡：头部提供应用级「退出 / 强制终止」，行内提供复制 PID 与单子进程终止操作。
    private var activeProcessesCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(
                        String(
                            format: NSLocalizedString("Active processes (%lld)", comment: ""),
                            Int64(entry.processes.count)
                        )
                    )
                    .font(Theme.Font.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    DirectProcessActionButtons(
                        target: primaryTarget,
                        controller: actionController
                    )
                }

                DirectProcessIneligibilityNote(
                    target: primaryTarget,
                    controller: actionController
                )

                DirectProcessStatusBanner(controller: actionController)

                VStack(spacing: 0) {
                    let visible = Array(entry.processes.prefix(8))
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, process in
                        HStack(spacing: 6) {
                            Text(process.name)
                                .font(Theme.Font.caption.weight(.medium))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                            Text("PID \(String(process.pid))")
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
                                .frame(width: 46, alignment: .trailing)
                            DirectProcessRowActions(
                                pid: process.pid,
                                target: rowTargets[process.pid],
                                controller: actionController
                            )
                        }
                        .padding(.vertical, 5)
                        .padding(.horizontal, 4)

                        if index < visible.count - 1 {
                            Divider().overlay(Theme.divider)
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    /// 一次性按需解析主应用与前 8 个活跃子进程的精确 `DirectProcessTarget`，避免重绘期间重复系统调用。
    private func resolveTargets() {
        var resolved: [Int32: DirectProcessTarget] = [:]
        for process in entry.processes.prefix(8) {
            if let target = DirectProcessTarget.from(process) {
                resolved[process.pid] = target
            }
        }
        rowTargets = resolved

        let preferred = resolveActionProcess(entry.processes)
            ?? entry.primaryActionProcess
            ?? entry.processes.first
        if let preferred {
            primaryTarget = resolved[preferred.pid] ?? DirectProcessTarget.from(preferred)
        } else {
            primaryTarget = nil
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
