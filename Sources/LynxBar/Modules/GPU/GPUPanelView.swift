import SwiftUI

/// GPU 内存占用摘要纯计算辅助，统一占比裁剪与文案拼装以便离线单测。
enum GPUPanelPresentation {
    /// 计算 GPU 在用显存占主设备推荐工作集上限的比例（`0...1`），无有效分母时返回 `nil`。
    static func memoryFraction(
        inUseBytes: UInt64?,
        workingSetBytes: UInt64?
    ) -> Double? {
        guard let inUseBytes,
              let workingSetBytes,
              workingSetBytes > 0 else {
            return nil
        }
        return min(1.0, max(0.0, Double(inUseBytes) / Double(workingSetBytes)))
    }
}

/// GPU 详情页：支持多时间窗利用率历史与峰值、真实在用/已分配显存进度条、管线负载以及多 Metal 设备完整明细。
struct GPUPanelView: View {
    @ObservedObject var viewModel: GPUViewModel
    var thermalSnapshot: ThermalSnapshot? = nil

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                headerRow
                heroCard
                trendCard
                activityDetailsCard
                devicesCard
                footerInfo
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
    }

    /// 顶部标题与 `1m / 1h / 5h / 1d` 历史时间范围选择器。
    private var headerRow: some View {
        HStack {
            Label("GPU", systemImage: "square.stack.3d.up")
                .font(Theme.Font.title2.weight(.bold))
                .foregroundStyle(Theme.gpu)
            Spacer()
            RangePicker(
                ranges: GPUViewModel.allowedRanges,
                selection: viewModel.selectedRange,
                select: viewModel.selectRange
            )
        }
        .frame(height: 28)
    }

    /// GPU 总体利用率 Hero 卡：主百分比、活动状态、核心数与设备数量。
    private var heroCard: some View {
        V2Card {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(primaryValue)
                            .font(
                                viewModel.snapshot.usage == nil
                                    ? Theme.Font.title.weight(.bold)
                                    : Theme.Font.metricValue.weight(.bold)
                            )
                            .foregroundStyle(
                                viewModel.snapshot.usage == nil
                                    ? Theme.secondaryInk : Theme.gpu
                            )
                            .monospacedDigit()
                            .lynxNumericTransition()
                        Text(activityStateLabel)
                            .font(Theme.Font.subheadline.weight(.semibold))
                            .foregroundStyle(activityStateColor)
                    }
                    if let coreSummary = gpuCoreSummary {
                        Text(coreSummary)
                            .font(Theme.Font.micro)
                            .foregroundStyle(Theme.mutedInk)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Text(deviceCountLabel)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.secondaryInk)
            }
            .padding(.horizontal, 10)
            .frame(height: 62)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("GPU activity")
        }
    }

    /// 多时间窗利用率历史曲线卡，头部附带区间峰值与诚实预热提示。
    private var trendCard: some View {
        V2Card {
            VStack(alignment: .leading, spacing: V2LayoutPolicy.chartHeaderToPlot) {
                IconSectionHeader(
                    systemName: "chart.xyaxis.line",
                    title: "Usage trend",
                    tint: Theme.gpu,
                    accessibilityLabel: "GPU utilization history"
                ) {
                    HStack(spacing: 6) {
                        if let peakText = peakUsageText {
                            Text(peakText)
                                .font(Theme.Font.microMono)
                                .foregroundStyle(Theme.secondaryInk)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        if let status = visibleHistoryStatus(viewModel.historyResult) {
                            Text(status)
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.mutedInk)
                                .lineLimit(1)
                        }
                    }
                }
                PercentHistoryChart(
                    result: viewModel.historyResult,
                    color: Theme.gpu
                )
            }
            .padding(10)
            .frame(height: 156)
        }
    }

    /// 管线活动明细卡：Renderer / Tiler 负载与实时 GPU 显存占用进度条。
    private var activityDetailsCard: some View {
        V2Card {
            VStack(spacing: 0) {
                IconSectionHeader(
                    systemName: "gauge.medium",
                    title: "Activity details",
                    tint: Theme.gpu,
                    accessibilityLabel: "GPU activity details"
                )
                .padding(.horizontal, 10)
                .frame(height: 28)

                HStack {
                    ContextColumn(
                        systemName: "paintbrush.pointed",
                        label: "Renderer",
                        value: percentOrUnavailable(viewModel.snapshot.rendererUsage),
                        detail: nil,
                        color: Theme.gpu,
                        helpTopic: .gpuRenderer
                    )
                    Divider().overlay(Theme.divider)
                    ContextColumn(
                        systemName: "square.3.layers.3d",
                        label: "Tiler",
                        value: percentOrUnavailable(viewModel.snapshot.tilerUsage),
                        detail: nil,
                        color: Theme.gpu,
                        helpTopic: .gpuTiler
                    )
                }
                .padding(.horizontal, 10)
                .frame(height: 54)

                Divider().overlay(Theme.divider)

                gpuMemoryRow
            }
        }
    }

    /// 展示 Apple Silicon 统一内存或独立显存下的真实在用/已分配 GPU 内存与推荐工作集对比。
    private var gpuMemoryRow: some View {
        let inUse = viewModel.snapshot.driverMemoryBytes
        let allocated = viewModel.snapshot.allocatedMemoryBytes
        let workingSet = primaryDevice?.recommendedMaxWorkingSetBytes
        let fraction = GPUPanelPresentation.memoryFraction(
            inUseBytes: inUse,
            workingSetBytes: workingSet
        )
        let inUseText = inUse.map(Formatters.bytes) ?? NSLocalizedString("Unavailable", comment: "")
        let detail = gpuMemoryDetail(allocated: allocated, workingSet: workingSet)
        let readoutAccessibilityValue = [inUseText, detail]
            .compactMap { $0 }
            .joined(separator: ", ")

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "memorychip")
                    .font(Theme.Font.caption.weight(.semibold))
                    .foregroundStyle(Theme.gpu)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                HStack(spacing: 3) {
                    Text("GPU memory")
                        .font(Theme.Font.caption.weight(.medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .accessibilityLabel("GPU memory")
                        .accessibilityValue(readoutAccessibilityValue)
                    MetricHelpBadge(topic: .gpuMemoryWorkingSet)
                }
                Spacer(minLength: 4)
                Text(inUseText)
                    .font(Theme.Font.subheadlineRounded.weight(.semibold))
                    .foregroundStyle(inUse == nil ? Theme.mutedInk : Theme.ink)
                    .monospacedDigit()
                    .lynxNumericTransition()
                    .accessibilityHidden(true)
            }

            if let fraction {
                LynxProgressBar(value: fraction, tint: Theme.gpu, height: 4)
            }

            if let detail {
                Text(detail)
                    .font(Theme.Font.microMono)
                    .foregroundStyle(Theme.mutedInk)
                    .monospacedDigit()
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    /// 完整展示全部检测到的 Metal GPU 设备（支持多显卡 / eGPU 逐行查看，不再截断为首台）。
    private var devicesCard: some View {
        V2Card {
            VStack(spacing: 0) {
                IconSectionHeader(
                    systemName: "square.stack.3d.up",
                    title: "Devices",
                    tint: Theme.gpu,
                    accessibilityLabel: "GPU devices"
                ) {
                    Text(deviceCountLabel)
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)

                Divider().overlay(Theme.divider)

                if viewModel.snapshot.devices.isEmpty {
                    Text("No GPU detected")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.mutedInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(viewModel.snapshot.devices.enumerated()), id: \.element.id) { index, device in
                            if index > 0 {
                                Divider().overlay(Theme.divider)
                            }
                            HStack(spacing: 8) {
                                Image(systemName: "square.stack.3d.up")
                                    .font(Theme.Font.callout.weight(.semibold))
                                    .foregroundStyle(Theme.gpu)
                                    .frame(width: 16)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(device.name)
                                        .font(Theme.Font.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text(deviceDetail(device))
                                        .font(Theme.Font.micro)
                                        .foregroundStyle(Theme.mutedInk)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
    }

    /// 底部统计口径与散热状态上下文说明。
    private var footerInfo: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(Theme.secondaryInk)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("GPU utilization depends on compatible system statistics.")
                if let thermalSnapshot {
                    Text(ThermalContextText.summary(thermalSnapshot, group: .gpu))
                        .help(ThermalContextText.sourceDescription(thermalSnapshot))
                }
            }
            .font(Theme.Font.micro)
            .foregroundStyle(Theme.mutedInk)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private var primaryDevice: GPUDeviceSnapshot? {
        viewModel.snapshot.devices.first
    }

    private var primaryValue: String {
        if viewModel.snapshot.availability == .noDevice {
            return NSLocalizedString("No GPU", comment: "")
        }
        return viewModel.snapshot.usage
            .map(Formatters.percent) ?? NSLocalizedString("Unavailable", comment: "")
    }

    /// 高利用率描述活动强度而不是健康告警；没有温度、降频或任务意图时，
    /// 不能把“GPU 很忙”错误翻译成 Critical。
    private var activityStateLabel: String {
        guard let usage = viewModel.snapshot.usage else {
            return viewModel.snapshot.availability == .noDevice
                ? NSLocalizedString("Not detected", comment: "")
                : NSLocalizedString("No compatible metric", comment: "")
        }
        if usage < 0.1 { return NSLocalizedString("Idle", comment: "") }
        if usage < 0.8 { return NSLocalizedString("Active", comment: "") }
        return NSLocalizedString("High activity", comment: "")
    }

    private var activityStateColor: Color {
        guard let usage = viewModel.snapshot.usage else { return Theme.mutedInk }
        return usage < 0.1 ? Theme.secondaryInk : Theme.gpu
    }

    /// 展示主显卡名称与核心数摘要（如 `Apple M3 Pro · 18 cores`）。
    private var gpuCoreSummary: String? {
        guard let primaryName = primaryDevice?.name else { return nil }
        if let cores = viewModel.snapshot.gpuCoreCount {
            let coreText = String(format: NSLocalizedString("%lld cores", comment: ""), Int64(cores))
            return "\(primaryName) · \(coreText)"
        }
        return primaryName
    }

    /// 当前时间窗的 GPU 峰值利用率微标签（如 `Peak 90%`）。
    private var peakUsageText: String? {
        guard let peak = GPUViewModel.peakUsage(in: viewModel.historyResult) else { return nil }
        return String(
            format: NSLocalizedString("Peak %@", comment: ""),
            Formatters.percent(peak)
        )
    }

    private var deviceCountLabel: String {
        if viewModel.snapshot.devices.count == 1 {
            return NSLocalizedString("1 device", comment: "")
        }
        return String(
            format: NSLocalizedString("%lld devices", comment: ""),
            viewModel.snapshot.devices.count
        )
    }

    private func percentOrUnavailable(_ value: Double?) -> String {
        value.map(Formatters.percent) ?? NSLocalizedString("Unavailable", comment: "")
    }

    /// 拼装显存副行：已分配显存与推荐最大工作集上下文。
    private func gpuMemoryDetail(allocated: UInt64?, workingSet: UInt64?) -> String? {
        var parts: [String] = []
        if let allocated {
            parts.append(
                String(
                    format: NSLocalizedString("Allocated %@", comment: ""),
                    Formatters.bytes(allocated)
                )
            )
        }
        if let workingSet, workingSet > 0 {
            parts.append(
                String(
                    format: NSLocalizedString("of %@ working set", comment: ""),
                    Formatters.bytes(workingSet)
                )
            )
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func deviceDetail(_ device: GPUDeviceSnapshot) -> String {
        let memory = NSLocalizedString(
            device.hasUnifiedMemory ? "Unified memory" : "Discrete memory",
            comment: ""
        )
        guard device.recommendedMaxWorkingSetBytes > 0 else { return memory }
        return String(
            format: NSLocalizedString("%@ · %@ working set", comment: ""),
            memory,
            Formatters.bytes(device.recommendedMaxWorkingSetBytes)
        )
    }
}
