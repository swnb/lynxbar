import Charts
import SwiftUI

/// 字节量级历史曲线的纵轴上界与安全类型转换辅助（纯函数，便于单测验证 0 样本与超大字节/非有限值边界）。
enum BytesHistoryChartScale {
    /// 默认最小纵轴上界（512 MiB），避免 Swap 为 0 时刻度退化为无意义的 `0..1 B`。
    static let defaultMinimumUpperBound: Double = 512 * 1_048_576
    /// 可无崩溃转换回 `UInt64` 的最大有限 `Double` 上界（`Double(UInt64.max).nextDown`）。
    static let maxSafeByteDouble: Double = Double(UInt64.max).nextDown

    /// 将任意 `Double` 饱和转换为 `UInt64` 字节数：`NaN` 与非正数归 `0`，`+Infinity` 或超过 `2^64` 饱和为 `UInt64.max`。
    static func clampedBytes(_ value: Double) -> UInt64 {
        guard !value.isNaN, value > 0 else { return 0 }
        guard value.isFinite, value < maxSafeByteDouble else { return .max }
        return UInt64(value)
    }

    /// 计算大于等于 `minimumUpperBound` 且按二进制友好步进取整的有限纵轴上界（严格有界于 `maxSafeByteDouble`）。
    static func upperBound(
        for points: [MetricPoint],
        minimumUpperBound: Double = defaultMinimumUpperBound
    ) -> Double {
        let floorBound: Double
        if minimumUpperBound.isFinite, minimumUpperBound > 0 {
            floorBound = min(maxSafeByteDouble, minimumUpperBound)
        } else {
            floorBound = defaultMinimumUpperBound
        }
        let observedMax = points.lazy
            .map(\.value)
            .filter { $0.isFinite && $0 >= 0 }
            .map { min(maxSafeByteDouble, $0) }
            .max() ?? 0
        let paddedMax: Double = observedMax > maxSafeByteDouble / 1.15
            ? maxSafeByteDouble
            : observedMax * 1.15
        let target = min(maxSafeByteDouble, max(floorBound, paddedMax))
        let gib = 1_073_741_824.0
        let mib = 1_048_576.0
        if target >= gib {
            let scaledGiB = NetworkChartScalePolicy.niceUpperBound(for: target / gib)
            let candidate = scaledGiB * gib
            guard candidate.isFinite, candidate > 0 else { return maxSafeByteDouble }
            return min(maxSafeByteDouble, max(floorBound, candidate))
        }
        let scaledMiB = NetworkChartScalePolicy.niceUpperBound(for: target / mib)
        let candidate = scaledMiB * mib
        guard candidate.isFinite, candidate > 0 else { return floorBound }
        return min(maxSafeByteDouble, max(floorBound, candidate))
    }
}

/// 字节量级单序列连续 60fps 历史曲线组件（用于 Swap 占用趋势等非百分比字节序列）。
struct BytesHistoryChart: View {
    private static let plotInsets = ContinuousChartPlotInsets(
        startPadding: 0,
        endPadding: 4,
        verticalPadding: 3
    )

    let result: MetricHistoryResult
    let color: Color
    let minimumUpperBound: Double
    let cadenceHint: TimeInterval
    let accessibilityLabelKey: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playback: ContinuousChartPlayback
    @State private var displayedRange: HistoryRange

    /// 创建字节量级历史曲线，复用平滑播放引擎与无障碍动效降级语义。
    init(
        result: MetricHistoryResult,
        color: Color,
        minimumUpperBound: Double = BytesHistoryChartScale.defaultMinimumUpperBound,
        cadenceHint: TimeInterval? = nil,
        accessibilityLabelKey: String = "Metric history"
    ) {
        self.result = result
        self.color = color
        self.minimumUpperBound = minimumUpperBound
        self.accessibilityLabelKey = accessibilityLabelKey
        let resolvedCadence = cadenceHint
            ?? SamplingPolicy.liveInterval(Settings.shared.updateInterval)
        self.cadenceHint = resolvedCadence

        let receivedAt = Date()
        _playback = State(initialValue: ContinuousChartPlayback(
            configuration: ContinuousChartPlaybackConfiguration(
                rangeDuration: result.range.duration,
                cadenceHint: resolvedCadence
            ),
            points: result.points,
            receivedAt: receivedAt
        ))
        _displayedRange = State(initialValue: result.range)
    }

    var body: some View {
        let domain = yDomain
        VStack(spacing: 0) {
            Chart {
                ContinuousChartDomainMarks(
                    xDomain: xDomain,
                    yDomain: domain
                )
            }
            .chartXScale(
                domain: xDomain,
                range: .plotDimension(
                    startPadding: Self.plotInsets.startPadding,
                    endPadding: Self.plotInsets.endPadding
                )
            )
            .chartYScale(
                domain: domain,
                range: .plotDimension(
                    startPadding: Self.plotInsets.verticalPadding,
                    endPadding: Self.plotInsets.verticalPadding
                )
            )
            .chartXAxis {
                AxisMarks(values: xAxisValues) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                        .foregroundStyle(Theme.chartGrid)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: yAxisValues(for: domain)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                        .foregroundStyle(Theme.chartGrid)
                    AxisValueLabel {
                        if let number = value.as(Double.self) {
                            Text(Formatters.bytes(BytesHistoryChartScale.clampedBytes(number)))
                                .font(Theme.Font.micro)
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        }
                    }
                    .foregroundStyle(Theme.mutedInk)
                }
            }
            .overlay {
                if playback.isEmpty {
                    Text("Collecting history…")
                        .font(Theme.Font.subheadline)
                        .foregroundStyle(Theme.mutedInk)
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let plotAnchor = proxy.plotFrame {
                        let plotFrame = geometry[plotAnchor]
                        TimelineView(.animation(
                            minimumInterval: playback.configuration.preferredFrameInterval,
                            paused: timelineIsPaused
                        )) { context in
                            ContinuousChartCanvas(
                                series: [
                                    ContinuousChartCanvasSeries(
                                        frame: playbackFrame(at: context.date),
                                        style: ContinuousChartSeriesStyle(
                                            color: color,
                                            areaOpacity: 0.18,
                                            lineWidth: 1.7,
                                            markerDiameter: 5
                                        )
                                    ),
                                ],
                                xDomain: xDomain,
                                yDomain: domain,
                                plotInsets: Self.plotInsets
                            )
                            .frame(width: plotFrame.width, height: plotFrame.height)
                            .position(x: plotFrame.midX, y: plotFrame.midY)
                        }
                    }
                }
            }

            ChartTimeLabels(labels: xAxisLabelTexts, leadingPadding: 44)
        }
        .onAppear {
            resetPlayback()
        }
        .onChange(of: sampleSignature) {
            playback.ingest(points: result.points, receivedAt: Date())
        }
        .onChange(of: result.range) {
            resetPlayback()
        }
        .onChange(of: cadenceHint) {
            resetPlayback()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LocalizedStringKey(accessibilityLabelKey))
        .accessibilityValue(accessibilityValueText)
    }

    /// 触发增量回放的最新采样指纹。
    private var sampleSignature: BytesChartSampleSignature {
        BytesChartSampleSignature(
            timestamp: result.points.last?.timestamp,
            value: result.points.last?.value
        )
    }

    private var xDomain: ClosedRange<TimeInterval> {
        -displayedRange.duration ... 0
    }

    private var yDomain: ClosedRange<Double> {
        0 ... BytesHistoryChartScale.upperBound(
            for: result.points,
            minimumUpperBound: minimumUpperBound
        )
    }

    private func yAxisValues(for domain: ClosedRange<Double>) -> [Double] {
        (0...3).map { index in
            domain.upperBound * Double(index) / 3
        }
    }

    private var xAxisValues: [TimeInterval] {
        (0...4).map { index in
            -displayedRange.duration + displayedRange.duration * Double(index) / 4
        }
    }

    private var xAxisLabelTexts: [String] {
        (0...4).map { index in
            axisLabel(forRemaining: displayedRange.duration * Double(4 - index) / 4)
        }
    }

    private func axisLabel(forRemaining delta: TimeInterval) -> String {
        if displayedRange == .minute { return "\(Int(delta.rounded()))s" }
        if delta < 3_600 { return "\(Int((delta / 60).rounded()))m" }
        if delta <= 86_400 { return "\(Int((delta / 3_600).rounded()))h" }
        return "\(Int((delta / 86_400).rounded()))d"
    }

    private var timelineIsPaused: Bool {
        playback.isEmpty || motionIsReduced
    }

    private var motionIsReduced: Bool {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--visual-qa-reduce-motion") {
            return true
        }
#endif
        return reduceMotion
    }

    private func playbackFrame(at timelineDate: Date) -> ContinuousChartFrame {
        motionIsReduced
            ? playback.snappedFrame(fallbackDate: timelineDate)
            : playback.frame(at: timelineDate)
    }

    private func resetPlayback() {
        displayedRange = result.range
        playback = ContinuousChartPlayback(
            configuration: ContinuousChartPlaybackConfiguration(
                rangeDuration: result.range.duration,
                cadenceHint: cadenceHint
            ),
            points: result.points,
            receivedAt: Date()
        )
    }

    private var accessibilityValueText: String {
        let latest = result.points.last.map {
            Formatters.bytes(BytesHistoryChartScale.clampedBytes($0.value))
        } ?? NSLocalizedString("No samples", comment: "")
        return "\(latest), \(historySubtitle(result))"
    }
}

private struct BytesChartSampleSignature: Equatable {
    let timestamp: Date?
    let value: Double?
}
