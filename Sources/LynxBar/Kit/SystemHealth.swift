import Foundation

enum MemoryPressureLevel: String, Codable, Sendable {
    case unknown
    case normal
    case warning
    case critical
}

enum HealthSeverity: Int, Codable, Sendable, Comparable {
    case collecting
    case healthy
    case attention
    case critical

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum HealthIssueKind: String, Codable, Sendable {
    case sustainedCPU
    case criticalCPU
    case memoryPressureWarning
    case memoryPressureCritical
    case lowDisk
    case criticalDisk
    case diskSMARTWarning
    case diskSMARTCritical
    case networkUnavailable
    case thermalFair
    case thermalSerious
    case thermalCritical
    case lowBattery
    case criticalBattery
    case lowAIQuota
    case aiAuthRequired

    /// 同严重度下的展示优先级（数值越小越优先）：始终保证系统核心硬件/电源/磁盘/内存/CPU/散热/网络告警排在可选 AI 配额提醒之前。
    var sortPriority: Int {
        switch self {
        case .criticalBattery: return 0
        case .criticalCPU: return 1
        case .memoryPressureCritical: return 2
        case .criticalDisk: return 3
        case .diskSMARTCritical: return 4
        case .thermalCritical: return 5
        case .lowBattery: return 10
        case .memoryPressureWarning: return 11
        case .lowDisk: return 12
        case .diskSMARTWarning: return 13
        case .sustainedCPU: return 14
        case .thermalSerious: return 15
        case .thermalFair: return 16
        case .networkUnavailable: return 17
        case .lowAIQuota: return 30
        case .aiAuthRequired: return 31
        }
    }
}

struct HealthIssue: Identifiable, Codable, Sendable, Equatable {
    let kind: HealthIssueKind
    let severity: HealthSeverity
    let measuredValue: Double?

    var id: HealthIssueKind { kind }
}

struct SystemHealthInput: Sendable {
    var cpuHistory: [MetricPoint]
    var memoryPressure: MemoryPressureLevel
    var diskFreeBytes: UInt64?
    var diskTotalBytes: UInt64?
    var hasPrimaryNetwork: Bool?
    var now: Date
    /// 仅公开 ProcessInfo 热状态可影响健康严重度；数值温度仅供上下文，不能
    /// 推算该状态。默认 unknown 保持已有调用者与缺少通知订阅时的语义。
    var thermalState: SystemThermalState = .unknown
    /// 内置电池当前电量（`0...1`）；仅在有内置电池且已观测到真实电源状态时提供。
    var batteryLevel: Double? = nil
    /// 内置电池是否处于外接交流供电状态；仅当明确为 `false`（电池放电）时才触发低电告警。
    var isBatteryOnAC: Bool? = nil
    /// 所有已启用且仍在 TTL 内的活跃 AI 代表窗口中的最低剩余比例（`0...1`）；未启用 AI 监控时为 `nil`。
    var aiLowestFreshRemainingRatio: Double? = nil
    /// 已启用 AI 服务商中处于凭据缺失/过期/未授权状态的数量；未启用 AI 监控时为 `0`。
    var aiAuthExpiredProviderCount: Int = 0
    /// 内置物理磁盘 SMART 综合健康级别；未检测到支持 SMART 的内置盘时为 `nil`。
    var internalDiskSMARTStatus: DiskSMARTHealthStatus? = nil
    /// 内置物理磁盘中最低估算剩余寿命比例（`0...1`）；仅用于展示预警测量值。
    var internalDiskLowestRemainingLife: Double? = nil
}

struct SystemHealthSummary: Sendable, Equatable {
    let severity: HealthSeverity
    let issues: [HealthIssue]
}

enum SystemHealthEvaluator {
    static let cpuWindow: TimeInterval = 30
    static let cpuFreshnessTolerance: TimeInterval = 10
    static let cpuAttentionThreshold = 0.85
    static let cpuCriticalThreshold = 0.95
    static let diskAttentionFraction = 0.15
    static let diskCriticalFraction = 0.05
    static let diskAttentionBytes: UInt64 = 30 * 1_000_000_000
    static let diskCriticalBytes: UInt64 = 10 * 1_000_000_000
    static let batteryAttentionThreshold = 0.15
    static let batteryCriticalThreshold = 0.05
    static let aiLowQuotaThreshold = 0.10

    static func evaluate(_ input: SystemHealthInput) -> SystemHealthSummary {
        var issues: [HealthIssue] = []

        if let cpu = sustainedCPUAverage(input.cpuHistory, now: input.now) {
            if cpu >= cpuCriticalThreshold {
                issues.append(HealthIssue(
                    kind: .criticalCPU,
                    severity: .critical,
                    measuredValue: cpu
                ))
            } else if cpu >= cpuAttentionThreshold {
                issues.append(HealthIssue(
                    kind: .sustainedCPU,
                    severity: .attention,
                    measuredValue: cpu
                ))
            }
        }

        switch input.memoryPressure {
        case .warning:
            issues.append(HealthIssue(
                kind: .memoryPressureWarning,
                severity: .attention,
                measuredValue: nil
            ))
        case .critical:
            issues.append(HealthIssue(
                kind: .memoryPressureCritical,
                severity: .critical,
                measuredValue: nil
            ))
        case .unknown, .normal:
            break
        }

        if let free = input.diskFreeBytes,
           let total = input.diskTotalBytes,
           total > 0 {
            let fraction = Double(free) / Double(total)
            if fraction <= diskCriticalFraction || free <= diskCriticalBytes {
                issues.append(HealthIssue(
                    kind: .criticalDisk,
                    severity: .critical,
                    measuredValue: Double(free)
                ))
            } else if fraction <= diskAttentionFraction || free <= diskAttentionBytes {
                issues.append(HealthIssue(
                    kind: .lowDisk,
                    severity: .attention,
                    measuredValue: Double(free)
                ))
            }
        }

        if let smartStatus = input.internalDiskSMARTStatus {
            switch smartStatus {
            case .critical:
                issues.append(HealthIssue(
                    kind: .diskSMARTCritical,
                    severity: .critical,
                    measuredValue: input.internalDiskLowestRemainingLife
                ))
            case .warning:
                issues.append(HealthIssue(
                    kind: .diskSMARTWarning,
                    severity: .attention,
                    measuredValue: input.internalDiskLowestRemainingLife
                ))
            case .healthy:
                break
            }
        }

        if input.hasPrimaryNetwork == false {
            issues.append(HealthIssue(
                kind: .networkUnavailable,
                severity: .attention,
                measuredValue: nil
            ))
        }

        switch input.thermalState {
        case .fair:
            issues.append(HealthIssue(kind: .thermalFair, severity: .attention, measuredValue: nil))
        case .serious:
            issues.append(HealthIssue(kind: .thermalSerious, severity: .attention, measuredValue: nil))
        case .critical:
            issues.append(HealthIssue(kind: .thermalCritical, severity: .critical, measuredValue: nil))
        case .unknown, .nominal:
            break
        }

        if input.isBatteryOnAC == false,
           let level = input.batteryLevel,
           level.isFinite,
           (0...1).contains(level) {
            if level <= batteryCriticalThreshold {
                issues.append(HealthIssue(
                    kind: .criticalBattery,
                    severity: .critical,
                    measuredValue: level
                ))
            } else if level <= batteryAttentionThreshold {
                issues.append(HealthIssue(
                    kind: .lowBattery,
                    severity: .attention,
                    measuredValue: level
                ))
            }
        }

        if let remaining = input.aiLowestFreshRemainingRatio,
           remaining.isFinite,
           (0...1).contains(remaining),
           remaining <= aiLowQuotaThreshold {
            issues.append(HealthIssue(
                kind: .lowAIQuota,
                severity: .attention,
                measuredValue: remaining
            ))
        }

        if input.aiAuthExpiredProviderCount > 0 {
            issues.append(HealthIssue(
                kind: .aiAuthRequired,
                severity: .attention,
                measuredValue: Double(input.aiAuthExpiredProviderCount)
            ))
        }

        issues.sort {
            if $0.severity != $1.severity { return $0.severity > $1.severity }
            if $0.kind.sortPriority != $1.kind.sortPriority {
                return $0.kind.sortPriority < $1.kind.sortPriority
            }
            return $0.kind.rawValue < $1.kind.rawValue
        }

        let isReady = !input.cpuHistory.isEmpty
            && input.memoryPressure != .unknown
            && input.diskTotalBytes != nil
            && input.hasPrimaryNetwork != nil
        let severity = issues.first?.severity ?? (isReady ? .healthy : .collecting)
        return SystemHealthSummary(severity: severity, issues: issues)
    }

    /// Computes the trailing 30-second sustained CPU average anchored to the latest fresh sample
    /// so wall-clock jitter between sampling ticks cannot momentarily shrink the window span below 90%.
    private static func sustainedCPUAverage(_ samples: [MetricPoint], now: Date) -> Double? {
        let validSamples = samples
            .filter { $0.timestamp <= now }
            .sorted { $0.timestamp < $1.timestamp }
        guard let latest = validSamples.last,
              now.timeIntervalSince(latest.timestamp) <= cpuFreshnessTolerance else {
            return nil
        }
        let cutoff = latest.timestamp.addingTimeInterval(-cpuWindow)
        let window = validSamples.filter { $0.timestamp >= cutoff }
        guard let first = window.first,
              latest.timestamp.timeIntervalSince(first.timestamp) >= cpuWindow * 0.9 else {
            return nil
        }
        return window.map(\.value).reduce(0, +) / Double(window.count)
    }
}

extension SystemHealthInput {
    /// 统一为菜单栏状态点、顶部 Header 与 `Overview` 组装同源健康评估输入，包含零轮询电池电源态与 Opt-in AI 配额/鉴权信号。
    @MainActor
    static func live(
        cpuHistory: [MetricPoint],
        memoryPressure: MemoryPressureLevel,
        diskPrimaryVolume: DiskVolume?,
        diskSMARTDisks: [PhysicalDiskSMART] = [],
        networkSnapshot: NetworkSnapshot,
        thermalState: SystemThermalState,
        batterySnapshot: BatterySnapshot?,
        hasObservedBatteryPowerState: Bool,
        aiUsage: AIUsageViewModel?,
        enabledAIProviders: [AIUsageProviderID],
        pinnedAIWindowIDs: [AIUsageProviderID: String],
        aiRefreshInterval: ScheduledRefreshInterval,
        now: Date = Date()
    ) -> Self {
        let batteryLevel: Double?
        let isBatteryOnAC: Bool?
        if hasObservedBatteryPowerState,
           let battery = batterySnapshot,
           battery.availability == .available,
           let level = battery.level,
           level.isFinite {
            switch battery.powerSource {
            case .ac:
                batteryLevel = level
                isBatteryOnAC = true
            case .battery:
                batteryLevel = level
                isBatteryOnAC = false
            case .unknown:
                batteryLevel = nil
                isBatteryOnAC = nil
            }
        } else {
            batteryLevel = nil
            isBatteryOnAC = nil
        }

        var lowestFreshRemaining: Double?
        var authExpiredCount = 0
        if !enabledAIProviders.isEmpty, let aiUsage {
            let ttl = AIUsageViewModel.menuBarTTL(for: aiRefreshInterval)
            for providerID in enabledAIProviders {
                if let snapshot = aiUsage.snapshot(for: providerID) {
                    let age = now.timeIntervalSince(snapshot.fetchedAt)
                    if age.isFinite, age >= -60, age <= ttl,
                       let window = snapshot.representativeWindow(
                        pinnedWindowID: pinnedAIWindowIDs[providerID]
                       ) {
                        if let resetsAt = window.resetsAt, resetsAt <= now {
                            // 窗口已过重置时间，等待下一次刷新而不是用过期窗口误报。
                        } else {
                            let rem = window.remainingRatio
                            if let existing = lowestFreshRemaining {
                                lowestFreshRemaining = min(existing, rem)
                            } else {
                                lowestFreshRemaining = rem
                            }
                        }
                    }
                }
                if let error = aiUsage.lastError(for: providerID),
                   Self.isAuthActionRequired(error) {
                    authExpiredCount += 1
                }
            }
        }

        let internalSMART = diskSMARTDisks.filter(\.isInternal)
        let worstInternalSMARTStatus = internalSMART.map(\.status).max()
        let lowestInternalRemainingLife = internalSMART.compactMap(\.remainingLifeRatio).min()

        return Self(
            cpuHistory: cpuHistory,
            memoryPressure: memoryPressure,
            diskFreeBytes: diskPrimaryVolume?.freeBytes,
            diskTotalBytes: diskPrimaryVolume?.totalBytes,
            hasPrimaryNetwork: networkSnapshot.interfaces.isEmpty
                ? nil
                : networkSnapshot.primaryInterface != nil,
            now: now,
            thermalState: thermalState,
            batteryLevel: batteryLevel,
            isBatteryOnAC: isBatteryOnAC,
            aiLowestFreshRemainingRatio: lowestFreshRemaining,
            aiAuthExpiredProviderCount: authExpiredCount,
            internalDiskSMARTStatus: worstInternalSMARTStatus,
            internalDiskLowestRemainingLife: lowestInternalRemainingLife
        )
    }

    /// 便捷重载：直接从 `Settings` 读取已启用 AI 服务商与固定窗口偏好。
    @MainActor
    static func live(
        cpu: CPUViewModel,
        memory: MemoryViewModel,
        disk: DiskViewModel,
        network: NetworkViewModel,
        thermal: ThermalViewModel,
        battery: BatteryViewModel?,
        aiUsage: AIUsageViewModel?,
        settings: Settings,
        now: Date = Date()
    ) -> Self {
        live(
            cpuHistory: cpu.recentHistory.points,
            memoryPressure: memory.pressure,
            diskPrimaryVolume: disk.snapshot.primaryVolume,
            diskSMARTDisks: disk.snapshot.smartDisks,
            networkSnapshot: network.snapshot,
            thermalState: thermal.snapshot.publicState,
            batterySnapshot: battery?.snapshot,
            hasObservedBatteryPowerState: battery.map { $0.isSampling || $0.hasObservedPowerState } ?? false,
            aiUsage: aiUsage,
            enabledAIProviders: settings.enabledAIUsageProviders,
            pinnedAIWindowIDs: settings.aiPinnedWindowIDs,
            aiRefreshInterval: settings.aiUsageRefreshInterval,
            now: now
        )
    }

    /// 判定某 AI 拉取错误是否需要用户重新登录/配置凭据（排除瞬态 429 限流与断网错误，避免刷屏）。
    private static func isAuthActionRequired(_ error: AIUsageFetchError) -> Bool {
        switch error {
        case .credentialsMissing, .credentialsMalformed, .tokenExpired, .unauthorized:
            return true
        case .disabled, .rateLimited, .endpointUnavailable, .networkFailure, .decodingFailure:
            return false
        }
    }
}
