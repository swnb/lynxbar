# LynxBar CPU 进程排行与本地持久化修复技术方案

> **状态**：R1/R2、P0 CPU 双分布归因与有界持久化及 P1 进程执行上下文与全详情弹窗统一均已实施  
> **适用基线**：macOS 14.0+ · Swift 6（`SWIFT_STRICT_CONCURRENCY: complete`）· `com.swnb.LynxBar`  
> **关联文档**：[核心架构与设计规范](./v2-architecture-design.md) · [后台定时更新方案](./background-scheduled-refresh-plan.md) · [AI 配额与开源方案](./lynxbar-ai-quota-and-opensource-plan.md) · [开发者指南](../development/getting-started.md)

---

## 目录与快速导航

1. [背景与问题现象](#1-背景与问题现象)
2. [R1：CPU 进程排行缺陷分析与修复方案](#2-r1cpu-进程排行缺陷分析与修复方案)
   - [2.1 根因一：`proc_listallpids` 字节长度与 PID 数量语义混淆](#21-根因一proc_listallpids-字节长度与-pid-数量语义混淆)
   - [2.2 根因二：Apple Silicon Mach 绝对时间 ticks 未换算为纳秒](#22-根因二apple-silicon-mach-绝对时间-ticks-未换算为纳秒)
   - [2.3 溢出安全换算算法与整机 `0%–100%` 口径保持](#23-溢出安全换算算法与整机-0100-口径保持)
   - [2.4 R1.1 升级：`/bin/ps` + `libproc` 混合采样（覆盖全用户与短生命周期进程）](#24-r11-升级binps--libproc-混合采样覆盖全用户与短生命周期进程)
3. [R2：本地数据持久化审计与修复方案](#3-r2本地数据持久化审计与修复方案)
   - [3.1 Hosted XCTest 污染 `UserDefaults.standard` 根因链路](#31-hosted-xctest-污染-userdefaultsstandard-根因链路)
   - [3.2 `Settings` 测试隔离、数值校验与 `@Published` 去重入改造](#32-settings-测试隔离数值校验与-published-去重入改造)
   - [3.3 `NetworkViewModel` 公网 IP 缓存隔离与退出/关闭清理](#33-networkviewmodel-公网-ip-缓存隔离与退出关闭清理)
   - [3.4 `MetricHistoryStore` 瞬态读错防护与 `AppDelegate` 并发退出 Flush](#34-metrichistorystore-瞬态读错防护与-appdelegate-并发退出-flush)
   - [3.5 本地状态持久化全量审计矩阵](#35-本地状态持久化全量审计矩阵)
   - [3.6 Ad-hoc 本地签名（CDHash 轮换）对各类本地状态的影响边界](#36-ad-hoc-本地签名cdhash-轮换对各类本地状态的影响边界)
4. [回归测试策略与验收标准](#4-回归测试策略与验收标准)
5. [实施顺序与风险控制](#5-实施顺序与风险控制)
6. [P0 演进：CPU 双分布归因与有界分桶持久化](#6-p0-演进cpu-双分布归因与有界分桶持久化)
7. [P1 演进：进程执行上下文（工作目录与启动参数）与全详情弹窗统一](#7-p1-演进进程执行上下文工作目录与启动参数与全详情弹窗统一)

---

## 1. 背景与问题现象

在当前 LynxBar 基线中存在两类影响核心可信度的问题，同时工作区中已包含 10 个未提交的电池/外设充电状态 `⚡︎` UI 改动文件（需完整保留并纳入后续构建部署）：

1. **R1（CPU 进程排行严重失真且缺失大量进程）**：在 Apple Silicon 设备上，CPU Top-N 榜单遗漏大量活跃进程，且被采样到的进程 CPU 占用率普遍偏低约 40 倍以上，连带导致 `ProcessRemediationSuggestionPolicy` 的 `5%`（`0.05`）处置建议门槛几乎无法被触发。
2. **R2（重新构建部署 `/Applications/LynxBar.app` 后 AI 配置回退）**：用户在 Settings 或 AI 面板中勾选 OpenAI Codex 或 Antigravity（Gemini）后，只要运行本地测试 + 重新构建替换 `/Applications/LynxBar.app`，配置就会莫名回退为默认的 Claude，同时开机自启等配置也可能被测试宿主覆写。

---

## 2. R1：CPU 进程排行缺陷分析与修复方案

### 2.1 根因一：`proc_listallpids` 字节长度与 PID 数量语义混淆

在 Darwin `<libproc.h>` 中，`int proc_listallpids(void * buffer, int buffersize)` 的契约具有容易被误用的不对称性：
- 当 `buffer == nil` 且 `buffersize == 0` 时，返回值是当前系统进程数量估算值 `pidCount`（单位：**PID 个数**）。
- 当传入非空缓冲区 `&pids` 时，第二个参数 `buffersize` 的单位是**字节数（bytes）**，而返回值 `written` 的单位仍是**实际写入的 PID 个数**（即 `bytes_written / sizeof(Int32)`）。

当前 `Sources/LynxBar/Providers/ProcessProvider.swift` 的实现为：

```swift
let pidCount = proc_listallpids(nil, 0)
guard pidCount > 0 else { return ([], [:]) }

var pids = [Int32](repeating: 0, count: Int(pidCount))
let written = proc_listallpids(&pids, pidCount)
```

这导致了三个问题：
1. **75% 进程被静默截断**：`Int32` 占 4 字节，将 `pidCount` 当作字节数传入内核后，内核只填充 `pidCount / 4` 个 PID（例如系统有 646 个进程时仅返回 161 个），约 75% 的活跃进程根本未进入采样循环。
2. **缺少并发新进程余量**：两次 `proc_listallpids` 调用之间系统可能新派生进程，缓冲区应按 `Int(pidCount) + 64` 预留槽位余量。
3. **缺少循环上界防越界**：遍历应以 `min(Int(written), pids.count)` 为上界，防止极端情况下越界访问。

**修复设计**：
- 在 `ProcessProvider` 中提取可单测的纯辅助函数：
  - `pidBufferCapacity(estimatedCount: Int32) -> Int`：当 `estimatedCount > 0` 时返回 `Int(estimatedCount) + 64`，否则返回 `0`。
  - `pidBufferByteSize(slotCount: Int) -> Int32`：返回 `Int32(clamping: max(0, slotCount) * MemoryLayout<Int32>.stride)`（若超出 `Int32.max` 则饱和而不崩溃，同时对齐 `Int32.stride` 倍数可在必要时由内核安全消费）。
  - `boundedPIDCount(written: Int32, capacity: Int) -> Int`：返回 `max(0, min(Int(written), capacity))`。
- 在 `ProcessProvider.sample(previous:)` 中使用上述辅助函数分配缓冲区、传递字节长度、并按有界数量遍历。

### 2.2 根因二：Apple Silicon Mach 绝对时间 ticks 未换算为纳秒

在 `<sys/proc_info.h>` 中，`proc_taskinfo.pti_total_user` 与 `pti_total_system` 的单位是 **Mach 绝对时间 ticks**，而不是纳秒：
- 在 Intel Mac 上 `mach_timebase_info` 通常为 `numer = 1, denom = 1`（1 tick = 1 ns），因此直接当作纳秒不会暴露问题；
- 在 Apple Silicon（ARM64）上，系统计数器频率为 24 MHz，`mach_timebase_info` 返回 `numer = 125, denom = 3`（即 `1 tick ≈ 41.6667 ns`）。

当前 `ProcessProvider.sample(previous:)` 直接将 `UInt64(taskInfo.pti_total_user &+ taskInfo.pti_total_system)` 写入 `RawProcess.cpuTimeNs`，而 `ProcessProvider.cpuUsage(...)` 的分母是纳秒级容量 `elapsed * 1_000_000_000 * Double(cores)`。这导致所有进程的 CPU 占用率被低估 **41.67 倍**（实测占用 100% 单核的进程在 8 核机器上仅显示约 0.3% 而非 12.5%）。

### 2.3 溢出安全换算算法与整机 `0%–100%` 口径保持

**Mach 时间基缓存与纯函数换算**：
- 在 `ProcessProvider` 缓存静态不可变时间基：
  ```swift
  private static let machTimebase: mach_timebase_info_data_t = {
      var info = mach_timebase_info_data_t()
      guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom > 0 else {
          return mach_timebase_info_data_t(numer: 1, denom: 1)
      }
      return info
  }()
  ```
- 提供纯函数 `static func machTicksToNanoseconds(_ ticks: UInt64, numer: UInt32, denom: UInt32) -> UInt64`：
  1. 若 `denom == 0`，返回 `0`（避免除零异常）。
  2. 若 `numer == denom`，直接返回 `ticks`（1:1 快路径，无乘法风险）。
  3. 对一般情况采用 **商余拆分** 避免 `ticks * numer` 在接近 `UInt64.max` 时溢出：
     - `let d = UInt64(denom)`, `let n = UInt64(numer)`
     - `let quotient = ticks / d`, `let remainder = ticks % d`
     - `let (highPart, mulOverflow) = quotient.multipliedReportingOverflow(by: n)`；若 `mulOverflow` 为 `true`，饱和返回 `.max`
     - `let lowPart = (remainder * n) / d`（由于 `remainder < d <= UInt32.max` 且 `n <= UInt32.max`，`remainder * n <= (2^32 - 1)^2 < UInt64.max`，绝不溢出）
     - `let (total, addOverflow) = highPart.addingReportingOverflow(lowPart)`；若 `addOverflow` 为 `true`，饱和返回 `.max`
     - 返回 `total`
- 在 `ProcessProvider.sample(previous:)` 中，先计算 `rawTicks = UInt64(taskInfo.pti_total_user &+ taskInfo.pti_total_system)`，再通过 `machTicksToNanoseconds(rawTicks, numer: timebase.numer, denom: timebase.denom)` 转为真实纳秒后存入 `RawProcess.cpuTimeNs` 与 `cpuTimes`。

**口径与阈值保持不变**：
- `CPUProvider.sample`、`ProcessProvider.cpuUsage`、`ProcessRowFormatter`、`ProcessContributionTracker` 与 `ProcessRemediationSuggestionPolicy`（`minimumCPUContribution = 0.05`）均统一采用整机 `0.0...1.0`（即 `0%–100%`）口径。
- 上游 `cpuTimeNs` 恢复真实纳秒后，下游所有分母、排序及 `0.05`（整机 5%）阈值无需任何改动即可恢复精确。

### 2.4 R1.1 升级：`/bin/ps` + `libproc` 混合采样（覆盖全用户与短生命周期进程）

在完成 R1 的 `proc_listallpids` 与 Mach ticks 修复后，纯无特权 `libproc` 仍存在两项系统级可见性局限：
1. **非当前用户进程不可见**：非 root 进程调用 `proc_pidinfo(pid, PROC_PIDTASKINFO, ...)` 只能读取当前用户进程，遇到 `root` / `_windowserver` / 其他 UID 守护进程会直接返回失败而被跳过；
2. **短生命周期进程漏报**：纯差值法要求同一进程存活跨越两个采样周期（默认 2 秒），在编译/脚本风暴（高 Load）场景下大量短命子进程首帧无基线、下帧已退出，无法进入榜单。

**混合架构设计（零新增开关、零授权弹窗）**：
- **主数据源 `/bin/ps`**：在面板打开期间按需执行 `/bin/ps -Axo pid=,pcpu=,rss=,comm=`（显式注入 `LC_ALL=C` 防止非英文 locale 小数点格式差异，且不加 `-c` 以保留完整可执行文件名），利用 macOS 系统自带 `setuid root` 权限一次性获取全用户进程及内核 `TH_USAGE_SCALE` 衰减 `%CPU` 与 RSS；
- **统一整机 `0%–100%` 口径**：通过 `ProcessProvider.normalizedCPUUsage(psPercent:cores:)` 将 `pcpu` 归一化为 `clamp((pcpu / 100) / logicalCores, 0, 1)`，与顶部总 CPU 与 `0.05` 处置建议阈值保持完全一致；
- **`libproc` 融合与安全红线**：与 `sampleLibproc(previous:)` 按 PID 合并——当前用户进程沿用精确 `ProcessIdentity`、`ProcessKernelIdentity` 与字节级 `pti_resident_size`；读不到 `PROC_PIDTBSDINFO` 的系统/内核进程保持 `identity = nil` 且 `actionIdentity = nil`，天然只读展示，禁止触发退出或强退；
- **超时与自动降级**：管道先排空 stdout 再 `waitUntilExit()`，配合 2 秒超时看门狗（基于 `OSAllocatedUnfairLock` + PID 级 `SIGTERM`，确保 `kill` 绝不发生在 `waitUntilExit()` 之后）；若 `/bin/ps` 启动失败、超时或输出异常，记录 `Log.sampling.warning` 并无感降级回纯 `libproc` 差值采样（每轮持续更新 `libproc` `cpuTimes` 基线以确保热切换）。

---

## 3. R2：本地数据持久化审计与修复方案

### 3.1 Hosted XCTest 污染 `UserDefaults.standard` 根因链路

通过全仓持久化审计，确认“选择 Codex/Gemini 后重部署回退为 Claude”的直接根因并非 `Settings` 解码逻辑失效，而是 **Hosted XCTest 直接运行在真实宿主进程 `com.swnb.LynxBar` 中并篡改了用户 `UserDefaults.standard`**：

1. **Test Host 共享真实偏好域**：`project.yml` / `LynxBar.xcodeproj` 中 `LynxBarTests` 配置了 `TEST_HOST = "$(BUILT_PRODUCTS_DIR)/LynxBar.app/Contents/MacOS/LynxBar"`，宿主 Bundle ID 与正式发布的 `/Applications/LynxBar.app` 完全相同（`com.swnb.LynxBar`）。
2. **`Settings.shared` 直接绑定 `.standard`**：测试宿主拉起 `AppDelegate` 时，`Settings.shared` 初始化为 `Settings(defaults: .standard)`，即直接读写 `~/Library/Preferences/com.swnb.LynxBar.plist`。
3. **`OverviewLayoutGeometryTests` 的破坏性状态切换**：
   - `testDashboardAndOverviewHostingGeometryFit420x600WithoutOverflow()` 仅快照并恢复聚合属性 `aiUsageEnabled`、`aiQuotaDisplayStyle`、`aiUsageSectionVisible`，**未快照 `claudeUsageEnabled`、`codexUsageEnabled`、`antigravityUsageEnabled`**。
   - 测试循环执行 `for aiEnabled in [false, true] { Settings.shared.aiUsageEnabled = aiEnabled ... }`：
     - 当写入 `false` 时，`Settings.enqueueAIUsageSync(.fromAggregate(false))` 将 `claudeUsageEnabled`、`codexUsageEnabled`、`antigravityUsageEnabled` 全部清空为 `false` 并落盘；
     - 当写入 `true` 时，`enqueueAIUsageSync(.fromAggregate(true))` 见 `anyAIUsageEnabled == false`，自动将 `claudeUsageEnabled` 置为 `true` 并落盘；
     - `defer` 恢复原 `aiUsageEnabled = true` 时，由于 `anyAIUsageEnabled` 已为 `true`，不再恢复原本的 `codexUsageEnabled` 或 `antigravityUsageEnabled`。
   - 于是每次在重部署前运行 `xcodebuild test`，都会将用户的 Codex / Antigravity 偏好永久覆盖为 Claude。
4. **连带污染点**：
   - `AppDelegate.applicationDidFinishLaunching(_:)` 第 211 行 `settings.launchAtLogin = LaunchAtLogin.isEnabled` 位于 `if !Self.isRunningUnderXCTest` 之外；由于测试宿主位于 `DerivedData` 而非 `/Applications/LynxBar.app`，`SMAppService.mainApp` 在测试期间返回非 `.enabled`，每次跑测试还会把用户的 `general.launchAtLogin` 改写为 `false`。
   - `MenuBarStatusPresenterTests` 第 192–198 行直接读写 `UserDefaults.standard` 的 `"network.publicIP.cache"`；`AIUsageMultiProviderUITests`、`AIUsageTier5AdversarialTests`、`AIUsageE2ETier1Tests` 也存在直接读写 `Settings.shared` 的路径（一旦测试中断同样会污染宿主默认值）。

### 3.2 `Settings` 测试隔离、数值校验与 `@Published` 去重入改造

1. **XCTest 默认存储隔离（`Settings.makeDefaultStore()`）**：
   - 将 `Settings.defaults` 公开为 `let defaults: UserDefaults`（internal 访问级别，供 `NetworkViewModel` 与测试核验）。
   - 新增 `static func makeDefaultStore() -> UserDefaults`：当 `AppDelegate.isRunningUnderXCTest == true` 时，返回按进程 PID 隔离且在首次创建时执行 `removePersistentDomain(forName:)` 清空的专用 `UserDefaults(suiteName: "com.swnb.LynxBar.xctest.\(ProcessInfo.processInfo.processIdentifier)")`；在正常应用运行时返回 `.standard`。
   - `Settings.init(defaults: UserDefaults = Settings.makeDefaultStore())` 使用该默认存储，从而确保 `Settings.shared` 在 `xcodebuild test` 期间彻底与真实用户的 `com.swnb.LynxBar.plist` 隔离。
2. **`AppDelegate` 测试宿主防护**：
   - 将 `settings.launchAtLogin = LaunchAtLogin.isEnabled` 移入 `if !Self.isRunningUnderXCTest` 分支内（同时仅在非测试宿主同步 `SMAppService` 状态）。
   - 修复 `OverviewLayoutGeometryTests`：完整快照并恢复所有分服务商开关（`claudeUsageEnabled`、`codexUsageEnabled`、`antigravityUsageEnabled`、`aiQuotaDisplayStyle`、`aiUsageSectionVisible`）或直接使用隔离 `Settings` 实例。
3. **无重入、无双发射的规范化属性包装器（`@NormalizedPublished`）**：
   - 现有 `Settings.menuBarSlots` 在 `didSet` 内重新赋值 `menuBarSlots = validated`，会触发 `@Published` 连续发射两次（先发非法数组，再发规范化数组）并写两次 `UserDefaults`。
   - 现有 `updateInterval` 与 `processTopN` 缺少加载和写入时的合法范围校验（异常 `<= 0` 的 `updateInterval` 会导致 `ProcessViewModel` 死循环零延迟轮询；异常 `processTopN` 会导致 `prefix(topN)` 异常或返回 0 行）。
   - 引入内部 `@MainActor @propertyWrapper final class NormalizedPublished<Value: Equatable>`：
     - 通过 `static subscript(_enclosingInstance:wrapped:storage:)` 在写入 `storage` 与调用 `objectWillChange.send()` / `CurrentValueSubject.send(...)` **之前** 先执行 `normalize(newValue)`，随后一次性提交 `UserDefaults` 写入。
     - 彻底消除 `didSet` 重入赋值、`@Published` 双重发射和重复写盘。
   - 规则落地：
     - `updateInterval`：加载与写入均通过 `SamplingPolicy.liveInterval(_:)` 校验（仅允许 `[1, 2, 5, 10]`，无效回落 `2.0`）；同步将 `ProcessViewModel.swift` 睡眠等待与 `MenuBarStatusPresenter.swift` 订阅缓存周期统一为 `SamplingPolicy.liveInterval(...)`。
     - `processTopN`：加载与写入均钳位至 `5...20`（`min(20, max(5, value))`）。
     - `menuBarSlots`：加载与写入均通过 `MenuBarStatusSlot.validated(_:)` 规范化（去重、限制最多 3 项）。
4. **`aiUsageEnabled` 兼容语义边界**：
   - 保留 `aiUsageEnabled` 的双向同步逻辑以兼容现有 `SettingsAIUsageTests`（含重入 Combine 熔断测试），明确文档约束：**任何 UI、测试或调用方在需要恢复多服务商状态时，不得只快照/恢复 `aiUsageEnabled`，必须使用隔离 `Settings(defaults:)` 或完整保存/恢复三个 per-provider 开关**。

### 3.3 `NetworkViewModel` 公网 IP 缓存隔离与退出/关闭清理

- **依赖注入 `UserDefaults` 与查询注入**：`NetworkViewModel.init` 新增 `defaults: UserDefaults? = nil`（默认解析为 `settings.defaults`）与可注入 `publicIPFetcher`（默认调用 `NetworkProvider.fetchPublicIP()`），彻底移除内部对 `UserDefaults.standard` 的硬编码调用（`MenuBarStatusPresenterTests` 同步移除对 `UserDefaults.standard` 的临时篡改）。
- **隐私门控、即时重开与防乱序提交**：
  1. 初始化时仅当 `settings.showPublicIP == true` 才读取 `"network.publicIP.cache"`；当 `settings.showPublicIP == false` 时不加载缓存并清理残留的 `"network.publicIP.cache"` 键值。
  2. 监听 `settings.$showPublicIP` 变更：当 `showPublicIP` 变为 `false` 时立即调用 `clearPublicIPCache()` 清除 `defaults` 中的 `"network.publicIP.cache"`、将 `snapshot.publicIP = nil` 与 `snapshot.publicIPIsCached = false`，同时将 `lastPublicIPFetch` 重置为 `.distantPast` 并递增单调代次计数器 `publicIPFetchGeneration`，确保用户关闭后在 600 秒冷却窗内重新开启时可立即发起新一轮公网 IP 查询。
  3. 在异步 `publicIPFetcher()` 启动前捕获当前 `publicIPFetchGeneration`，返回后在主线程校验 `self.settings.showPublicIP && self.publicIPFetchGeneration == generation`，防止用户在请求在途期间快速切换 `true -> false -> true` 后旧请求的过期响应覆盖或污染新状态。

### 3.4 `MetricHistoryStore` 瞬态读错防护与 `AppDelegate` 并发退出 Flush

- **`MetricHistoryStore.load()` 瞬态读错加固**：
  - 原实现在读取 `Data(contentsOf: fileURL)` 之前即设置 `isLoaded = true`。若文件因瞬态非 `ENOENT` 错误（如权限受限或临时 I/O 失败）读取失败，`archive` 保持空且 `isLoaded` 变为 `true`，不仅后续无法重试 `load()`，而且在记录新样本并 `flush()` 后会用空归档覆盖原有历史文件。
  - 修复：引入 `hasTransientReadFailure` 标记；仅当读取并解码完成（含损坏文件备份恢复）或确认为首次启动 `ENOENT`（含旧版 `history-v2.json` 迁移分支完成）后才置 `isLoaded = true` 且清零 `hasTransientReadFailure`。若遇到非 `ENOENT` 读取错误，保持 `isLoaded = false` 并置 `hasTransientReadFailure = true`，在下次成功 `load()` 前阻止 `persistIfNeeded()` 覆写磁盘文件。
  - **旧版迁移重试保护**：在 `migrateLegacyArchiveIfPresent(besideNewFile:)` 中，若前一次 `load()` 因 `history-v2.json` 瞬态读错留下了 `hasTransientReadFailure = true`，在重试成功解码旧归档后、调用 `try persistIfNeeded()` 之前先将 `hasTransientReadFailure` 清零，确保 `history-v3.plist` 真正落盘；若 `persistIfNeeded()` 抛出写盘错误，立即恢复 `hasTransientReadFailure = true` 并直接返回 `false`，严禁在 `history-v3.plist` 未实际落盘时将 `history-v2.json` 重命名为 `.migrated`。
- **`AppDelegate.flushHistoryThenReply` 并发退出**：
  - 在 `SamplingPolicy.terminationFlushTimeout`（3 秒）竞态任务组内，将 `CodexBarUsageProvider.shutdownPersistentSessions()` 与 `MetricHistoryStore.shared.flush()` 从串行改为并发执行（`async let`），避免 CLI 会话关闭耗时拖延或饿死历史数据落盘。

### 3.5 本地状态持久化全量审计矩阵

| 本地状态 | 定义位置 | 存储介质 | 期望生命周期 | 审计发现与处置 |
| --- | --- | --- | --- | --- |
| AI 分服务商开关（`claude/codex/antigravityUsageEnabled`） | `Settings.swift` | `UserDefaults`（`aiUsage.*.enabled`） | **持久化** | 被 Hosted XCTest 污染覆盖 -> 隔离测试 `UserDefaults` + 完整快照恢复 |
| AI 聚合旧开关（`aiUsageEnabled`） | `Settings.swift` | `UserDefaults`（`aiUsage.enabled`） | **持久化/同步兼容** | 保留兼容同步；禁止仅靠其恢复分服务商偏好 |
| AI 显示口径与 Tab 可见性（`aiQuotaDisplayStyle`, `aiUsageSectionVisible`） | `Settings.swift` | `UserDefaults` | **持久化** | 随测试隔离消除跨运行污染 |
| 菜单栏模式与槽位（`menuBarDisplayMode`, `menuBarSlots`） | `Settings.swift` | `UserDefaults` | **持久化** | 修复 `menuBarSlots` 重入 `didSet` 双次发射 |
| 实时刷新频率（`updateInterval`） | `Settings.swift` | `UserDefaults` | **持久化** | 补充加载/写入 `SamplingPolicy.liveInterval` 校验；统一消费侧读取 |
| 进程展示行数（`processTopN`） | `Settings.swift` | `UserDefaults` | **持久化** | 补充加载/写入 `5...20` 钳位校验 |
| 隐私与外观（`showPublicIP`, `standardBLEBatteryEnabled`, `appearanceMode`） | `Settings.swift` | `UserDefaults` | **持久化** | 关闭 `showPublicIP` 时联动清理缓存键 |
| 开机启动（`launchAtLogin`） | `Settings.swift` / `AppDelegate.swift` | `UserDefaults` + `SMAppService` | **持久化** | 仅在 `!isRunningUnderXCTest` 时与系统 `SMAppService` 同步 |
| 公网 IP 缓存（`network.publicIP.cache`） | `NetworkViewModel.swift` | `UserDefaults` | **条件持久化** | 改用注入 `defaults`；关闭 `showPublicIP` 时禁止读取并清除 |
| 历史归档（15s/1m/5m/30m + 网络流量） | `MetricHistory.swift` | `~/Library/Application Support/LynxBar/history-v3.plist` | **持久化** | 修复瞬态读错过早置 `isLoaded = true`；退出改为并发 flush |
| 实时 1m 内存缓冲与视图临时状态（选定图表范围、排序、展开态、AI 配额快照、磁盘清理扫描列表） | 各 `*ViewModel` / `*View` / `SessionActionLedger` | 内存 | **临时态（不持久化）** | 保持不落盘（符合诚实 warm-up 与隐私/安全边界） |
| AI CLI 外部凭据（Keychain `"Claude Code-credentials"`、`~/.claude/.credentials.json`、`~/.codex/auth.json`） | `ClaudeCredentialReader` / `CodexCredentialReader` | 外部只读 | **严禁写入** | 保持严格只读 |

### 3.6 Ad-hoc 本地签名（CDHash 轮换）对各类本地状态的影响边界

当前本地构建使用 ad-hoc 签名（`CODE_SIGN_IDENTITY = "-"`，`TeamIdentifier = not set`），每次重编替换 `/Applications/LynxBar.app` 都会改变可执行文件 CDHash：
- **不受 CDHash 轮换影响**：`UserDefaults`（`~/Library/Preferences/com.swnb.LynxBar.plist`）与 `~/Library/Application Support/LynxBar/history-v3.plist` 仅绑定非沙盒 Bundle ID `com.swnb.LynxBar`，重部署后**天然保留**。
- **受 CDHash 轮换影响**：macOS 系统级信任链（`"Claude Code-credentials"` Keychain ACL、`SMAppService.mainApp` 登录项、蓝牙 TCC 授权）会校验签名/CDHash。因此重新部署 ad-hoc 版本后，首次读取 Claude Keychain 或检查登录项可能需用户重新确认；生产分发应使用固定 Developer ID 证书。

---

## 4. 回归测试策略与验收标准

1. **R1 单元测试（`Tests/LynxBarTests/ProcessSamplingTests.swift`）**：
   - 验证 `pidBufferCapacity(estimatedCount:)` 的 `+ 64` 余量及非正数边界；
   - 验证 `pidBufferByteSize(slotCount:)` 按 `MemoryLayout<Int32>.stride` 计算字节长度及 `Int32.max` 饱和保护；
   - 验证 `boundedPIDCount(written:capacity:)` 在正常、溢出截断与负值下的 `min(Int(written), capacity)` 边界；
   - 验证 `machTicksToNanoseconds(_:numer:denom:)` 覆盖 `denom == 0`、`numer == denom`、Apple Silicon `125/3` 比例、`UInt64.max` 防溢出饱和至 `.max`，以及一次真实采样中的 `ProcessProvider.sample(previous:)` 自身 PID 存在性。
2. **R2 单元测试（`SettingsAIUsageTests.swift`、`SettingsPrivacyAndAppearanceTests.swift`、`NetworkViewModelTests.swift`、`MetricHistoryPersistenceTests.swift`、`OverviewLayoutGeometryTests.swift`、`MenuBarStatusPresenterTests.swift`）**：
   - 验证 XCTest 环境下 `Settings.shared.defaults !== UserDefaults.standard`，且执行 `OverviewLayoutGeometryTests` / `Settings.shared` 变更后不污染 `UserDefaults.standard`；
   - 验证仅启用 Codex 或仅启用 Antigravity（Gemini）在多次 `Settings(defaults:)` 重载后不回退 Claude；
   - 验证 `updateInterval` 非法值回落 `2.0`、`processTopN` 越界值钳位至 `5...20`，且 `updateInterval` / `processTopN` / `menuBarSlots` 在规范化赋值时 `@Published` / Combine 仅发射一次且只写入一次 `UserDefaults`；
   - 验证 `NetworkViewModel` 使用注入 `UserDefaults`、关闭 `showPublicIP` 时不加载缓存、由开转关时清除内存与持久化缓存、关闭后立即重开可绕过 600 秒冷却并立刻刷新公网 IP，且 `true -> false -> true` 快速切换下关闭前的在途过期响应不会提交；
   - 验证 `MetricHistoryStore.load()` 遭遇不可读权限（非 `ENOENT`）时不置 `isLoaded = true`、不覆写磁盘原文件，恢复权限后可成功重载原数据；并验证 `history-v2.json` 遭遇瞬态读错后重试 `load()` 时能正确落盘 `history-v3.plist` 并完成 `.migrated` 重命名。
3. **全量验证与部署门禁**：
   - 保留全部 10 个既有未提交电池/充电 UI 改动文件；
   - 通过 `xcodebuild test` 全量单测与零编译警告检查；
   - 执行 `xcodebuild -configuration Release` 构建并校验 `com.swnb.LynxBar` 偏好域未受测试污染；
   - 替换 `/Applications/LynxBar.app`、验证 `codesign --verify --deep --strict` 并重启运行。

---

## 5. 实施顺序与风险控制

1. **文档先行**：完成本技术方案并更新 `v2-architecture-design.md` 与 `getting-started.md`。
2. **实施 R1**：修改 `ProcessProvider.swift` 并补充 `ProcessSamplingTests.swift`。
3. **实施 R2**：依次修改 `Settings.swift`、`AppDelegate.swift`、`ProcessViewModel.swift`、`MenuBarStatusPresenter.swift`（谨慎保留未提交电池改动）、`NetworkViewModel.swift`、`MetricHistory.swift` 及相关测试文件。
4. **全量验证与部署**：运行 `xcodebuild` Debug 测试与 Release 构建，验证 `com.swnb.LynxBar` 域未被污染，部署并启动 `/Applications/LynxBar.app`。

---

## 6. P0 演进：CPU 双分布归因与有界分桶持久化

在 R1/R2 基础上，CPU 页面升级为**双分布归因模型**，同时回答「最近一段时间哪个应用是 CPU 大头」与「此刻瞬间谁在吃 CPU」：

1. **应用级稳定归因（`Kit/CPUAttribution.swift`）**：
   - 将进程优先归一化到 `.app` 包边界（提取最外层 `.app` 并合并 Helper / Renderer / GPU / XPC 子进程）；对非 `.app` 的命令行工具按规范化可执行路径归因，对系统守护进程归入 `systemDaemon` 类别。
   - 提供纯函数聚合、窗口覆盖度判定（`.collecting` / `.partial` / `.complete`）与可读累计 CPU 时间格式化（`Formatters.cpuTime`）。
2. **两层有界持久化分桶（`Kit/MetricHistory.swift`）**：
   - 沿用 `history-v3.plist`（`schemaVersion = 2`，向后兼容旧档可选字段）：内存保留 5 分钟实时归因增量（服务 `1m`），落盘维护 `1m` 桶（保留 1 小时，服务 `1h`）与 `5m` 桶（保留 24 小时，服务 `5h` / `1d`）。
   - 每桶按累计 `cpuTimeNs` 仅保留 Top 16 应用明细，长尾归入 `otherCPUTimeNs`，兼顾总消耗占比分母准确性与体积有界。
3. **双速后台归因采样（`Providers/ProcessProvider.swift`、`Modules/Process/ProcessViewModel.swift`）**：
   - `ProcessViewModel` 实现 `DualRateDemandModule` 与 `ScheduledWakeRefreshable`，接入 `ScheduledRefreshModule.cpuAttribution`（默认 `30s`，可选 `Off / 30s / 1m / 5m`）。
   - 后台 `.scheduled` 档位空闲时（整机 CPU < 35%）仅调用无特权 `libproc`（跳过 `/bin/ps` 与图标解析）；当整机 CPU ≥ 35% 时按同一后台周期补充 `/bin/ps` 以归因跨用户与系统高负载进程；同时通过 `lastAttributionSampledAt` / `lastAttributionStepInterval` 独立时钟与休眠跨度门限防止唤醒长间隔污染桶。
4. **P/E 核心拓扑与双分布 UI（`Providers/CPUProvider.swift`、`Modules/CPU/CPUPanelView.swift`、`Modules/CPU/CPUAppAttributionSheet.swift`）**：
   - 启动时缓存 `sysctlbyname(hw.perflevel*)` 与 `IODeviceTree:/cpus` 逐核 `cluster-type` 交叉校验结果；仅完全一致时启用 P-Core / E-Core 分组核心视图，否则诚实回退统一网格。
   - `CPUPanelView` 顶部 `RangePicker(1m / 1h / 5h / 1d)` 同步驱动系统趋势图与 `Recent` 近期大头应用榜；`Live` 视图支持 `Apps / PIDs` 切换；点击近期大头行打开 `CPUAppAttributionSheet` 查看窗口均值、累计 CPU 时间、占比、观测覆盖时长与活跃子进程并安全衔接 `ProcessRemediationSheet`。

---

## 7. P1 演进：进程执行上下文（工作目录与启动参数）与全详情弹窗统一

针对开发场景下多工作区并行编译（如多个仓库同时运行 `rustc`、`clang`、`swift-frontend`、`node` 或 `python3`）难以区分进程归属工程与具体参数的问题，在 P0 基础上完成进程执行上下文扩展与全部 6 个进程详情弹窗的体验闭环：

1. **按需执行上下文采集与 `envp` 硬隔离边界（`Providers/ProcessExecutionContext.swift`）**：
   - 工作目录通过 `proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, ...)` 读取 `pvi_cdir.vip_path`；对 GUI 应用（`.application`）自动过滤无信息量的 `launchd` 根目录 `"/"`，对命令行工具保留真实路径并在展示层将用户主目录缩写为 `~`。
   - 启动命令与参数通过 `sysctl([CTL_KERN, KERN_PROCARGS2, pid])` 按需单次读取（缓冲区上限 `1 MB`，默认最多解析 `256` 个参数、`16 KiB` UTF-8 字节，超限在完整 UTF-8 标量边界安全截断）。
   - **安全红线**：`parseProcArgs2Buffer` 读取头部 `Int32 argc` 与 `exec_path` 后，一旦扫描满 `argc` 个参数立即终止，**绝不读取或解码 `argv[argc - 1]` 末尾 `\0` 之后的 `envp` 环境变量区域**，从源头防止 API Key / Token 进入内存字符串或剪贴板。
   - **双重 TOCTOU 身份复验**：`ProcessExecutionContextInspector.inspect(pid:expectedIdentity:)` 在读取 `cwd` 与 `KERN_PROCARGS2` 前后各执行一次 `PROC_PIDTBSDINFO` 校验 `(pid, pbi_start_tvsec)`，发生 PID 复用或身份漂移时直接丢弃结果返回 `nil`。
   - **双口径输出**：界面摘要过滤 `-psn_0_*` 伪参数并对独立路径、`--key=/Users/...`、`-L/Users/...` 自动做 `~` 主目录折叠；「复制完整命令」（`Copy full command`）输出保留真实绝对路径的 POSIX 单引号安全转义命令，粘贴至终端可直接复现。
2. **短生命周期 CLI 工具的纯内存工程目录台账（`CommandLineDirectoryLedger`）**：
   - `rustc` 等短生命周期编译子进程往往在用户点开「近期大头」详情前即已退出。`ProcessViewModel` 在每帧有效归因周期内，仅针对 `deltaNs > 0` 且归因类别为 `.commandLine` 的当前用户进程，通过有界缓存（512 条，随存活身份自动驱逐）记录 `(AppAttributionKey, standardizedCwd, deltaNs, pid)` 至纯内存值类型状态机 `CommandLineDirectoryLedger`（最多 64 个工具 × 每个工具 Top 8 目录）。
   - **严格隐私边界**：`CommandLineDirectoryLedger` 仅驻留内存，随用户在设置中点击「清空历史」（`ProcessViewModel.clearHistoryState()`）或退出应用立即销毁，`history-v3.plist` 不落盘任何主机工作目录或命令行参数。
3. **补齐 `LiveAppCPUDetailSheet` 与 6 个详情弹窗统一复用（`Modules/Process/ProcessExecutionContextViews.swift`）**：
   - 修复 `CPU -> Live -> Apps` 点击应用聚合行时原本仅跳往单 PID `ProcessRemediationSheet` 的体验断层，新增 `LiveAppCPUDetailSheet` 完整展示应用级实时总 CPU、常驻内存与全部并发子进程明细。
   - `AppAttributionKey.displayIdentifier(bundlePath:)` 自动还原 `exec:/...` 命令行主键的真实文件系统路径并开放一键访达定位。
   - `CPUAppAttributionSheet`、`LiveAppCPUDetailSheet` 与 `MemoryAppDetailSheet` 统一接入 `ActiveProcessExecutionListView`（支持展开超过 8 个并发子进程，前 32 个子进程均预解析就地退出/强制终止目标）；`ProcessRemediationSheet`、`NetworkProcessDetailSheet` 与 `DiskProcessWriteTargetsSheet` 统一接入 `SingleProcessExecutionContextCard`（磁盘写入目标弹窗保持现有实时 `cwd` 卡片不重复渲染，补齐命令参数与可执行路径）。
