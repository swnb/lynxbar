# LynxBar 统一后台定时更新架构与实施技术方案

> **状态**：已确认并实施  
> **适用基线**：macOS 14.0+ · Swift 6（`SWIFT_STRICT_CONCURRENCY: complete`）· `com.swnb.LynxBar`  
> **关联文档**：[核心架构与设计规范](./v2-architecture-design.md) · [磁盘面板演进与 Mole 风格磁盘清理方案](./disk-panel-and-cleanup-plan.md) · [AI 配额与开源方案](./lynxbar-ai-quota-and-opensource-plan.md) · [CPU 排行与持久化方案](./cpu-ranking-and-persistence-plan.md)

---

## 目录与快速导航

1. [背景与核心目标](#1-背景与核心目标)
2. [总体架构设计](#2-总体架构设计)
   - [2.1 `MonitoringDemandCoordinator` 扩展：`.scheduledRefresh` 与 `SamplingMode`](#21-monitoringdemandcoordinator-扩展scheduledrefresh-与-samplingmode)
   - [2.2 统一调度模型：`ScheduledRefreshInterval` 与 `ScheduledRefreshCoordinator`](#22-统一调度模型scheduledrefreshinterval-与-scheduledrefreshcoordinator)
   - [2.3 系统唤醒补采与节流保护](#23-系统唤醒补采与节流保护)
3. [分模块接入规格](#3-分模块接入规格)
4. [UI 与设置交互设计](#4-ui-与设置交互设计)
5. [测试覆盖与验收门禁](#5-测试覆盖与验收门禁)

---

## 1. 背景与核心目标

在既有的纯按需采样模型中，仅 `overviewHealthModules`（`[.cpu, .memory, .disk, .network, .thermal]`）常驻后台；其余模块（如 `AIUsage`、`Battery`、`GPU`）仅依赖 `PanelHost` 持有的 `.panel(section)` 或菜单栏槽位 `.menuBar`。因此当用户隐藏弹窗或切换到其他 Tab 时，未配置在菜单栏的模块会立即触发 `stopSampling()`，取消在途请求并中止后续定时轮询。

本方案引入一套**通用的后台定时更新框架**，核心目标：
1. **后台持续更新**：开启定时更新的模块在隐藏弹窗、切换 Tab 后继续按设定周期在后台更新，不取消在途请求。
2. **明确 `Off` 语义**：当某模块关闭后台定时更新（`.off`）时，仅在面板打开/可见时刷新一次（配节流冷却保护）以提供最新数据，不在后台持续轮询。
3. **双速采样降功耗**：对原本高频秒级采样的模块（`Battery` / `GPU` / `Process` 后台 CPU 归因 / `DiskActivity` 物理盘 IOKit 读写统计），后台仅持有 `.scheduledRefresh` 时自动降档为低频采样（且 `Process` 后台仅走轻量无特权 `libproc`，`DiskActivity` 后台仅读取物理盘 IOKit 计数器而不触发 `libproc` 进程归因），面板打开或菜单栏展示时自动切回实时 `liveInterval`。
4. **可扩展统一注册表**：新模块只需在 `ScheduledRefreshModule` 注册周期选项、默认值与前置门控，即可无缝接入后台定时更新与系统唤醒补采。

---

## 2. 总体架构设计

```mermaid
flowchart TD
    ST["Settings (@NormalizedPublished 周期与开关)"] --> SRC["ScheduledRefreshCoordinator (MonitoringDemandOwner)"]
    WK["NSWorkspace.didWakeNotification (唤醒缓冲)"] --> SRC
    SRC -->|".scheduledRefresh token"| DC["MonitoringDemandCoordinator"]
    PH["PanelHost (.panel token)"] --> DC
    MB["MenuBarDemandLeaseStore (.menuBar token)"] --> DC
    AD["AppDelegate (.overviewHealth token)"] --> DC
    DC -->|"SamplingMode: .stopped / .scheduled / .live"| VM["AIUsage / Battery / GPU / Network / Disk ViewModels"]
```

### 2.1 `MonitoringDemandCoordinator` 扩展：`.scheduledRefresh` 与 `SamplingMode`

- `DemandReason` 新增 `case scheduledRefresh`。
- 新增 `enum SamplingMode: Equatable, Sendable { case stopped, scheduled, live }`：
  - `count == 0` → `.stopped`
  - 仅存在 `.scheduledRefresh` 原因 → `.scheduled`
  - 存在 `.panel` / `.menuBar` / `.overviewHealth` / `.remediation` 任一原因 → `.live`
- 保留现有 `onDemandChange: ((MonitoringModule, Bool) -> Void)?` 回调完全向后兼容，同时新增 `onSamplingModeChange: ((MonitoringModule, SamplingMode) -> Void)?` 与只读查询 `samplingMode(for:)`。
- 由此：
  - 窗口关闭或切换 Tab 时，对持有 `.scheduledRefresh` 的模块仅发生 `.live → .scheduled` 降档（`isDemanded` 保持 `true`），绝不触发 `stopSampling()`。
  - `overviewHealthModules` 维持 `[.cpu, .memory, .disk, .network, .thermal]` 不变。

### 2.2 统一调度模型：`ScheduledRefreshInterval` 与 `ScheduledRefreshCoordinator`

新增 `Sources/LynxBar/Kit/ScheduledRefresh.swift`：
- `ScheduledRefreshInterval: TimeInterval`（秒/分钟/小时档位，其中 `.thirtySeconds` 仅开放给本地无网络开销的 `cpuAttribution` 与 `diskActivity`）：
  - `.off` (`0`)
  - `.thirtySeconds` (`30`)
  - `.oneMinute` (`60`)
  - `.fiveMinutes` (`300`)
  - `.tenMinutes` (`600`)
  - `.fifteenMinutes` (`900`)
  - `.thirtyMinutes` (`1_800`)
  - `.oneHour` (`3_600`)
  - `.sixHours` (`21_600`)
- `ScheduledRefreshModule` 声明每个支持后台定时更新模块的：
  - 允许周期集合（按模块节奏与限流要求约束）
  - 默认周期
  - 前置隐私/业务门控（如 `aiUsage` 要求 `settings.anyAIUsageEnabled == true`）
- `ScheduledRefreshCoordinator`（`@MainActor`，遵守 `MonitoringDemandOwner`）：
  - 在 `AppDelegate` 完成 `MetricHistoryStore.shared.load()` 后显式 `start()`（XCTest 宿主下跳过）。
  - 订阅 `Settings` 中各模块开关与周期，按需 `acquire` / `cancel` `.scheduledRefresh` token。
  - 在 `applicationWillTerminate` 时释放所有后台 token 与唤醒观察者。

### 2.3 系统唤醒补采与节流保护

- 订阅 `NSWorkspace.didWakeNotification`：系统唤醒后等待短缓冲（默认 `4s`，可注入测试时钟/延迟），通知已启用后台定时更新且当前活跃的模块检查是否超时；若距离上次成功更新已超过当前周期且未因鉴权错误停试，则触发单飞补采。
- **节流规则**：
  - `AIUsage`：冷却保护 `cooldown = min(60, activeInterval * 0.5)`（`.off` 时默认 `60s` 防频繁开关面板刷接口）；手动刷新 `5s` 防连点 + 单飞去重 + 429 `Retry-After` / 指数退避。
  - 切换定时周期时计算 `elapsed = now - lastSuccessfulFetchAt`：已超时立即补采，未超时等待剩余时间 `max(1, newInterval - elapsed)`，避免调频引发突发请求。

---

## 3. 分模块接入规格

| 模块 | 允许档位 | 默认值 | 后台租约条件 | `.off` 行为 | 菜单栏 TTL / 备注 |
| --- | --- | --- | --- | --- | --- |
| **AI Quota (`aiUsage`)** | `Off / 1m / 5m / 15m / 30m / 1h` | `5m` | `anyAIUsageEnabled && interval != .off` | 仅打开面板/可见时刷新一次（带 60s 冷却），不后台循环 | 动态 TTL `max(900, interval * 3)` |
| **Public IP (`network`)** | `Off / 10m / 30m / 1h / 6h` | `10m` | 依托常驻 `NetworkViewModel` 且 `showPublicIP` | `showPublicIP` 开启时仅打开网络面板刷新一次（带 60s 冷却），支持手动刷新 | 关闭 `showPublicIP` 立即清缓存 |
| **Disk (`disk`)** | `10m / 1h / 1d`（慢频率） | `10m` | `overviewHealthModules` 常驻 | 保留现有 `DiskCapacityCadence` 兼容 | TTL `diskCadence * 3` |
| **Battery (`battery`)** | `Off / 1m / 5m / 15m / 30m` | `Off` | `interval != .off` | 仅打开面板或菜单栏槽位可见时按 `liveInterval` 采样（充电图标仍由零轮询 `IOPSNotification` 实时驱动） | 双速：后台低频、前台实时 |
| **GPU (`gpu`)** | `Off / 1m / 5m / 15m / 30m` | `Off` | `interval != .off` | 仅打开面板或菜单栏槽位可见时按 `liveInterval` 采样 | 双速：后台低频、前台实时 |
| **CPU Attribution (`cpuAttribution`)** | `Off / 30s / 1m / 5m` | `30s` | `interval != .off` | 仅面板打开时在内存中累积；关闭后保留已有有界桶并在 `Recent` 空态提示去设置开启 | 双速：后台默认纯 `libproc`（整机 CPU ≥ 35% 时按同周期补充 `/bin/ps` 覆盖系统进程）、前台混合实时；按时间交集分摊写入 `history-v3.plist` 1m/5m 归因桶 |
| **Disk Activity (`diskActivity`)** | `Off / 30s / 1m / 5m` | `1m` | `interval != .off` | 仅切入 Disk `Activity` 子视角时实时采样；关闭后在 `1h / 5h / 1d` 覆盖未满时提示前往设置开启 | 双速：后台纯 IOKit `IOBlockStorageDriver`（不含 `libproc` 进程归因）、前台 `Activity` 子视角实时；`.scheduled <-> .live` 保留连续基线，休眠断档自动重建，跨 15 秒桶字节守恒分摊 |

---

## 4. UI 与设置交互设计

1. **AI 页面（`AIUsagePanelView`）**：
   - 在底部卡片新增「自动更新 / Auto-refresh」周期选择器（`关闭 / 1 分钟 / 5 分钟 / 15 分钟 / 30 分钟 / 1 小时`），无需跳转设置即可直接调整 AI 后台定时更新频率。
   - 更新时间提示（Tooltip）同步展示当前自动更新周期或仅打开时刷新状态。
2. **Network 页面（`NetworkPanelView`）**：
   - 当 `showPublicIP == true` 时支持手动触发公网 IP 刷新，且打开 Network 页面时若 Public IP 设为 `Off`（仅打开时更新）会自动检查并按冷却刷新一次。
3. **Settings 页面（`SettingsView`）**：
   - 在 `Monitoring` 分组下集中管理：实时刷新频率、`CPU top apps history` 后台归因（默认 30 秒，纯本地有界聚合）、AI 额度后台定时更新、磁盘容量慢频率采样、`Disk activity history` 物理盘后台读写历史（默认 1 分钟，仅 IOKit 计数器，不含进程归因）、公网 IP 定时更新（当 `Privacy` 中 `Show public IP` 关闭时自动禁用并提示）、电池后台定时更新、GPU 后台定时更新。
   - 底部新增 `Application` 操作卡，展示版本号并提供 `About LynxBar` 与 `Quit LynxBar` 按钮；同步保持中英文 `Localizable.strings` 100% 键对齐。

---

## 5. 测试覆盖与验收门禁

- 新增 `ScheduledRefreshTests.swift`：覆盖 `MonitoringDemandCoordinator` 的 `.scheduledRefresh` / `SamplingMode` 切档、`ScheduledRefreshCoordinator` 租约与唤醒补采、`AIUsageViewModel` 自定义周期 / 切频平滑重算 / `.off` 仅打开刷新一次 / 动态 TTL、`NetworkViewModel` Public IP 可配置周期与 `.off` 模式、`BatteryViewModel` / `GPUViewModel` 双速采样与 `Settings` 规范化持久化。
- 运行全量 `xcodebuild test` 与零警告验证，确保无回归。
