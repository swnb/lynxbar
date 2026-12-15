# LynxBar User Guide

> **Related**: [English README](../../README.md) · [简体中文 README](../../README.zh-CN.md) · [Security Policy](../../SECURITY.md)

This guide walks through **LynxBar**'s menu bar modes, monitoring tabs, Trash-safe disk cleanup, opt-in AI subscription quota setup (Claude, OpenAI Codex, and Antigravity), and privacy/appearance controls, including exact English and Simplified Chinese (`简体中文`) UI labels.

---

## 1. Menu Bar & `420×600` Panel Overview

LynxBar runs as a menu bar agent (`LSUIElement`) with no Dock icon.

- **Left-click** the menu bar item to open the `420×600` dashboard panel (restoring your last visible tab and sub-view choices within the session).
- **Keyboard shortcuts** (when the main panel is focused): press `Esc` to close the panel, `⌘,` to toggle **Settings**, or `⌘1`–`⌘8` to jump directly to visible bottom-bar tabs.
- **Right-click** the menu bar item for quick actions (`Settings…` / `设置…`, `Report Issue…` / `报告问题…`, `About LynxBar` / `关于 LynxBar`, `Quit LynxBar` / `退出 LynxBar`).
- **Header (`42pt`)**: Displays `LynxBar`, your Mac's name, live health badge (`Collecting` / `Live` / `Attention` / `Critical`), and the **Settings** gear button (`⚙`).
- **Bottom Navigation (`62pt`)**: Switch between `Overview` (`概览`), enabled hardware tabs, and `AI` (`AI` / `AI 额度`).

### Menu Bar Display Modes (`Settings` → `Menu bar` / `设置` → `菜单栏`)
Choose one of three **Display mode** (`显示模式`) options and inspect the live **Preview** (`预览`) strip right inside the card as you switch modes or edit slots:
- **Minimal** (`精简`): System health indicator only.
- **Focus** (`单项`): Displays 1 selected metric slot.
- **Compact** (`紧凑`): Displays up to 3 metric slots (defaults to `CPU`, `DSK`, `NET`).

### Available Menu Bar Metric Slots
| Short Label | English Name | 简体中文 | Notes |
| --- | --- | --- | --- |
| `CPU` | CPU | CPU | Total CPU usage |
| `MEM` | Memory | 内存 | Memory capacity / pressure summary |
| `DSK` | Disk usage | 磁盘占用 | Root volume (`/`) capacity usage |
| `NET` | Network ↓/↑ | 网络 ↓/↑ | Primary interface download/upload throughput |
| `GPU` | GPU | GPU | GPU utilization on supported hardware |
| `TMP` | System thermal state | 系统热状态 | Public `ProcessInfo.thermalState` status |
| `BAT` | Internal battery | 内置电池 | MacBook battery percentage with `⚡︎` charging indicator (`BAT ⚡︎78%`) and charge state in tooltip/VoiceOver |
| `ACC` | Accessory battery | 外设电量 | Connected macOS Bluetooth headphones/AirPods (shows lowest earbud level in bar, full parts in tooltip), HID/Magic peripherals, GameController, plus opt-in BLE & trusted USB/Wi-Fi iPhone/iPad |
| `AI` | AI Quota | AI 额度 | Most-constrained active AI quota (`AI 78%`), or `AI —` when off/unavailable/stale (`15m` TTL) |

---

## 2. System Monitoring Tabs

- **Overview (`概览`)**: Shows system health (`Healthy` / `Attention` / `Critical` / `Collecting`) synced across the menu bar dot, header badge, and Overview—covering CPU, Memory pressure, Disk space, internal SSD SMART health warnings, Network availability, Thermal state, discharging low Battery (`≤ 15%` / `≤ 5%`), and opt-in AI low quota (`≤ 10%`) or expired sign-in—alongside resource summary rows (including live compact Network throughput like `↓1.2M ↑84K` / `Idle` / `Unavailable` with full rates on hover), a 60-second primary trend (`CPU`, `Memory`, or `Network`), the top actionable `Attention` item, top 3 processes, and a compact **AI Quota** row with window tags (`5h` / `7d` / `CR` / `M`) and explicit stale/error indicators across 1–3 providers.
- **CPU**: Linked `1m / 1h / 5h / 1d` range selector driving both the total CPU trend and the **Recent** (`近期大头`) top apps list (window average %, cumulative CPU time, honest coverage status, and click-to-inspect `CPUAppAttributionSheet`), paired with a **Live** (`实时`) toggle (`Apps` / `PIDs` where clicking an app opens `LiveAppCPUDetailSheet` across all active subprocesses and clicking a PID opens `ProcessRemediationSheet`), an adaptive **Cores** (`核心负载`) card displaying Apple Silicon `P-Cores` / `E-Cores` side-by-side in one row when `≤ 12` cores fit cleanly (or multi-row wrapping grids for `> 12` cores or unverified topologies) with `P1–Pn` / `E1–En` labels and logical core indices in hover tooltips, compact load/uptime context, and an elevated thermal badge. Both CPU app detail sheets list each active process's **Working directory** (`工作目录`, abbreviated with `~`), **Command & arguments** (`命令与参数`) with **Copy full command** (`复制完整命令`, POSIX shell-escaped with full paths), and **Show all N processes** (`显示全部 N 个进程`) when more than 8 workers run concurrently. For short-lived command-line tools like `rustc` or `clang`, `CPUAppAttributionSheet` also retains **Recent working directories** (`近期工程目录`, **Observed in this session** / `本次会话观测`) purely in memory so you can still identify which project directory drove a recent build spike after the compiler exits.
- **Memory (`内存`)**: Event-driven macOS memory pressure (`Normal` / `Warning` / `Critical`) defaulting to the `1h` window, an always-visible 5-segment composition bar (`App / Wired / Compressed / Cached / Free`), a `Usage / Swap` (`用量 / Swap`) dual-mode trend chart backed by `.memorySwapUsed` history, `Swap used / total` and `Compressed (% of RAM)` context cards, and a pure memory-focused `Apps / PIDs` ranking (no CPU sort toggle) opening `MemoryAppDetailSheet` with app-level RAM share, expandable active subprocess lists showing each process's working directory and command-line arguments, inline copy/reveal icons (including **Copy full command** / `复制完整命令`), and direct Quit / Force Quit controls.
- **Disk (`磁盘`)**: Split into **Storage** (`空间`) and **Activity** (`读写活动`) sub-views in the header with strict per-tab demand isolation. Staying on **Storage** never runs live disk I/O polling or `libproc` per-process disk attribution. **Storage** shows root volume (`/`) usage with an APFS purgeable space hint (`Finder may show … available`), **Clean Space…** (`清理空间…`), **Analyze** (`分析`), and zero-TCC **Open Trash** (`打开废纸篓`), low-frequency capacity trends (`1h / 1d / 1w`) with a signed net used-space change badge (`+2.4 GB` / `−1.8 GB` / `0 B`), a native zero-root **Disk health** (`磁盘健康`) card powered by macOS IOKit NVMe/ATA SMART (estimated lifespan remaining, decimal SI total bytes written TBW, power-on hours, multi-drive switching, and expandable **SMART details** without ever reading drive serial numbers), and smart single-volume deduplication (on single-internal-volume Macs, the redundant bottom **Mounted volumes** card is hidden and **Reveal in Finder** moves cleanly into the primary capacity card header; attaching external or additional volumes automatically reveals the full **Mounted volumes** list with safe async **Eject**). **Activity** shows live Read/Write rates and IOPS, throughput history with in-window peaks (`Peak R … · W …`) and byte-conserving range totals backed by lightweight 1-minute background IOKit sampling (configurable under **Settings → Monitoring → Disk activity history**), an `All / Read / Write` sortable current-user process table opening `DiskProcessWriteTargetsSheet` (with working directory, **Command & arguments** / `命令与参数`, **Executable path** / `可执行路径`, open writable files, inline copy, and direct Quit / Force Quit controls), and physical disk activity.
- **Network (`网络`)**: Default-route primary physical interface with real interface-type detection (`Wi-Fi`, `Ethernet`, `USB`, `Bridge`, `VPN`), live download/upload charts with in-window peak rates (`Peak ↓ … · ↑ …`), `All / Down / Up` sortable on-demand per-process attribution (`nettop`) with session cumulative totals and in-app `NetworkProcessDetailSheet` (**Working directory** / `工作目录`, **Command & arguments** / `命令与参数` with **Copy full command** / `复制完整命令`, verified **Executable path** / `可执行路径`, inline copy/reveal icons, and direct Quit / Force Quit controls), active `VPN` tunnel badge, copyable `Private IP`, `IPv6` (when assigned), `MAC`, and opt-in `Public IP`.
- **GPU**: Linked `1m / 1h / 5h / 1d` utilization history (`.gpuUsage`) with in-window peak readout, Apple Silicon core count, real in-use/allocated GPU memory progress bar against recommended working set, Renderer/Tiler pipeline breakdown, full multi-device Metal list, and thermal context.
- **Battery (`电池`)**: Real-time charge/discharge & system wattage plus AC adapter rating, `1h / 5h / 1d` charge trend (`.batteryLevel`) with net window delta badge populated automatically via zero-polling macOS power-source notifications, maximum capacity percentage and cycle count with a shortcut to macOS **Battery Settings**, **Top energy consumers** (`近期高耗能应用`) linked directly to CPU inspection, expandable hardware diagnostics, and `Accessory batteries` (`外设电量`) with a Settings shortcut when empty.

- **Inline `?` Metric Explanations**: Across all detail tabs (CPU, Memory, Disk, Network, GPU, Battery, and AI Quota — while keeping `Overview` uncluttered), hover over or click any compact `?` badge beside technical terms (such as Load average, P/E-Cores, Memory pressure, Swap, Compressed, Wired, Purgeable space, SSD lifespan & SMART health, IOPS, VPN, Renderer/Tiler, or AI burn-rate pace) to read a concise bilingual **What it is** (`含义`) and **Why it matters** (`有什么用`) popover.

To hide unused tabs from the bottom bar without stopping Overview health checks or menu bar slots, toggle them under **Settings → Visible destinations** (`设置` → `可见目的地`). Navigating into a hidden tab from Overview automatically displays a compact `< Overview` (`已在底栏隐藏`) return bar at the top.

---

## 3. Trash-Safe Disk Cleanup (`Free Up Space Safely` / `安全释放空间`)

Open the **Disk** (`磁盘`) tab and click **Clean Space…** (`清理空间…`) or **Analyze** (`分析`) to launch the compact `760 × 520` four-mode cleanup window:

1. **Clean (`清理`)**: Runs an automatic read-only dry-run across collapsible groups (**Developer caches** / `开发者缓存`, **App & browser caches** / `应用与浏览器缓存`, **Local AI models** / `本地 AI 模型`, and **Trash & snapshots** / `废纸篓与本地快照`).
   - Nothing is pre-selected by default. **Select safe** (`全选安全项`) only selects rebuildable caches; **Review** (`需核对`) and **Caution** (`审慎`) items (Docker caches, Xcode Archives, iOS DeviceSupport, Ollama/HuggingFace models) always require explicit manual selection.
   - Cache directories move to macOS **Trash** (`FileManager.trashItem`) while preserving the parent folder shell. Managed developer tool commands (`brew cleanup -s`, `xcrun simctl delete unavailable`, `npm`/`pnpm`/`yarn`/`bun`, `docker builder prune -f`, `ollama rm`) show their exact fixed arguments in the confirmation sheet, execute directly without a shell, and stream ANSI-stripped live logs in place.
   - Click the shield icon on any row to add its path to the persistent **Whitelist** (`白名单`), permanently skipping it in future scans.
2. **Purge (`项目`)**: Register your code workspaces (`+ Add folder` / `添加目录`, remembered in Settings) to find rebuildable project artifacts (`node_modules`, `.next`, `.nuxt`, `dist`, `.turbo`, `target`, `.build`, `.venv`, `__pycache__`, `Pods`, `.dart_tool`, `build`).
   - Nested dependencies inside matched artifact directories are pruned immediately. Projects with source changes in the last 7 days are marked **Active (<7d)** (`近期活跃`) and excluded from **Select dormant** (`全选休眠项`). All purged artifacts move to Finder Trash.
3. **Analyze (`分析`)**: Powered by a native `getattrlistbulk(2)` physical-block scanner with `(st_dev, st_ino)` hardlink deduplication, same-volume boundary checks, and `SF_DATALESS` iCloud placeholder skipping (zero cloud downloads triggered).
   - Switch between **Tree** (`目录树`) and **Large files** (`大文件`). Use `↑`/`↓` to move focus, `→` or `Return` to drill in, `←` or `Delete` to go up, `Space` to open native macOS **Quick Look**, and `⌘R` to reveal in Finder. Protected system and credential paths (`~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.kube`, `~/.claude`, `~/.codex`, `~/.gemini`, Keychains, Mail, Messages, Photos, Safari) are automatically blocked by `ProtectedPathGuard`.
4. **Uninstall (`卸载`)**: Lists non-Apple third-party applications in `/Applications` and `~/Applications`, accurately matching `~/Library` leftovers (`Application Support`, `Caches`, `Containers`, `HTTPStorages`, `Preferences`, `Saved Application State`, `WebKit`, `Logs`) by exact `CFBundleIdentifier`. Running apps are guarded until you quit them, and all selected files move together to Finder Trash.
5. **Full Disk Access (Optional)**: Works without Full Disk Access; when macOS restricts protected caches, a dismissible banner offers a direct link (**Grant Access** / `前往授权`) to System Settings → Privacy & Security → Full Disk Access.

---

## 4. AI Subscription Quota (`AI Quota` / `AI 额度`)

AI subscription quota tracking for **Claude**, **OpenAI Codex**, and **Antigravity** (powered by `CodexBarCore` under the MIT license) is **off by default** and never reads credentials or makes network requests unless you explicitly enable each provider.

### Enabling & Local Non-Cookie Sources
1. Open the **AI** tab and toggle on the providers you want (**Claude**, **OpenAI Codex**, **Antigravity**), **or** go to **Settings → Privacy** (`设置` → `隐私`) to enable them individually.
2. Each provider uses non-cookie local sources via `CodexBarCore` (`cookieSource = .off`, never storing passwords or writing to local credential stores):
   - **Claude**: OAuth-only via macOS Keychain item `"Claude Code-credentials"` or `~/.claude/.credentials.json`. On first read, macOS may show a one-time Keychain read prompt.
   - **OpenAI Codex**: Reads `$CODEX_HOME/auth.json` (when `CODEX_HOME` is set) or `~/.codex/auth.json`.
   - **Antigravity**: Queries your local Antigravity desktop app, IDE, or `agy` CLI session (replacing the sunset consumer Gemini CLI).

### Reading Your Quotas, Burn-Rate Pace, Window Pinning & Display Style
- **Multi-Entry AI Tab**: Each enabled provider renders its own card with plan/account badges, per-provider refresh, rolling or model quota windows (`5-hour session`, `7-day weekly`, `Code Review`, `Gemini Models`, `Claude and GPT`, model-specific breakdowns), **Extra usage** (Claude), **Credits** (Codex), and reset countdowns colored by remaining headroom (green `> 30%`, amber `10%–30%`, red `≤ 10%`).
- **In-Memory Burn-Rate & Depletion Pace**: Once at least 2 minutes of quota growth (`≥ 1%`) is observed within a rolling cycle, LynxBar displays a compact pace hint below that window's bar—for example `~2h 15m left at 18%/h` (`约剩 2小时15分（18%/h）`) when the current pace would exhaust the quota before reset, `On track until reset · 8.5%/h` (`可撑至重置 · 8.5%/h`) when sustainable, or `Quota exhausted until reset` (`已耗尽，等待重置`). Trajectories reset automatically on cycle rollover and stay purely in memory.
- **Pin Representative Window**: When a provider reports multiple windows, click the pin icon (`Pin to Overview & Menu Bar` / `固定到概览与菜单栏`) beside any window to promote it as that provider's representative window in both **Overview** and the menu bar `AI` slot. Click again to unpin and return to the default primary window.
- **Compact `Overview` Row & `AI` Menu Bar Slot**:
  - In `Overview`, 1–3 enabled providers fit inside the fixed `36pt` summary row (`420×600` layout budget preserved), honoring each provider's pinned window when set.
  - In the menu bar `AI` slot, LynxBar displays the most-constrained fresh provider's representative window percentage (e.g., `AI 78%`) within the `132pt` Focus / `300pt` Compact width budgets, lists every active provider and percentage in the VoiceOver label/tooltip, and falls back to `AI —` when all enabled providers are off, errored without fresh data, or past the `15m` TTL.
- **Remaining vs. Used Percentage**: Switch directly in the AI panel footer (`Left` / `Used` / `剩余` / `已用`) or under **Settings → Privacy → Quota display** (`设置` → `隐私` → `额度显示口径` — **Remaining quota** / `剩余额度` vs. **Used quota** / `已用额度`).
- **Hiding the AI Tab**: Toggle **AI Quota** off under **Settings → Visible destinations** (`可见目的地`) if you prefer a hardware-only dashboard.

### Troubleshooting (`claude /login`, `codex login`, `agy login`, & Rate Limits)
- **Missing or expired credentials**: Run the corresponding CLI command in Terminal to sign in or refresh your local session (or launch Antigravity), then click **Retry** (`重试`) on that provider's card:
  - Claude: `claude /login`
  - OpenAI Codex: `codex login`
  - Antigravity: `agy login`
- **Keychain authorization denied (Claude)**: If you clicked Deny on the Keychain prompt and `~/.claude/.credentials.json` is absent, LynxBar stops automatic retries so macOS will not repeatedly prompt you. Re-authenticate via `claude /login` or click **Retry** after granting read access.
- **Rate limited (`429`)**: LynxBar retains the affected provider's last valid snapshot with a per-card status banner and backs off automatically without disturbing sibling providers.

> **Disclaimer**: AI quota monitoring uses `CodexBarCore` (with browser cookies disabled) to query non-public endpoints or local CLI/app sessions (`api.anthropic.com/api/oauth/usage`, `chatgpt.com/backend-api/wham/usage`, and local Antigravity / `agy` sessions). LynxBar is an independent project with no affiliation with Anthropic, OpenAI, or Google.

---

## 5. Privacy & Appearance Settings

Open **Settings** (`⚙` in the top-right header) to configure:
- **CPU top apps history (`CPU 近期大头历史`, under `Monitoring` / `监控`)**: Defaults to `30 sec` (`Off / 30 sec / 1 min / 5 min`). Aggregates app-level CPU time locally in bounded `1m` and `5m` buckets while the panel is closed; zero network access.
- **Disk activity history (`磁盘读写活动历史`, under `Monitoring` / `监控`)**: Defaults to `1 min` (`Off / 30 sec / 1 min / 5 min`). Reads lightweight physical-disk IOKit counters while closed (no per-process `libproc` attribution) to populate `1h / 5h / 1d` Read/Write totals across bounded 15-second buckets; resets baseline automatically across sleep gaps.
- **Appearance (`外观`, under `General` / `通用`)**: **System** (`跟随系统`, default), **Dark** (`深色`), or **Light** (`浅色`).
- **Show public IP (`显示公网 IP`, under `Privacy` / `隐私`)**: Off by default. While off, **Public IP refresh** under `Monitoring` is disabled with an inline hint. When enabled, queries `ipify`, `ifconfig.me`, or `icanhazip` over HTTPS on your chosen schedule.
- **Standard Bluetooth battery service (`标准蓝牙电量服务`, under `Accessory battery` / `外设电量`)**: Off by default. Retrieves connected and nearby standard BLE Battery Service (`180F` / `2A19`) peripherals only while accessory battery data has active demand.
- **iPhone & iPad battery (USB / Wi-Fi) (`iPhone 与 iPad 电量（USB / Wi-Fi）`, under `Accessory battery` / `外设电量`)**: Off by default. Soft-loads macOS's built-in `MobileDevice.framework` to query `com.apple.mobile.battery` for previously USB-trusted devices (and over local Wi-Fi when Finder's "Show this iPhone when on Wi-Fi" is enabled).
- **Launch at login (`开机启动`, under `General` / `通用`)**: Uses macOS `SMAppService`.
- **Reset Defaults… (`恢复默认…`, under `General` → `Preferences` / `通用` → `偏好设置`)**: Restores menu bar slots, sampling intervals, privacy switches, pinned AI windows, and appearance to defaults after confirmation without deleting your saved local history.
- **Application (`应用`)**: Displays the installed LynxBar version alongside direct **About LynxBar** (`关于 LynxBar`), **Quit LynxBar** (`退出 LynxBar`), and **Feedback → Report Issue…** (`问题反馈` → `报告问题…`) actions.
- **Report an Issue (`报告问题`)**: Accessible from **Settings → Application**, **About LynxBar**, or the menu bar right-click menu. Opens a standalone native form supporting **Bug Report** (`缺陷反馈`) and **Feature Request** (`功能建议`) that pre-fills LynxBar's official GitHub issue templates in your browser—with zero GitHub OAuth tokens required, an inspectable toggle for sanitized diagnostics (app version, macOS & architecture, slots, and cadence; zero usernames, host paths, IPs, or secrets), automatic clipboard fallback if the report exceeds safe URL length, offline **Copy Markdown** (`复制 Markdown`), and a direct link to private **Security Advisories**.
- **Bounded Local History (`历史`)**: Stores up to 1 week of aggregate buckets (plus bounded 24-hour CPU app attribution buckets) locally in `~/Library/Application Support/LynxBar/history-v3.plist` with zero cloud sync. The `History` card shows current archive size and bucket count alongside **Reveal in Finder** (`在访达中显示`), privacy-sanitized **Export JSON…** (`导出 JSON…`, stripping host paths and never including credentials or public IPs), and confirmation-gated **Clear History…** (`清空历史…`).
