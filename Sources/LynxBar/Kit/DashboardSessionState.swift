import Foundation

/// 面板会话期导航与子视角状态协调器（纯内存持有，跨 `PanelHost` 开关与 Tab 切换保留用户当前排查上下文，不污染 `UserDefaults`）。
@MainActor
final class DashboardSessionState: ObservableObject {
    @Published var selectedSection: DashboardSection
    @Published private(set) var lastContentSection: DashboardSection
    @Published var overviewTrend: OverviewTrend = .cpu
    @Published var overviewProcessMetric: ProcessListView.Metric = .cpu
    @Published var cpuDistributionMode: CPUDistributionMode = .recent
    @Published var cpuLiveGrouping: CPULiveGrouping = .apps
    @Published var memoryTrendMode: MemoryTrendMode = .usage
    @Published var memoryGrouping: MemoryDistributionGrouping = .apps
    @Published var diskPanelMode: DiskPanelMode = .storage

    /// 初始化面板会话态，默认停留在 `.overview`（若传入非 `.settings` 页签则同步记为最近业务页签）。
    init(
        initialSelection: DashboardSection = .overview,
        diskPanelMode: DiskPanelMode = .storage
    ) {
        self.selectedSection = initialSelection
        self.lastContentSection = initialSelection == .settings ? .overview : initialSelection
        self.diskPanelMode = diskPanelMode
    }

    /// 切换当前选中的面板页签；非 `.settings` 页签自动更新为下次打开或退出设置时的返回目标。
    func select(_ section: DashboardSection) {
        if section != .settings {
            lastContentSection = section
        }
        if selectedSection != section {
            selectedSection = section
        }
    }

    /// 计算主面板重新打开时的安全目标页签：优先恢复上次业务页签，若已在设置中被隐藏则回退 `.overview`。
    func preferredOpeningSection(visibleSections: [DashboardSection]) -> DashboardSection {
        if lastContentSection != .settings, visibleSections.contains(lastContentSection) {
            return lastContentSection
        }
        return .overview
    }

    /// 在 `.settings` 与最近业务页签之间切换（对应右上角齿轮按钮与 `⌘,` 快捷键）。
    func toggleSettings(visibleSections: [DashboardSection]) {
        if selectedSection == .settings {
            select(preferredOpeningSection(visibleSections: visibleSections))
        } else {
            select(.settings)
        }
    }

    /// 按底部导航栏 1-based 序号（`⌘1`…`⌘8`）直达对应可见页签；越界返回 `false`。
    @discardableResult
    func selectVisibleSection(
        atOneBasedIndex index: Int,
        visibleSections: [DashboardSection]
    ) -> Bool {
        let zeroBased = index - 1
        guard visibleSections.indices.contains(zeroBased) else { return false }
        select(visibleSections[zeroBased])
        return true
    }
}
