import Foundation

@MainActor
final class BatteryViewModel: ObservableObject, DemandDrivenModule {
    @Published private(set) var snapshot = BatterySnapshot()
    /// 最近一次数值采样提交的来源时间（UTC Date）；nil 为尚未采样。
    /// 仅真实采样路径更新，未知快照也提交以隐藏旧值。历史、范围、压力或
    /// 展示元数据的发布不能延长 freshness；写入前必须先安装对应 snapshot。
    @Published private(set) var lastNumericSampleAt: Date?
    /// 指示内置电池采样循环当前是否活跃，供底部导航栏等辅助指示判断快照是否为实时观测。
    @Published private(set) var isSampling = false

    private let settings: Settings
    private let sampler: @Sendable () async -> BatterySnapshot
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private var task: Task<Void, Never>?

    init(
        settings: Settings,
        sampler: (@Sendable () async -> BatterySnapshot)? = nil,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        }
    ) {
        self.settings = settings
        self.sampler = sampler ?? {
            await Task.detached { BatteryProvider.sample() }.value
        }
        self.sleeper = sleeper
    }

    /// Starts the demand-driven battery sampling loop and marks battery telemetry as live.
    func startSampling() {
        task?.cancel()
        isSampling = true
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                apply(await sampler(), at: Date())
                do {
                    try await sleeper(
                        SamplingPolicy.liveInterval(settings.updateInterval)
                    )
                } catch {
                    return
                }
            }
        }
    }

    /// Stops the battery sampling loop without clearing the retained snapshot and marks telemetry inactive.
    func stopSampling() {
        isSampling = false
        task?.cancel()
        task = nil
    }

    /// Installs a sampled `BatterySnapshot` and publishes its real observation timestamp.
    func apply(_ next: BatterySnapshot, at timestamp: Date) {
        snapshot = next
        lastNumericSampleAt = timestamp
    }
}
