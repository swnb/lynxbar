/// 面板按需采样路由上下文，将顶层页签与磁盘子视角收口为单一纯值类型。
struct PanelDemandContext: Hashable, Sendable {
    let section: DashboardSection
    let diskMode: DiskPanelMode

    /// 构造面板路由上下文，磁盘子视角默认落在低开销的 `.storage`。
    init(section: DashboardSection, diskMode: DiskPanelMode = .storage) {
        self.section = section
        self.diskMode = diskMode
    }
}

/// 面板路由上下文 / 健康状态 与采样模块之间的映射。
///
/// 纯函数，便于穷举测试；将「哪个上下文需要昂贵归因采样（如 nettop、`libproc` 磁盘归因）」
/// 收口为单一数据源，确保停留在 Disk「空间」Tab 时不拉起实时磁盘活动与进程归因。
enum MonitoringDemandBinding {
    /// 返回指定面板路由上下文所需的采样模块集合；在 `.disk` 页签下严格隔离 `Storage` 与 `Activity` 子视角。
    static func modules(for context: PanelDemandContext) -> [MonitoringModule] {
        switch context.section {
        case .overview: return [.cpu, .memory, .disk, .network, .process, .aiUsage]
        case .cpu: return [.cpu, .process, .thermal, .numericTemperature]
        case .memory: return [.memory, .process]
        case .disk:
            switch context.diskMode {
            case .storage:
                return [.disk]
            case .activity:
                return [.disk, .diskActivity, .diskProcessAttribution]
            }
        case .network: return [.network, .networkProcessAttribution]
        case .gpu: return [.gpu, .thermal, .numericTemperature]
        case .battery: return [.battery, .accessoryPower]
        case .aiUsage: return [.aiUsage]
        case .settings: return []
        }
    }

    /// 兼容仅按顶层 `DashboardSection` 查询的调用方；`.disk` 默认对应 `Storage` 空间子视角。
    static func modules(for section: DashboardSection) -> [MonitoringModule] {
        modules(for: PanelDemandContext(section: section))
    }

    /// Overview 健康判定所需的常驻信号。不含 process 与任何轮询型昂贵模块；thermal 仅持有系统通知订阅。
    static let overviewHealthModules: [MonitoringModule] = [.cpu, .memory, .disk, .network, .thermal]
}
