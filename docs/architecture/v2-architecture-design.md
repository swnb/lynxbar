# LynxBar 核心架构与设计规范

> **状态**：V2 核心架构、`LynxBar` 品牌重命名（M2）、Change F 技术债收尾（M3）及 Opt-in AI 订阅配额模块（M4）均已实施；当前架构基线与实现规格对齐 [`lynxbar-ai-quota-and-opensource-plan.md`](./lynxbar-ai-quota-and-opensource-plan.md)  
> **实施边界说明**：按需采样、双外观语义 `Theme`、GPU / 电池 / 热状态、`AccessoryPower`、Trash-safe `DiskCleanup`、`history-v3.plist` 有界历史、`LynxBar` 全局品牌与图标脚手架（`com.swnb.LynxBar`）、`os.Logger` 结构化诊断、`Public IP` 默认关闭、`LynxBar.entitlements`、外观偏好（`System / Dark / Light`）及 AI 订阅配额模块（`AIUsage`）均已在当前代码基线落地。  
> **适用范围**：LynxBar macOS 菜单栏系统监控面板（`App/`、`Kit/`、`Providers/`、`Modules/`）  
> **关联规划**：统一后台定时更新方案见 [`background-scheduled-refresh-plan.md`](./background-scheduled-refresh-plan.md)；磁盘面板演进与 Mole 风格磁盘清理方案见 [`disk-panel-and-cleanup-plan.md`](./disk-panel-and-cleanup-plan.md)；AI 订阅配额监控、Change F 收尾与开源标准化方案见 [`lynxbar-ai-quota-and-opensource-plan.md`](./lynxbar-ai-quota-and-opensource-plan.md)；CPU 进程排行与本地持久化加固方案见 [`cpu-ranking-and-persistence-plan.md`](./cpu-ranking-and-persistence-plan.md)

---

## 目录与快速导航

1. [设计目标与边界（Design Goals & Non-Goals）](#1-设计目标与边界design-goals--non-goals)
2. [信息架构与面板布局（Information Architecture & Panel Frame）](#2-信息架构与面板布局information-architecture--panel-frame)
3. [按需采样与生命周期（Demand-Driven Sampling）](#3-按需采样与生命周期demand-driven-sampling)
4. [指标口径与系统数据源（Metric Definitions & System Sources）](#4-指标口径与系统数据源metric-definitions--system-sources)
5. [健康评估与行动规则（System Health & Action Rules）](#5-健康评估与行动规则system-health--action-rules)
6. [采样周期、有界历史与时间窗口（Cadence, Bounded History & Range Semantics）](#6-采样周期有界历史与时间窗口cadence-bounded-history--range-semantics)
7. [视觉系统、交互与辅助功能（Visual System, Interaction & Accessibility）](#7-视觉系统交互与辅助功能visual-system-interaction--accessibility)
8. [代码模块映射（Module Mapping）](#8-代码模块映射module-mapping)
9. [设计权衡与已知约束（Tradeoffs & Known Constraints）](#9-设计权衡与已知约束tradeoffs--known-constraints)

---

## 1. 设计目标与边界（Design Goals & Non-Goals）

### 设计目标

- **三秒判读原则**：用户打开 `420 × 600` points 菜单栏面板后，可在三秒内回答三个问题——系统是否正常、哪个资源值得关注、下一步去哪里查看或处理。
- **高信噪比 Overview**：`Overview` 只呈现核心资源决策摘要、一个主趋势、可解释 `Attention` 和真实 `Top processes`，不把所有底层采样字段平铺在首屏。
- **语义对齐的详情页**：每个资源详情提供与决策相匹配的时间范围、上下文和行动入口（例如 `Disk` 中的安全移至废纸篓清理工作流、`CPU`/`Memory` 中的进程处置上下文）。
- **诚实与真实边界**：所有范围切换、排序、复制、导航、展开和设置均有真实行为、状态反馈、辅助功能语义与中英文文案；历史数据遵守真实时间边界、有界存储和诚实的 warm-up，不插值、不伪造应用未运行期间的数据。

### 边界与非目标

- 不将“内存容量已用比例”伪装成 macOS memory pressure。
- 不伪造未建立可靠系统来源的指标（如单文件精确写入速率或不支持透传的 USB 外置桥接 SMART 寿命）；磁盘容量、物理磁盘 SMART 寿命（基于公开 IOKit `NVMeSMARTLib` / `ATASMARTLib`）、物理磁盘 I/O 吞吐与进程磁盘归因严格分口径展示。
- 不静默终止进程、不静默自动删除文件（所有磁盘清理仅通过确认后移至废纸篓执行）、不修改系统网络或内存配置。
- 不引入 Web UI、常驻后台 daemon、远程数据库或第三方运行时依赖。

---

## 2. 信息架构与面板布局（Information Architecture & Panel Frame）

### 2.1 固定面板框架

下拉面板由 `PanelHost` 管理的无边框 `NSPanel`（圆角 `14pt`，`Theme.Radius.panel`）承载，尺寸固定为 `420 × 600` points，配合 `DashboardSessionState` 在会话期保留用户最近查看的业务页签与各页签子视角（`Overview` 趋势/进程排序、`CPU` 近期/实时、`Memory` 用量/Swap、`Disk` 空间/读写），并支持 `Esc` 关闭主面板（不拦截内层 Sheet/Alert）、`⌘,` 切换设置及 `⌘1–⌘8` 直达可见页签；由三层组成：

1. **顶部品牌与设备状态（`DashboardHeader`，高 `42pt`）**：展示应用名称、当前设备名、与 `SystemHealthEvaluator` 同源的动态健康状态徽章（`Collecting` / `Live` / `Attention` / `Critical`）、`Settings` 齿轮按钮以及 `⋯` 更多操作菜单（直达 `About LynxBar`、`Report Issue…` 与 `Quit LynxBar`，检测到上次异常退出时附带轻量提示点）。本地诊断由 `Kit/AppDiagnostics.swift` 统一收敛（`MetricKit` + 正常退出标记 + 本机 `.ips` 摘要 + `OSLogStore` 近期错误日志 + 512 MB 自身内存高水位看门狗，全程零遥测、零外联，支持在 `Report Issue…` 中一键脱敏导出 `.txt`）。
2. **中间工作区（自适应剩余高度）**：承载当前选中的页面（`Overview`、各已启用资源详情、`AI` 或 `Settings`）；内容超出可视高度时仅此区域纵向滚动。当用户从 `Overview` 或异常横幅进入已在底栏隐藏的详情页时，顶部自动呈现 `26pt` 返回条（`< Overview · Hidden in bottom bar`）。
3. **底部固定导航（`BottomNavigation`，高 `62pt`）**：展示 `Overview`、已启用的资源标签页与 `AI`（`Settings` 通过顶部 `DashboardHeader` 齿轮按钮进入）。在设置中关闭某资源或隐藏 `AI` 入口会即时移除对应导航目的地，不破坏其余路径。

### 2.2 Overview 阅读层级

`Overview` 遵循固定的五级信息层级（总高度严守 `496pt` 零滚动预算）：

1. **System health**：`Healthy` / `Attention` / `Critical` / `Collecting`，不显示无法解释的 `0–100` 装饰性综合分数。
2. **资源决策摘要**：`CPU` 使用率、`Memory` 容量占用与压力状态、主磁盘容量占用、主网络实时紧凑上下行速率（`OverviewNetworkSummaryFormatter`，离线显示 `Unavailable`，`< 1 KB/s` 显示 `Idle`，活跃时显示 `↓1.2M ↑84K` 并附完整悬停 tooltip）；每行可直接跳转到对应详情页。
3. **可选 AI 配额行（`OverviewAIQuotaRow`，固定 `36pt`）**：默认展示各服务商主窗口，并支持联动用户在 AI 详情页为任一服务商固定的代表窗口（`Settings.aiPinnedWindowIDs`）；1–2 服务商模式展示窗口短标（`5h` / `7d` / `CR` / `M`），3 服务商模式保留紧凑并排且在 `lastError != nil` 时显式渲染警告三角图标。
4. **主趋势（Primary trend）**：`CPU` / `Memory` / `Network` 三选一，固定展示最近 60 秒真实样本。
5. **Attention 与 Top processes**：仅展示最高优先级的可解释问题、实际测量值与 `Review` 入口；底部展示真实进程名称、CPU 与内存列，支持按 CPU / Memory 排序。

### 2.3 核心与扩展模块语义

- **CPU**：顶部 `RangePicker(1m / 1h / 5h / 1d)` 同时联动总负载趋势图与「近期大头应用」归因榜；Hero 区合并展示瞬时总 `%CPU`、异构核心拓扑摘要（如 `12 cores · 6P + 6E`）、紧凑 `Load 1m / Uptime` 与异常热状态醒目胶囊；下半区以 `LynxSegmentedPill` 清晰切换 **分布 B（`Recent` 近期大头应用：窗口平均占比、累计 CPU 时间、诚实观测覆盖度，点击打开 `CPUAppAttributionSheet` 查看在线子进程工作目录/启动参数及本次会话近期工程目录）** 与 **分布 A（`Live` 此刻瞬时：`Apps` 模式点击打开多子进程聚合的 `LiveAppCPUDetailSheet`，`PIDs` 模式点击打开单进程 `ProcessRemediationSheet`）**；底部「核心负载」（`Cores`）卡在 `IODeviceTree:/cpus` 与 `sysctl hw.perflevel*` 交叉验证通过时按 `P-Cores / E-Cores` 分组展示并标注 `P1–Pn / E1–En`（总核数 `≤ 12` 且满足最小头宽时采用单行并排 Plan A 布局压缩高度、消除右侧留白，超过 12 核或拓扑验证失败时自动切为每行最多 12 列的多行折行网格，悬停与 VoiceOver 保留真实系统逻辑核心号）。
- **Memory**：以 macOS 事件驱动的 memory pressure 作为首要状态，默认选中 `1h` 观察窗；首屏显式呈现 5 段内存构成条（`App / Wired / Compressed / Cached / Free`，直观反映可回收缓存与可用余量）；趋势卡支持 `Usage / Swap` 双视角切换（复用常驻采样的 `.memorySwapUsed` 序列与 `BytesHistoryChart`），下方展示 `Swap used / swapTotal` 与 `Compressed (% of RAM)`；内存大头榜彻底移除越界的 CPU 排序切换，改为纯内存维度的 `Apps / PIDs` 切换（默认按应用聚合合并多进程 Helper，点击应用行打开 `MemoryAppDetailSheet` 展示内存占比、全部活跃子进程工作目录与启动参数，并就地提供名称/路径/完整命令/PID 行内复制图标与直接退出/强制终止操作）。
- **Disk**：顶部通过 `LynxSegmentedPill` 拆分为 **Storage（空间与卷）** 与 **Activity（实时读写活动）** 双子视角，并在 `MonitoringDemandBinding`（`PanelDemandContext`）层实现严格的 Tab 级采样隔离——停留在 `Storage` 时仅保留低频 `.disk` 容量与物理盘 SMART 寿命采样，不触发实时 `.diskActivity` 或 `libproc` 进程磁盘归因。`Storage` 聚焦根挂载点 `/` 的 `used / free / total`、APFS 可清除空间提示、Mole 风格四模式磁盘清理入口（`Clean Space…` 直达「清理」模式、`Analyze` 直达「分析」模式，以及零 TCC 遍历的 `Open Trash`）、低频容量趋势（`1h / 1d / 1w`，结合 `.diskCapacityUsedBytes` 序列展示带符号区间已用空间净变化徽标如 `+2.4 GB` / `−1.8 GB` / `0 B`）、物理磁盘 **Disk health（磁盘健康与寿命）** 卡片（无特权读取 IOKit NVMe/ATA SMART 估算剩余寿命、十进制 SI 累计写入 TBW、通电时长及可折叠完整硬件诊断，支持多 SMART 物理盘切换且绝不采集序列号）以及单卷去重布局（仅单个内置主卷时自动隐藏底部重复的「已挂载卷」卡片，并将「在访达中显示」快捷按钮整合进主卷卡标题行；挂载多卷或外接可弹出卷时自动呈现完整卷列表与安全异步 `Eject`）。`Activity` 聚焦物理磁盘读写速率与 IOPS、由默认 1 分钟后台 IOKit 采样与前台实时共同支撑的趋势图、区间峰值（`Peak R … · W …`）与跨 15 秒桶守恒分摊的累计读/写总量（若用户在设置中关闭后台统计则在长窗口覆盖不足时展示直达设置提示）、全量 `All / Read / Write` 可排序进程磁盘 I/O 榜（点击打开 `DiskProcessWriteTargetsSheet`，支持就地退出/强制终止与行内复制）以及物理磁盘明细。
- **Network**：聚焦系统默认路由所对应的主物理接口，经 `SCNetworkInterfaceCopyAll()` 准确区分介质类型与图标（`Wi-Fi` / `Ethernet` / `USB` / `Bridge` / `VPN` / `Interface`），展示下载 / 上传速率、双方向趋势与区间峰值条（`Peak ↓ … · ↑ …`，下载固定青色实线配柔和面积填充 `areaOpacity: 0.15`、上传固定琥珀/黄色实线 `areaOpacity: 0`）、`1m / 1h / 5h / 1d` 范围、区间累计流量卡（绑定真实主接口图标）；进程流量榜支持 `All / Down / Up` 排序并累积本次会话每 PID 字节数（PID 复用自动清零），点击进程行打开应用内 `NetworkProcessDetailSheet`（展示实时速率、会话累计、按需单次读取的可执行路径、行内复制图标与直接退出/强制终止操作）；主接口卡在检测到活跃 VPN 隧道时展示 `VPN` 徽章与口径提示，并在主接口存在 IPv6 地址时提供可一键复制的 `IPv6` 行，连同 `Public IP`（默认关闭的 opt-in 查询）、`Private IP`、`MAC` 与折叠 `Interfaces`。
- **就地进程控制、执行上下文与行内复制（6 个详情弹窗统一规范）**：`MemoryAppDetailSheet`、`CPUAppAttributionSheet`、`LiveAppCPUDetailSheet`、`NetworkProcessDetailSheet`、`DiskProcessWriteTargetsSheet` 与 `ProcessRemediationSheet` 均通过 `DirectProcessActionController` 就地提供「退出」与「强制终止」按钮，并通过共享组件 `ProcessExecutionContextViews.swift` 按需展示进程工作目录（工程目录，对 GUI 应用隐藏根目录 `"/"`）、过滤 `-psn_0_*` 且主目录折叠为 `~` 的命令行参数摘要、一键复制保留绝对路径的 POSIX Shell 转义完整命令以及超过 8 个并发子进程时的完整展开列表；针对短生命周期 CLI 工具（如 `rustc`），`ProcessViewModel` 在内存中维护有界 `CommandLineDirectoryLedger` 以在进程退出后仍展示本次会话近期工程目录（绝不落盘）。GUI 应用经 `NSRunningApplication` 发起退出/强退，当前用户非受保护 CLI/Helper 子进程经精确 `(pid, startTime, ownerUID, name)` TOCTOU 复验后发送 `SIGTERM`/`SIGKILL` 并轮询核验真实退出；自身进程（提示使用顶栏更多菜单退出）、`root`、其他用户与 macOS 核心系统/桌面会话进程保持硬只读保护。所有名称、PID（无千分位纯数字）、路径/标识与完整命令均采用行内紧凑复制图标（本地路径附访达定位图标），`Open Activity Monitor` 收敛为顶栏独立快捷图标。
- **GPU / Battery / Thermal / AccessoryPower（V2 后扩展）**：
  - `GPU`：接入 `.gpuUsage` 有界持久化历史与 `RangePicker(1m / 1h / 5h / 1d)` + 区间峰值标签；优先解析 Apple Silicon `IOAccelerator` 的 `"In use system memory"`、`"Alloc system memory"` 与 `"gpu-core-count"`（保留 `"In use system memory (driver)"` 兼容回退），首屏可视化 GPU 内存进度条与全部检测到的 Metal 设备明细，配合热状态上下文。
  - `Battery`：以公开 `IOPSCopyPowerSourcesInfo` 为权威主链路，附加只读可降级 `AppleSmartBattery` 硬件诊断层（有符号 64 位补码电流计算的实时充放电功率、Apple Silicon 整机功耗、适配器额定瓦数、循环次数、最大容量百分比与可选电池温度）；接入 `.batteryLevel` 有界持久化历史与 `RangePicker(1h / 5h / 1d)` + 窗口净电量变化角标，复用 P0 零轮询 `PowerSourceNotificationMonitor`（`IOPSNotificationCreateRunLoopSource`）在电源状态变更时顺手记录样本而不增加轮询功耗；内置 `LynxProgressBar`、macOS 系统电池设置快捷入口、复用 P0 近期 CPU 归因的 `Top energy consumers` 摘要与一键跳转 CPU，并集成带设置引导的 `AccessoryPower`（macOS 蓝牙/AirPods/HID/手柄及 opt-in BLE 与 iPhone/iPad 电量）。
  - `Thermal`：基于系统公开热状态通知（`ProcessInfo.thermalState`）的订阅驱动状态，纳入 `SystemHealthEvaluator` 评估，不构造虚假数值轮询。
- **Settings**：集中管理菜单栏模式（内置复用 `MenuBarStatusFormatter` 的实时预览条 `SettingsMenuBarPreview`）、监控周期（实时刷新 `1 / 2 / 5 / 10` 秒、`CPU top apps history` 后台归因 `Off / 30s / 1m / 5m`、AI 额度、磁盘容量、`Disk activity history` 轻量后台物理盘 IOKit 采样 `Off / 30s / 1m / 5m`（默认 `1m`，不含进程归因）、`Public IP refresh`（在关闭 `Show public IP` 时联动禁用并提示）、Battery/GPU 后台更新）、模块开关、本地 `History` 存储治理（展示 `history-v3.plist` 实测体积与有界桶总数、访达定位、脱敏纯净 JSON 导出、带确认弹窗的清空历史并同步刷新各模块曲线状态）、隐私、进程采集行数（`5–20` 步长 `5` Stepper）、外观偏好（`System / Dark / Light`）、登录启动、带确认弹窗的 `Reset Defaults…`（恢复默认偏好而不误删本地历史）以及底部 `Application` 操作卡（版本号、`About LynxBar`、`Quit LynxBar`）。
- **AI Quota（Opt-in）**：面向 Claude、OpenAI Codex 与 Antigravity 的多服务商订阅配额监控能力（`AIUsageProvider` / `CodexBarUsageProvider` 适配 [`CodexBarCore`](https://github.com/steipete/CodexBar) MIT，显式关闭浏览器 Cookie 抓取）已落地，支持独立按服务商开关、多卡片同屏展示、纯内存消耗速率与预计耗尽估算（`AIQuotaBurnRate`，仅当真实观测跨度 `≥ 120s` 且增量 `≥ 1%` 时展示，跨重置周期自动重建基线）以及按服务商固定任意多窗口作为 `Overview` 与菜单栏代表窗口，设计参见 [`lynxbar-ai-quota-and-opensource-plan.md`](./lynxbar-ai-quota-and-opensource-plan.md)。

---

## 3. 按需采样与生命周期（Demand-Driven Sampling）

LynxBar 通过 `MonitoringDemandCoordinator` 与 `MonitoringDemandBinding` 将 UI 可见性、菜单栏状态槽、常驻健康评估和临时修复预览解耦为引用计数式的按需采样驱动：

- **模块与页面上下文分离**：`MonitoringModule`（采样单元，如 `.cpu`、`.memory`、`.disk`、`.diskActivity`、`.diskProcessAttribution`、`.network`、`.gpu`、`.battery`、`.process`、`.networkProcessAttribution`、`.thermal`、`.numericTemperature`、`.accessoryPower`、`.aiUsage`）与 `PanelDemandContext`（顶层 `DashboardSection` + 磁盘子视角 `DiskPanelMode`）独立建模，`PanelHost` 通过按模块集合的差量 token 对账（先申请新增模块、再释放退出模块）消除共享模块切换时的 `1 → 0 → 1` 假重启，确保停留在 `.disk` 的 `Storage` 子视角时不触发 `.diskActivity` 前台实时或 `.diskProcessAttribution`（`libproc`），仅在 `.disk` + `Activity` 时按需拉起；仅在 `.network` 面板打开时才按需启用 `networkProcessAttribution`；`.aiUsage` 不在 `overviewHealthModules` 中且受 `aiUsageEnabled` 默认关闭门控。
- **五类需求来源（`DemandReason`）与双速采样档位（`SamplingMode`）**：
  - `.panel(DashboardSection)`：当前面板打开且可见的详情页；面板关闭后自动释放对应 token。
  - `.overviewHealth`：`Overview` 健康评估所需的常驻低开销信号（`[.cpu, .memory, .disk, .network, .thermal]`，不包含 `process` 或其他高成本轮询模块）。
  - `.menuBar`：菜单栏已启用状态槽所持有的长生命周期 lease token。
  - `.remediation(HealthIssueKind)`：修复动作预览与复测期间的临时采样。
  - `.scheduledRefresh`：由 `ScheduledRefreshCoordinator` 持有的后台定时更新租约；窗口隐藏或切换 Tab 时不中断在途请求与周期更新。当模块仅持有 `.scheduledRefresh` 而无前台/菜单栏需求时，双速模块（`Battery` / `GPU` / `Process` 后台 CPU 归因 / `DiskActivity` 物理盘 IOKit 统计）自动降档为 `.scheduled` 低频采样，可见时再切回 `.live` 实时采样且保留连续基线。
- **生命周期约束**：
  - 仅由长生命周期宿主（如 `AppDelegate`、`PanelHost`、协调器对象）作为 `MonitoringDemandOwner` 持有 `DemandToken`，禁止短生命周期的 SwiftUI `View` 结构体直接持有或调用 `acquire`。
  - `startSampling()` 在需求 `0 → 1` 边沿触发并立即采集一次样本；`stopSampling()` 在 `1 → 0` 边沿触发，只停止新采样，不得清空已积累的有界历史或差值基线。

---

## 4. 指标口径与系统数据源（Metric Definitions & System Sources）

| 指标 | 定义 | 系统来源 | 明确不代表 |
| --- | --- | --- | --- |
| **CPU usage** | 相邻采样间 `PROCESSOR_CPU_LOAD_INFO` tick 增量中的非 idle 比例；总量与 per-core 同口径 | Mach `host_processor_info` | load average、温度 |
| **Load average** | 系统 1 / 5 / 15 分钟 runnable / load 摘要 | `getloadavg` | CPU 百分比 |
| **Memory capacity used** | `(active + wired + compressed) / hw.memsize` | `host_statistics64`、`host_page_size`、`hw.memsize` | macOS memory pressure |
| **Memory pressure** | 系统发布的 `normal / warning / critical` 事件；首次事件前为 `unknown` | `DispatchSource.makeMemoryPressureSource` | 自定义容量阈值 |
| **Swap** | 当前 `used / total` | `vm.swapusage` | 物理内存占用 |
| **Disk capacity** | 根挂载点 `/` 的 `total`、`available`、`used`（`used = total - available`）与可选 APFS `volumeAvailableCapacityForImportantUsageKey` 可清除余量提示 | `getmntinfo` 真实文件系统记录 + `URL.resourceValues` | 吞吐、IOPS、读写延迟 |
| **Disk SMART health & lifespan** | 物理 SSD 估算剩余标称寿命（`100% − PERCENTAGE_USED`）、十进制 SI 累计写入（TBW，`DATA_UNITS_WRITTEN × 512,000 B`）、可用备用块、通电时长/次数、温度与硬件告警位；随 `.disk` 低频周期采样，绝不读取硬件序列号 | 公开 IOKit `NVMeSMARTLib.plugin`（Log Page `02h`）+ `ATASMARTLib.plugin` | 不支持透传的 USB 桥接盘、绝对剩余天数预测 |
| **Disk activity & IOPS** | 全部真实物理块设备（排除 `.dmg`/RAM disk 等虚拟介质）相邻采样间的 64 位读写字节与操作计数差值 / 实际采样间隔；热插拔或回退时重建单盘基线 | IOKit `IOBlockStorageDriver` (`Statistics`) + `IOMedia` | 单文件写入速率、SSD SMART 寿命 |
| **Disk process I/O & write targets** | 当前登录用户进程的累计磁盘读写字节差值速率、`ProcessIdentity` 级本次会话累计字节，以及按需点击单进程时其当前持有的可写常规文件句柄（`FWRITE` + `S_IFREG`）与工作目录 | `libproc`（`proc_pid_rusage` / `RUSAGE_INFO_V4`、`PROC_PIDLISTFDS`、`PROC_PIDFDVNODEPATHINFO`、`PROC_PIDVNODEPATHINFO`） | `root`/系统守护进程 I/O、极短命临时文件、单文件 MB/s |
| **GPU utilization & memory** | `Device Utilization %` / `Renderer` / `Tiler` 利用率（`.gpuUsage` 4 层有界持久化）、在用显存（优先 `"In use system memory"`，回退 `"In use system memory (driver)"`）、已分配显存（`"Alloc system memory"`）与核心数（`"gpu-core-count"`） | IOKit `IOAccelerator` + `MTLCopyAllDevices()` | 逐进程 GPU 算力归因 |
| **Battery state & hardware telemetry** | 公开电源电量/状态/估算时间（权威主源，`.batteryLevel` 零轮询持久化），附加只读可降级循环次数、最大容量比例、有符号充放电功率、整机功耗与适配器瓦数 | `IOPSCopyPowerSourcesInfo` + `IOPSNotificationCreateRunLoopSource` + 可选 IOKit `AppleSmartBattery` | 逐应用精确瓦数耗电 |
| **Network rate** | 同一主接口相邻累计 byte counter 差值 / 实际采样间隔；接口切换时重建 baseline | `sysctl`（`IFMIB_IFDATA` / `ifmibdata`，64 位字节计数）+ `getifaddrs`（地址 / MAC / flags） | 所有接口总流量、网络质量 |
| **CPU core topology** | Apple Silicon P-Core / E-Core 数量与逐核归属（交叉校验通过才分组，否则仅展示核数摘要并回退统一网格） | `sysctlbyname(hw.perflevel*)` + IOKit `IODeviceTree:/cpus`（`logical-cpu-id` / `cluster-type`） | 猜测索引顺序 |
| **Primary interface** | 优先取默认 IPv4 路由的 `PrimaryInterface`；否则从 up、running、有地址的物理接口中按名称确定性选择；结合 `SCNetworkInterfaceCopyAll` 分类介质 | `SystemConfiguration` + `getifaddrs` | 永远固定为 `en0` 或硬编码 Wi-Fi |
| **Public IP** | 默认关闭的 opt-in HTTPS 查询结果；关闭开关或关闭状态启动时清除本地缓存 | 公网 IP 查询端点 | 本地接口地址 |
| **Process CPU / memory & app attribution** | 实时视图采用 `/bin/ps`（`setuid root`，全用户即时 `%CPU` 按逻辑核心数归一化至整机 `0%–100%` 口径 + RSS）与 `libproc` 混合采样；后台低频归因默认仅用无特权 `libproc`（跳过 `/bin/ps` 与图标解析），当整机 CPU ≥ 35% 时按既定后台周期补充 `/bin/ps` 以覆盖跨用户/系统进程，按 `.app` 边界与可执行路径增量聚合应用级 CPU 消耗并按时间交集比例分摊写入有界分桶 | `/bin/ps`（`LC_ALL=C`）、`proc_listallpids`、`proc_pidinfo`、`proc_pidpath`、`mach_timebase_info`、`NSRunningApplication` | 应用能耗、未运行期间回填或内核完整诊断 |
| **Process execution context (`cwd` & `argv`)** | 详情弹窗打开时按需读取可见子进程工作目录与启动命令参数（前后置 `PROC_PIDTBSDINFO` 双重 TOCTOU 校验，扫描读满 `argc` 即停；命令行工具在纯内存有界台账中附带记录本次会话近期活跃工程目录，不落盘） | `proc_pidinfo(PROC_PIDVNODEPATHINFO)`、`sysctl(CTL_KERN, KERN_PROCARGS2)`、`PROC_PIDTBSDINFO` | `envp` 环境变量、跨用户受限进程参数、持久化历史路径 |

---

## 5. 健康评估与行动规则（System Health & Action Rules）

`SystemHealthEvaluator` 使用纯函数式的可测试规则集合评估系统状态，不计算 `0–100` 综合分。最终状态取所有触发问题中的最高 `HealthSeverity`（排序：`collecting < healthy < attention < critical`）；若必需信号未就绪且尚无问题，则返回 `collecting`。

| 信号 | Attention | Critical | 行动导向 |
| --- | --- | --- | --- |
| **CPU** | 最近 30 秒窗口（至少覆盖 27 秒）平均值 `≥ 85%` | 同窗口平均值 `≥ 95%` | 进入 CPU，检查趋势、per-core 分布与高 CPU 进程 |
| **Memory** | macOS 发布 `warning` | macOS 发布 `critical` | 进入 Memory，检查压力、Swap 与高内存进程 |
| **主磁盘剩余** | `≤ 15%` 或 `≤ 30 GB` | `≤ 5%` 或 `≤ 10 GB` | 进入 Disk，确认主卷剩余空间或启动 Trash-safe `DiskCleanup` |
| **内置磁盘 SMART 寿命** | 估算剩余寿命 `≤ 10%` 或存在 NVMe 介质错误（`MEDIA_ERRORS > 0`） | NVMe `CRITICAL_WARNING != 0`、备用块低于阈值或 ATA SMART 阈值超限 | 进入 Disk（`Storage`），检查 SMART 硬件详情并及时备份数据 |
| **主网络** | 已完成接口枚举但无主物理接口 | 无自动 Critical | 进入 Network，检查主接口与高级接口列表 |
| **系统热状态（Thermal）** | `ProcessInfo.thermalState` 为 `fair` 或 `serious` | `ProcessInfo.thermalState` 为 `critical` | 检查 CPU / GPU 负载与散热状态上下文 |
| **内置电池（Battery）** | 电池放电且电量 `≤ 15%`（复用零轮询系统电源通知，插电或无电池台式机不触发） | 电池放电且电量 `≤ 5%` | 进入 Battery，检查实时功耗与高耗能应用 |
| **AI 订阅额度（Opt-in）** | 已启用且新鲜代表窗口剩余 `≤ 10%`，或已启用服务商凭据缺失/过期/未授权（排除瞬态 `429`） | 无自动 Critical | 进入 AI，查看消耗节奏或按引导刷新本机 CLI 登录态 |

说明：菜单栏健康点、顶部 Header 徽章与 `Overview` 统一经由 `SystemHealthInput.live(...)` 计算，保证三端完全同源；阈值触发文案包含实际测量值或系统压力/热状态级别，并通过 `Review` 导航至对应详情页；`isReady` 就绪判定不依赖电池或 AI；Network 吞吐量没有“越高越坏”的通用方向，因此不参与健康 severity 判定。

---

## 6. 采样周期、有界历史与时间窗口（Cadence, Bounded History & Range Semantics）

### 6.1 采样与落盘策略

- **实时指标（CPU / Memory / Network / GPU / Battery / Process）**：遵循设置中的 `1 / 2 / 5 / 10` 秒实时 cadence；`Settings` 在加载与写入时统一校验 `updateInterval` 与 `processTopN`（`5...20`），无效频率回落到 `2` 秒。
- **磁盘容量（Disk capacity）**：启动后立即采样，之后按独立设置的 `10 分钟 / 1 小时 / 1 天` cadence 运行（默认 `10 分钟`，不跟随秒级刷新）。切换 cadence 时取消当前等待、立即采样一次并重新计时；无效存储值回落到 `10 分钟`。
- **Public IP**：仅在显式开启时最多每 `600` 秒刷新一次，缓存键存储在与 `Settings` 一致的 `UserDefaults` 中；失败时保留缓存标注或返回 `unavailable`，开关关闭时立即清除缓存，不伪造数值。
- **历史持久化**：变更后去抖写入本地有界二进制归档（`history-v3.plist`，兼容从旧版 `history-v2.json` 迁移，原子写）；遇到瞬态读取错误时不提前标记 `isLoaded` 以防误覆盖已有归档；应用正常终止时并发清理常驻 CLI 会话并 flush 历史，面板关闭时触发低成本 flush。
- **测试宿主与持久化隔离**：`Settings.shared` 在 XCTest 宿主进程下自动切换为按进程隔离的临时 `UserDefaults` suite，且 `AppDelegate` 跳过 `SMAppService` 同步与真实历史目录访问，保证运行单测不污染用户本地配置。

### 6.2 四层有界历史归档

| 层级 | 桶宽 | 保留期 | 服务范围 |
| --- | ---: | ---: | --- |
| **Live memory** | 原始真实样本 | 5 分钟（仅内存） | `1m` |
| **Archive A** | 15 秒平均桶 | 1 小时 | `1h` |
| **Archive B** | 1 分钟平均桶 | 5 小时 | `5h` |
| **Archive C** | 5 分钟平均桶 | 1 天 | `1d` |
| **Archive D** | 30 分钟平均桶 | 1 周 | `1w` |

每个持久化序列（CPU usage、Memory capacity used、Disk capacity used / `.diskCapacityUsedBytes`、Disk read / write、Network download / upload、GPU usage、Battery level）独立维护四层聚合与 retention 清理；秒级 live 样本不落盘，应用重启后 `1m` 视图从当前运行期重新 warm up。每个序列最多保留约 `1,164` 个持久桶，物理磁盘读写传输增量通过跨 15 秒桶字节守恒分摊（24 小时有界，支持时钟回拨排序与对齐裁剪）落入 `diskTransferBuckets`，确保持久化文件体积长期有界。

此外，`MetricHistoryStore` 在同一 `history-v3.plist`（向后兼容 `schemaVersion = 2` 可选字段）中维护两层**有界应用级 CPU 归因桶**，用于支撑 CPU 页 `Recent` 近期大头应用排行：
- **内存实时缓冲**：保留最近 5 分钟增量样本（服务 `1m` 窗口，不落盘）。
- **1 分钟持久桶（`cpuAttribution1mBuckets`）**：保留 1 小时（最多 60 桶，服务 `1h` 窗口）。
- **5 分钟持久桶（`cpuAttribution5mBuckets`）**：保留 24 小时（最多 288 桶，服务 `5h` / `1d` 窗口）。
- 每个持久桶仅保留按累计 `cpuTimeNs` 排名前 16 的应用明细，长尾归入 `otherCPUTimeNs` 保证总量分母与存储体积双重有界。

### 6.3 时间范围与 Warm-Up 语义

- **可用范围**：`CPU / Memory / Network / GPU` 与 `Disk Activity` 支持 `1m / 1h / 5h / 1d`；`Battery` 支持 `1h / 5h / 1d`；`Disk Storage` 容量支持 `1h / 1d / 1w`；`Overview` 主趋势固定最近 60 秒。
- **严格时间边界**：查询严格基于 `[now - range.duration, now]` 的真实时间戳窗口，不按样本个数猜测时长，不插值、不回填未运行期间的数据。真实时间跨度覆盖不足目标范围 `90%` 时，界面明确显示 warming up 与实际 available duration。

---

## 7. 视觉系统、交互与辅助功能（Visual System, Interaction & Accessibility）

### 7.1 双外观语义视觉 Token（`Theme`）

- **动态色彩体系**：`Theme` 为所有表面（`surface` / `raised` / `raisedStrong`）、文本（`ink` / `secondaryInk` / `mutedInk`）、分割/悬浮/选中叠加（`divider` / `hoverFill` / `selectedFill`）、状态色（`health` / `warning` / `critical`）、CPU 分核阶梯与指标序列（`cpu`、`memory`、`disk`、`gpu`、`battery`、`networkInput`、`networkOutput`）提供 `light` / `dark` 双套 sRGB `NSColor` 动态 provider，随窗口 `effectiveAppearance` 自动解析，并在单元测试中校验 WCAG 2.1 对比度门槛。
- **空间与字体阶梯**：`Theme.Spacing`（`4 / 8 / 12 / 16`）、`Theme.Radius`（`7 / 10 / 12`）与基于 `SwiftUI.Font.system(_:design:)` 的 Dynamic Type 语义字阶（`title`、`title2`、`body`、`subheadline`、`caption`、`micro`、`metricValue`、`statValue`），支持系统文字大小缩放。
- **原生图标与防错边界**：统一使用 SF Symbols 与真实应用图标，不使用手绘 SVG 或 Web/CSS 替代界面；Network 曲线以青色实线配柔和面积填充（下载，`areaOpacity: 0.15`）与琥珀/黄色实线（上传，`areaOpacity: 0`）区分方向，并通过 `NetworkSeriesLegend` 暴露清晰的图例与 VoiceOver 标签（`"Download uses cyan solid; upload uses yellow solid"`；当前未实现 `differentiateWithoutColor` 线型切换）。

### 7.2 交互、命中区域与辅助功能契约

- **卡片与安全区**：`V2Card` 提供圆角容器外壳；标准内容通过 `V2InsetCardContent` 获得 `12pt` 横向、`8pt` 纵向安全区，防止标题贴边或数值裁切。
- **完整可见命中区域（`v2InteractiveSurface()`）**：自定义 `plain` button 在完成 frame 布局后统一声明 `contentShape(Rectangle())`，确保 tab、范围选择器、底部导航、健康行、行动行、进程行、复制按钮和折叠行整个可见背景均可点击，而非仅响应文字或图标本身。
- **Hover 与键盘焦点分离**：可交互行提供 `hoverFill` 反馈；`FocusState` 使用独立焦点环颜色（`Theme.focusRingColor(isSelected:)`），与选中态填充（`selectionSoft` / `selectedFill`）明确区隔。
- **精确剪贴板边界**：`ClipboardAction` 对空值拒绝写入，非空值逐字节写入 `NSPasteboard`，成功后展示限时反馈与明确 AX label。
- **悬停指标解释注册表（`MetricHelpTopic` / `MetricHelpCoordinator` / `MetricHelpBadge`）**：在各资源与 AI 详情页的专业指标旁统一提供紧凑 `?` 徽标（`Overview` 与 `OverviewAIQuotaRow` 保持零干扰不挂 `?`），悬停约 `160ms` 或点击固定后由单例 `MetricHelpCoordinator` 通过非激活无边框浮层（`NonActivatingHelpPanel`，不抢占 `StatusBarPanel` 键焦点，保持 `⌘,` 与 `⌘1–⌘8` 快捷键可用，且 `Esc` 优先仅关闭浮卡）在触发点上方（顶部空间不足时自动翻转至下方）弹出结构化双语卡片（「含义 / What it is」与「有什么用 / Why it matters」），并随滚动、点击外部或切页自动收起；所有解释文案集中维护在 `Kit/MetricHelp.swift` 与双语 `Localizable.strings` 中，确保与真实系统数据源口径一致。
- **诚实空状态与 AX 语义**：导航与范围选择器具备 `.isSelected` trait；折叠区明确暴露 `Expanded` / `Collapsed` AX value；所有采集前/异常/缓存场景诚实显示 `Collecting` / `Unavailable` / `Cached` / `Warming up`。

---

## 8. 代码模块映射（Module Mapping）

> 以下路径以应用源码根目录下的相对模块层级表示（`App/`、`Kit/`、`Providers/`、`Modules/`）。

| 能力域 | 主要实现路径 |
| --- | --- |
| **应用入口、状态栏与宿主面板** | `App/AppDelegate.swift`、`App/MenuBarStatusPresenter.swift`、`Kit/PanelHost.swift` |
| **面板框架与底部导航** | `Modules/Dashboard/DashboardView.swift` |
| **Overview / 健康评估 / Attention** | `Modules/Dashboard/OverviewView.swift`、`Kit/SystemHealth.swift` |
| **按需采样协调与路由映射** | `Kit/MonitoringDemand.swift`、`Kit/MonitoringDemandBinding.swift` |
| **双外观 Token 与 V2 基础组件** | `Kit/Theme.swift`、`Kit/V2Components.swift`、`Kit/MetricHelp.swift`、`Kit/Charts/`、`Kit/ContinuousChart.swift` |
| **有界历史、窗口、CPU 归因与设置** | `Kit/MetricHistory.swift`、`Kit/CPUAttribution.swift`、`Kit/RecentSampleWindow.swift`、`Kit/Settings.swift`、`Kit/Formatters.swift` |
| **精确剪贴板与修复上下文** | `Kit/ClipboardAction.swift`、`Kit/Remediation/`、`Providers/ProcessAction/` |
| **各资源详情与视图模型** | `Modules/CPU/`、`Modules/Memory/`、`Modules/Disk/`、`Modules/Network/`、`Modules/GPU/`、`Modules/Battery/`、`Modules/Process/`、`Modules/Thermal/`、`Modules/Settings/`、`Modules/About/`、`Modules/ReportIssue/` |
| **Mole 风格四模式磁盘清理** | `Modules/DiskCleanup/`（`DiskCleanupStudioViewModel`、`DiskCleanupView`、`DiskCleanupModeViews`、`DiskCleanupWindowController`）、`Providers/DiskCleanup/`（`FastDiskScanner`、`CleanupCatalog`、`CleanupCommandRunner`、`AppUninstallInspector`、`DiskCleanupExecutor`、`LocalDiskTrashAdapter`） |
| **AI 订阅额度监控（Opt-in）** | `Providers/AIUsage/`、`Modules/AIUsage/` |
| **系统指标 Providers** | `Providers/CPUProvider.swift`、`Providers/MemoryProvider.swift`、`Providers/DiskProvider.swift`、`Providers/DiskSMARTProvider.swift`、`Providers/DiskActivityProvider.swift`、`Providers/DiskProcessProvider.swift`、`Providers/NetworkProvider.swift`、`Providers/NetworkProcessProvider.swift`、`Providers/GPUProvider.swift`、`Providers/BatteryProvider.swift`、`Providers/ProcessProvider.swift`、`Providers/ProcessExecutionContext.swift`、`Providers/Thermal/`、`Providers/AccessoryPower/` |

---

## 9. 设计权衡与已知约束（Tradeoffs & Known Constraints）

1. **应用关闭期间不采集**：应用定位为纯前端菜单栏工具，不驻留后台 daemon；`1w` 与 `1d` 视图仅反映应用实际运行期积累的聚合桶，不代表连续内核遥测。
2. **主接口与主卷聚焦**：`Overview` 与主指标聚焦系统默认路由的 IPv4 主物理接口及根挂载点 `/`，避免虚拟网卡、APFS 共享容器与外置磁盘造成的重复计数误导；高级明细收拢至折叠列表。
3. **1 天 Disk cadence 的稀疏性**：选择低频 `1 天` 磁盘容量轮询可把采样成本降至最低，但短时间窗口（`1h` / `1d`）会诚实处于 warm-up 或稀疏样本状态，不会通过插值制造连续曲线。
4. **300 秒（5 分钟）持久化去抖**：历史归档采用 300 秒（5 分钟）去抖写盘与退出/关闭面板 flush 的折中方案，在降低磁盘 I/O 与减少异常退出丢失之间取得平衡。
5. **Public IP 依赖外部网络**：该功能默认关闭（opt-in）；启用后受限于外部 HTTPS 服务与本机连通性，不可达时严格区分为 `Cached` 或 `Unavailable`。
