# LynxBar 磁盘面板演进与 Mole 风格磁盘清理架构方案

> **状态**：Phase 1（`feat/disk-panel-isolation-and-stats`）与 Phase 2（`feat/disk-cleanup-mole-design`，Mole 风格四模式极简清理）均已完成实现与测试验证  
> **适用基线**：macOS 14.0+ · Swift 6（`SWIFT_STRICT_CONCURRENCY: complete`）· `com.swnb.LynxBar` · MIT 协议  
> **关联文档**：[核心架构与设计规范](./v2-architecture-design.md) · [统一后台定时更新方案](./background-scheduled-refresh-plan.md) · [用户使用指南](../guides/user-guide.md)

---

## 目录与快速导航

1. [背景与目标](#1-背景与目标)
2. [开源协议洁净室边界与总体架构](#2-开源协议洁净室边界与总体架构)
3. [Phase 1：磁盘主面板双 Tab 采样隔离与单卷去重](#3-phase-1磁盘主面板双-tab-采样隔离与单卷去重)
4. [Phase 1：轻量后台双速采样、跨桶守恒分摊与容量净变化](#4-phase-1轻量后台双速采样跨桶守恒分摊与容量净变化)
5. [Phase 2：Mole 风格极简磁盘清理设计](#5-phase-2mole-风格极简磁盘清理设计)
6. [安全边界、TCC 权限与 APFS 正确性保证](#6-安全边界tcc-权限与-apfs-正确性保证)
7. [两期交付节奏与验收标准](#7-两期交付节奏与验收标准)

---

## 1. 背景与目标

LynxBar 的磁盘能力由菜单栏主面板（`Modules/Disk/DiskPanelView.swift`）与独立清理窗口（`Modules/DiskCleanup/`）组成。针对旧版实现的四处核心缺口，本方案拆分为两条边界清晰、可独立验证的演进线：

1. **双 Tab 采样隔离缺口**：旧版 `MonitoringDemandBinding.modules(for: .disk)` 固定返回 `[.disk, .diskActivity, .diskProcessAttribution]`，用户停留在「空间（Storage）」Tab 时仍持续以实时频率运行 IOKit 与 `libproc` 进程扫描。
2. **单卷界面重复**：单内置盘 Mac 上，「空间」Tab 顶部主卷摘要卡与底部「已挂载卷」卡片重复展示同一块 `Macintosh HD`。
3. **读写与容量区间统计断层**：`Activity` 子视角已有 `1h / 5h / 1d` 区间读写总量条，但 `.diskActivity` 未接入 `ScheduledRefreshCoordinator` 后台低频采样，且单次长间隔增量未跨 15 秒桶分摊；`Storage` 的容量趋势缺少选定时间窗内的已用空间净变化读数。
4. **磁盘清理覆盖面受限**：现有清理窗口仅面向单目录大/旧文件筛选，未覆盖常见系统/开发者缓存、多仓库项目构建产物、极速目录树分析与第三方应用残留清理。

演进目标：
- **Phase 1（主面板隔离与区间统计闭环）**：保留顶部「空间 / 读写活动」双 Tab，引入 `PanelDemandContext` 与 `PanelHost` 差量 token 对账；单内置盘场景隐藏重复「已挂载卷」卡并将访达按钮并入主卷卡；为 `.diskActivity` 接入默认 **1 分钟**（可配置 `Off / 30s / 1m / 5m`）的轻量 IOKit 后台双速采样、字节守恒跨桶分摊与休眠断档保护；补齐 `.diskCapacityUsedBytes` 序列及容量区间净变化徽标。
- **Phase 2（Mole 风格极简清理窗口）**：以 100% MIT 协议洁净室原生 Swift 6 重构独立清理窗口，保留紧凑 `760 × 520` 窗体与四模式切换（`清理 / 项目 / 分析 / 卸载`），实现先预览后执行、键盘直达、白名单保护与 UI 直驱受管清理命令。

---

## 2. 开源协议洁净室边界与总体架构

### 2.1 合规边界

LynxBar 采用 MIT 协议，参考同类工具（如 CleanMyMac、DaisyDisk、Mole）时严格遵守以下原则：

- **禁止复制非兼容协议代码**：不引入、不拷贝、不翻译任何 GPL-3.0 源码或脚本。
- **洁净室原生实现**：仅借鉴公开通用的交互体验，全部扫描器、路径规则与命令执行器均基于 Apple 官方框架、POSIX/Darwin 系统调用与开发者工具公开文档以 Swift 6 原生编写。
- **执行权归 LynxBar 独占**：文件与目录清理统一通过二次指纹/规范路径复验与 `FileManager.trashItem` 执行；受管工具命令通过封闭枚举与固定参数 `Process` 直接拉起，禁止拼接 shell 字符串（`/bin/sh -c`）。

### 2.2 总体分层架构

```mermaid
flowchart TD
    subgraph MenuBar["Phase 1: 菜单栏主面板 (420 x 600)"]
        DPV["DiskPanelView (Storage / Activity 双 Tab)"]
        PH["PanelHost (PanelDemandContext 差量对账)"]
        DVM["DiskViewModel (容量低频 + 活动双速)"]
        SRC["ScheduledRefreshCoordinator (默认 1m 后台 IOKit)"]
        MHS["MetricHistoryStore (15s 跨桶守恒 + usedBytes)"]
    end

    subgraph Cleanup["Phase 2: 独立极简清理窗口 (760 x 520, 四模式)"]
        UI["DiskCleanupWindow (清理 / 项目 / 分析 / 卸载)"]
        VM["DiskCleanupStudioViewModel (勾选 / 白名单 / 日志)"]
        SCAN["FastDiskScanner (getattrlistbulk + 硬链接去重)"]
        CAT["CleanupCatalog + ProtectedPathGuard"]
        UNIN["AppUninstallInspector (Bundle ID 精确关联)"]
        EXEC["DiskCleanupExecutor + CleanupCommandRunner"]
    end

    DPV -->|"PanelDemandContext"| PH
    PH --> DVM
    SRC -->|".scheduled 1m"| DVM
    DVM --> MHS
    DPV -->|"清理空间 / 分析空间"| UI
    UI --> VM
    VM --> SCAN
    VM --> CAT
    VM --> UNIN
    CAT --> SCAN
    UNIN --> SCAN
    VM --> EXEC
    EXEC -->|"清理完成后刷新容量"| DVM
```

---

## 3. Phase 1：磁盘主面板双 Tab 采样隔离与单卷去重

### 3.1 `PanelDemandContext` 路由上下文

在 `Kit/MonitoringDemandBinding.swift` 中定义纯值类型 `PanelDemandContext`，将顶层导航页签与磁盘子视角收口为单一路由键：

```swift
/// 面板按需采样路由上下文，将顶层页签与磁盘子视角收口为单一纯值类型。
struct PanelDemandContext: Hashable, Sendable {
    let section: DashboardSection
    let diskMode: DiskPanelMode

    init(section: DashboardSection, diskMode: DiskPanelMode = .storage) {
        self.section = section
        self.diskMode = diskMode
    }
}
```

`MonitoringDemandBinding.modules(for context: PanelDemandContext)` 对 `.disk` 严格分流：

| 面板上下文 | 申请的 `MonitoringModule` | 实际采样行为 |
| --- | --- | --- |
| `.disk` + `.storage` | `[.disk]` | 仅低频容量采样；不申请 `.diskActivity` 前台实时与 `.diskProcessAttribution`（`libproc`）；若已开启后台读写历史，`.diskActivity` 维持 `.scheduled` 低频档 |
| `.disk` + `.activity` | `[.disk, .diskActivity, .diskProcessAttribution]` | `.diskActivity` 平滑升档为 `.live` 实时采样；按需启用 2 秒节流的 `libproc` 进程磁盘归因 |

### 3.2 `PanelHost` 差量 Token 对账

在 `Kit/PanelHost.swift` 中将 `sectionTokens: [DemandToken]` 升级为 `panelTokens: [MonitoringModule: DemandToken]`，将 `currentSelection: DashboardSection` 升级为 `currentContext: PanelDemandContext`：

1. 上下文变化时按模块集合做差量对账：
   - 先对 `targetModules` 中尚未持有的模块逐一 `acquire`。
   - 保持交集模块的既有 `DemandToken` 不动。
   - 再对已退出模块逐一 `cancel` 并移除。
2. **核心收益**：在 `Storage <-> Activity`（以及 `Overview <-> CPU/Memory/Disk/AI`）切换时，共享模块（如 `.disk`）绝不发生 `1 -> 0 -> 1` 假重启；离开 `Activity` 后 `.diskProcessAttribution` 立即归零停采，`.diskActivity` 平滑降档回 `.scheduled`。
3. `DashboardView` 同时监听 `sessionState.selectedSection` 与 `sessionState.diskPanelMode` 并上报 `PanelDemandContext`；`AppDelegate` 的 `initialContextProvider` 同步携带 `sessionState.diskPanelMode`，保证重新弹出面板瞬间申请与当前可见子视角完全一致的 demand。

### 3.3 「空间」Tab 单卷去重布局

在 `Modules/Disk/DiskPanelView.swift` 中以纯函数 `DiskPanelPresentation.shouldShowMountedVolumesCard(visibleVolumes:primary:)` 判定底部「已挂载卷」卡片可见性：

- 仅当存在多个可浏览卷、唯一可见卷并非主卷，或唯一卷为外接可弹出卷时，才展示底部「已挂载卷」卡片。
- 当单内置盘场景隐藏底部卡片时，在顶部 `primaryCapacityCard` 卷名行右侧内嵌紧凑的「在访达中显示」图标按钮，沿用 `DiskVolumeActions.revealInFinder` 及一致的悬停、键盘焦点环与 VoiceOver 标签，避免功能降级。

---

## 4. Phase 1：轻量后台双速采样、跨桶守恒分摊与容量净变化

### 4.1 物理盘 IOKit 后台双速采样

接入现有 `Kit/ScheduledRefresh.swift` 框架：

1. **`ScheduledRefreshModule.diskActivity`**：
   - `monitoringModule` 映射 `.diskActivity`（纯 IOKit `IOBlockStorageDriver` 内核计数器读取，零子进程，绝不触发 `.diskProcessAttribution`）。
   - `allowedIntervals` 为 `[.off, .thirtySeconds, .oneMinute, .fiveMinutes]`。
   - `defaultInterval` 为 `.oneMinute`（1 分钟，每小时 60 次微秒级读取）。
2. **设置与路由**：
   - `Settings.diskActivityBackgroundInterval`（键 `"disk.activity.backgroundRefreshInterval"`）采用 `@NormalizedPublished` 校验持久化，并在 `resetToDefaults()` 中恢复为 `.oneMinute`。
   - `SettingsView` 在 `Monitoring` 分组的 `Disk capacity` 下方提供 `Disk activity history` 选择器（`Off / 30 sec / 1 min / 5 min`）。
   - `AppDelegate` 将 `.diskActivity` 从 `handleDemandChange` 迁入 `handleSamplingModeChange`，路由至 `disk.setActivitySamplingMode(mode)`。
3. **`DiskViewModel` 连续基线与休眠断档保护**：

| 档位迁移 | `previousDiskCounters` 行为 | 采样节奏与等待 |
| --- | --- | --- |
| `.stopped -> .scheduled` / `.live` | 清空重建首帧基线 | 立即采 1 次建基线，随后按对应档位等待 |
| `.scheduled -> .live` | **保留基线不断档** | 立即采 1 次产出实时读数，随后按 `updateInterval` 运行 |
| `.live -> .scheduled` | **保留基线不断档** | 按距上次采样的剩余后台周期等待，随后按 `diskActivityBackgroundInterval` 运行 |
| 任意 -> `.stopped` | 取消任务，保留已持久历史 | 停止采样 |

   - **休眠断档阈值**：单步最大允许墙钟跨度为 `max(referenceInterval * 3, 180)`（`referenceInterval = max(activeInterval, lastActivityStepInterval ?? activeInterval)`，兼顾 `5m -> live` 正常切档）。超限或时钟回拨时仅重建基线，不写入虚假覆盖时长与被稀释速率。
   - **系统唤醒补采**：`DiskViewModel.refreshAfterSystemWakeIfDue()` 同时处理 `.disk` 容量到期补采与 `.diskActivity` 在 `.scheduled` 档位下的唤醒断档重置及重新调度。
   - **手动关闭提示**：当用户将后台周期设为 `.off` 且查看 `1h / 5h / 1d` 覆盖未满窗口时，在读写趋势卡底部提供紧凑提示与直达 `Settings` 入口。

### 4.2 跨 15 秒桶字节守恒分摊

升级 `MetricHistoryArchive.recordDiskTransfer(_ delta: DiskTransferDelta)`：

- 计算 `[delta.start, delta.end)` 与每个 15 秒槽 `[slotStart, slotStart + 15)` 的时间交集 `overlap`。
- 按 `overlap / totalDuration` 分配读写字节，最后一个重叠槽直接承接剩余字节（`remaining`），保证跨 `30s / 1m / 5m` 采样切分后总字节数严格守恒、零舍入误差，且每个槽的覆盖时长钳位至 `<= 15s`。
- 按时间戳严格升序插入合并以兼容时钟回拨，前缀淘汰边界对齐至 `floor(cutoff / 15) * 15`，保持 24 小时有界存储。

### 4.3 容量趋势区间净变化

- `MetricSeries` 新增 `case diskCapacityUsedBytes`（向后兼容 `schemaVersion = 2` 归档）。
- `DiskViewModel` 每次容量采样成功时同步写入 `.diskCapacityUsage` 与 `.diskCapacityUsedBytes`（`Double(next.totalUsed)`），切窗时并发查询两条序列，并通过纯函数 `DiskViewModel.capacityDeltaBytes(in:)` 计算选定时间窗（`1h / 1d / 1w`）内首尾有效样本的有符号字节差值。
- `DiskPanelView` 在「容量趋势」卡头部范围选择器旁展示净变化标签：释放 `≥ 1 MiB` 显示绿色 `−1.8 GB`，增长 `≥ 1 MiB` 显示 `+2.4 GB`，`±1 MiB` 内显示中性 `0 B`。

---

## 5. Phase 2：Mole 风格极简磁盘清理设计

Phase 2 放弃厚重的 5 页签侧边栏工作台，借鉴 Mole 的「极简四动词 + 先预览后执行 + 键盘直达 + 白名单保护」体验，以原生暗/亮双外观毛玻璃窗体（**`760 × 520`**，最小 `680 × 460`）收敛为顶部四段 `LynxSegmentedPill` 切换与 4 个核心模块：

### 5.1 四模式职责

| 模式 | 对应工作流 | 核心能力 |
| --- | --- | --- |
| **清理（Clean）** | 缓存与开发者垃圾清理 | 打开即只读预扫，按「开发者缓存」「应用与浏览器缓存」「本地 AI 模型（默认不勾选）」「废纸篓与本地快照提示」分组展示；支持组级「全选安全项」、访达定位与加入白名单；受管命令（`brew cleanup -s`、`xcrun simctl delete unavailable`、`pnpm store prune`、`docker builder prune -f` 等）确认后由 LynxBar UI 直接执行并原地回显实时日志 |
| **项目（Purge）** | 多仓库构建产物清理 | 基于用户授权工作区根目录（记忆在 `Settings`），识别 `node_modules`、`target`、`.build`、`dist`、`Pods`、`.venv` 等构建产物；命中后剪枝不钻入嵌套依赖；7 天内有源码改动的项目默认标注「近期活跃」并受保护；全部移入废纸篓 |
| **分析（Analyze）** | 高速目录树与大文件透视 | 基于纯 Swift `getattrlistbulk(2)` 高速扫描，顶部轻切换「目录树 / 大文件」；支持 `↑/↓` 选中、`→/Enter` 钻入、`←/Delete` 返回、`Space` Quick Look 预览与 `⌘R` 在访达显示 |
| **卸载（Uninstall）** | 第三方应用与残留打包移除 | 左右精简分栏：仅枚举 `/Applications` 与 `~/Applications` 中的非系统第三方应用，按 `Info.plist` 的 `CFBundleIdentifier` 精确关联 `~/Library` 残留（禁止模糊子串匹配、禁止卸载运行中应用），勾选后打包移入废纸篓 |

### 5.2 四大核心原生模块

1. **`FastDiskScanner.swift` + `AnalyzeSnapshotStore.swift`**：`open(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW)` + `getattrlistbulk(2)` 批量读取物理分配块（`ATTR_FILE_ALLOCSIZE`）、inode、设备号与 flags，同卷边界剪枝防 APFS firmlink 双重计数，`(st_dev, st_ino)` 硬链接去重，检测 `SF_DATALESS` 跳过 iCloud 占位符且绝不触发下载，有界并发与协作式取消。为避免扫描 `~` 或 `/` 导致多 GB 内存常驻并消除重复全盘扫描，`scanTree` 采用**有界内存树 + 精确全量聚合 + 严格有界 LZFSE 磁盘快照**模型：
   - 默认保留深度 `maxRetainedDepth = 4`、全局目录节点上限 `maxRetainedDirectoryNodes = 15_000`、全局文件叶节点上限 `maxRetainedFileNodes = 40_000`、单目录直接文件上限 `100`；`SpaceTreeNode` 仅存规范路径 `id` 按需推导 `url`，并将 `.app`/`.framework`/`.xcarchive` 等不透明包折叠为 rollup 节点。
   - 超过深度或节点预算的深层子树仅做轻量聚合工作项，字节数、条目数与前 500 超大文件统计保持 100% 精确；节点标注 `hasUnloadedChildren = true`，用户双击钻入时由 `DiskCleanupStudioViewModel` 发起临时局部快扫（不挤占顶层根目录磁盘缓存），按 `←` 返回时直接从磁盘快照还原父目录树与焦点行。
   - **有界磁盘快照（`AnalyzeSnapshotStore`）**：将有界扫描结果编码为相对节点名二进制 plist 并经系统原生 `LZFSE` 压缩，按根目录路径 SHA-256 存入 `~/Library/Caches/com.swnb.LynxBar/analyze-snapshots/`（已被 `CleanupCatalog` 豁免自删）。硬上限控制为最多 **3 个根目录 LRU 条目**、单文件 `<= 2 MiB`、总计 `<= 4 MiB`、TTL `7 天`，读取前校验实时 `lstat(2)` `(st_dev, st_ino)` 与 `schemaVersion`，无常驻后台 I/O；关窗（`DiskCleanupWindowController.windowWillClose`）仍调用 `releaseCachedDataOnWindowClose()` 将内存树归零，下次进入「分析」秒开上次快照并在底部状态栏显示时间徽标（右上角刷新随时强制实扫）。
   - **原地修剪与跨模式失效标记**：在「分析」模式移入废纸篓后，通过纯函数 `SpaceTreeNode.pruning(removedTargets:)` 与 `filterLargeFiles` 精确扣减已删节点及其祖先字节并回写快照（保留 `hasUnloadedChildren` 的折叠字节，不触发全量重扫）；在「清理 / 项目 / 卸载」改动磁盘后写入极小 `mutation-marker.plist` 标记快照可能过期，界面展示可点击的「磁盘有变动 · 刷新」提示；若曾因缺少 FDA 跳过受保护目录、随后获得 FDA 授权，重开自动绕过不完整快照执行实扫。
   - 发起强制实时扫描前先释放旧树防 2× 峰值内存，切 Tab 取消非活跃模式在途扫描。
2. **`CleanupCatalog.swift` + `ProtectedPathGuard.swift`**：声明式规则表（覆盖 `Clean` 与 `Purge`）+ 全局不可绕过的路径守卫 + `Settings.diskCleanupWhitelistPaths` 永久白名单过滤。
3. **`AppUninstallInspector.swift`**：解析第三方 `.app` 的 `Info.plist` 与运行态进程列表，构建精确关联清单。
4. **`DiskCleanupExecutor.swift` + `CleanupCommandRunner.swift`**：复用 `RemediationCoordinator` 确认令牌（纯废纸篓批次用 `.recoverable`，含受管命令批次升级为 `.disruptive`）与 `SessionActionLedger` 审计；受管命令通过封闭枚举 `ManagedCleanupCommand` + `TrustedExecutableResolver`（拒绝世界可写二进制）+ 固定参数 `Process` 流式执行并配 `SIGTERM -> SIGKILL` 取消看门狗。

---

## 6. 安全边界、TCC 权限与 APFS 正确性保证

1. **全局路径保护表（`ProtectedPathGuard`）**：硬拒绝 `/`、`/System`、`/Applications`、`/Library`、`/Users`、`/usr`、`/bin`、`/sbin`、`/private`、用户主目录及一级个人目录本身、`~/.ssh`、`~/.gnupg`、`~/.aws`、`~/.kube`、`~/.claude`、`~/.codex`、`~/.gemini`、`~/Library/Keychains`、`~/Library/Mail`、`~/Library/Messages`、`~/Library/Photos`、`~/Library/Safari` 与任何符号链接逃逸路径。
2. **防 TOCTOU 二次复验**：单文件沿用 `deviceID + inode + logicalBytes + modifiedAt + changedAt + hardLinkCount == 1` 全字段比对；目录目标移入废纸篓前复验非符号链接、仍为目录、`(deviceID, inode)` 未变且 `realpath` 仍在合法作用域内。
3. **Full Disk Access（TCC）渐进降级**：未授予 FDA 时绝不阻塞窗口，核心高收益路径（Xcode、Homebrew、Cargo、npm/pnpm、Docker、项目目录、大部分用户缓存）均正常可用；遇到 `EACCES` 时统计跳过数并在顶部展示可关闭引导条直达系统设置。由于本地开发使用 ad-hoc 签名，重编会使旧 FDA 授权失效，无 FDA 路径须始终保持一等公民体验。

---

## 7. 两期交付节奏与验收标准

### Phase 1：分支 `feat/disk-panel-isolation-and-stats`

- **验收门禁**：
  - 单元测试覆盖：`Storage` Tab 不申请 `.diskActivity` / `.diskProcessAttribution`；`PanelHost` 差量对账在 `Storage <-> Activity` 切换时不触发 `.disk` 停启；`ScheduledRefreshModule.diskActivity` 默认 `.oneMinute`、`Settings` 校验与 `resetToDefaults()`；跨 15 秒桶字节守恒与时钟回拨；`.scheduled <-> .live` 基线不断档与休眠长间隔重置；`capacityDeltaBytes` 正负/零格式化；单卷隐藏重复卡片、多卷正常展示。
  - `xcodegen generate` 与全量 `xcodebuild test` 零警告全绿。

### Phase 2：分支 `feat/disk-cleanup-mole-design`

- **验收门禁**：
  - 单元测试覆盖：`getattrlistbulk` 真实临时目录硬链接去重、符号链接拦截、物理块统计与取消；`ProtectedPathGuard` 高危路径与符号链接逃逸穷举；`CleanupCommandRunner` mock 可执行脚本实时日志流、超时 `SIGTERM` 与中途取消；`Purge` 嵌套依赖防重与 7 天活跃项目保护；`Uninstall` 精确 Bundle ID 关联与运行中应用保护；混合批次 `.recoverable` / `.disruptive` 确认令牌。
  - 全量 `xcodebuild test` 零警告通过并完成 4 模式实机验收与中英文 `Localizable.strings` 100% 键对齐。

---

## 8. 物理磁盘 SMART 寿命与健康度（`feat/disk-smart-lifespan`）

- **无特权原生数据源（`Providers/DiskSMARTProvider.swift`）**：通过 macOS 公开 IOKit `NVMeSMARTLib.plugin`（Log Page `02h`）与 `ATASMARTLib.plugin` 读取物理 SSD 的已用标称寿命百分比、备用块余量/阈值、累计写入（TBW，`DATA_UNITS_WRITTEN × 512,000 B`）、累计读取、通电时长/次数、非正常断电、介质错误与温度；自动过滤 `.dmg`/RAM Disk 及空读卡器，且绝不采集或存储硬件序列号。
- **低频搭便车采样**：将 `smartDisks: [PhysicalDiskSMART]` 直接挂载于 `DiskSnapshot`，随 `.disk` 既有低频周期（`10m / 1h / 1d` + 手动刷新 + 唤醒补采）同步采样，零新增定时器或后台轮询。
- **TBW 十进制 SI 口径**：在 `Formatters.decimalBytes(_:)` 采用 `base: 1000` 格式化 SMART 累计读写，与 SSD 厂商标称 TBW 及 `smartctl` 口径一致。
- **交互与全局预警**：在 `Disk` → `Storage` 容量趋势下方渲染紧凑「磁盘健康」卡片（主读数展示估算剩余寿命百分比 + `已用 X%` 副文案，右列展示累计写入 TBW + 通电时长，折叠区展开完整 SMART 明细，多 SMART 盘支持切换）；仅当内置盘触发硬件级 `CRITICAL_WARNING != 0`、备用块低于阈值、ATA 阈值超限（`Critical`）或剩余寿命 `≤ 10%` / `MEDIA_ERRORS > 0`（`Attention`）时联动 `SystemHealthEvaluator` 并在 `Overview` 点击 `Review` 直达 `Disk` → `Storage`。
