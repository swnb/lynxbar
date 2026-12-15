# Changelog

All notable changes to **LynxBar** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.6] - 2026-12-15

### Fixed
- **Homebrew 7.0 `postflight_steps` Migration (`scripts/render-cask.py`)**:
  - Replaced the deprecated `postflight` + `system_command` stanza in unsigned Homebrew Casks with Homebrew 7.0's declarative `postflight_steps` (`run "/usr/bin/xattr", args: ["-cr", "{{appdir}}/LynxBar.app"]`), eliminating Homebrew Cask deprecation warnings during `brew update` and `brew upgrade`.
- **GitHub Actions Node.js 24 Upgrade & Security Policy Sync (`.github/workflows/`, `SECURITY.md`)**:
  - Upgraded `actions/checkout` to `v6` and `softprops/action-gh-release` to `v3` across `ci.yml` and `release.yml` to run natively on Node.js 24 without runner deprecation annotations.
  - Updated `SECURITY.md` for the `0.3.x` support baseline, `CodexBarCore` Antigravity non-cookie integration, and `ProcessExecutionContextInspector` `KERN_PROCARGS2` `envp` isolation guarantees.

## [0.3.5] - 2026-12-15

### Added
- **Process Execution Context (`cwd` & `argv`), `LiveAppCPUDetailSheet`, and In-Memory CLI Directory Ledger (`ProcessExecutionContext`, `ProcessExecutionContextViews`)**:
  - Surfaced per-process working directory (`PROC_PIDVNODEPATHINFO`, abbreviated with `~` while suppressing noisy `"/"` launchd root paths on GUI apps) and command-line arguments (`sysctl(KERN_PROCARGS2)`, halting strictly after `argc` arguments so `envp` environment variables are never read or decoded, with pre/post `PROC_PIDTBSDINFO` TOCTOU verification) across all 6 process detail sheets (`CPUAppAttributionSheet`, `LiveAppCPUDetailSheet`, `MemoryAppDetailSheet`, `ProcessRemediationSheet`, `NetworkProcessDetailSheet`, and `DiskProcessWriteTargetsSheet`).
  - Added expandable multi-line argument views, one-click **Copy full command** (POSIX shell-escaped with verbatim paths), **Show all N processes** toggle above 8 concurrent workers, and an in-memory bounded `CommandLineDirectoryLedger` so `CPUAppAttributionSheet` retains recent session working directories and CPU time even after short-lived compilers like `rustc` or `clang` exit (never persisted to `history-v3.plist`).
  - Added `LiveAppCPUDetailSheet` so clicking an application in **CPU → Live → Apps** inspects all active subprocesses instead of falling back to a single PID.
- **Native IOKit SMART SSD Lifespan, TBW & Health Alerts (`DiskSMARTProvider`)**:
  - Added zero-root native IOKit `NVMeSMARTLib` / `ATASMARTLib` physical disk health telemetry under **Disk → Storage**, displaying estimated remaining endurance, decimal SI cumulative writes (TBW), spare flash blocks, power-on hours/cycles, multi-drive switching, expandable SMART hardware diagnostics (never reading drive serial numbers), and integrated `SystemHealthEvaluator` wear/critical alerts.

### Fixed
- **Command-Line Attribution Path Display & Finder Reveal (`AppAttributionKey.displayIdentifier`)**:
  - Stripped the internal `exec:` prefix when displaying and copying command-line executable identifiers in CPU and Memory app detail sheets, restoring valid filesystem paths and enabling the inline **Reveal in Finder** button.

## [0.3.4] - 2026-12-10

### Fixed
- **Homebrew Cask Upgrade Lifecycle & Deprecation Warning (`scripts/render-cask.py`)**:
  - Added `uninstall quit: "com.swnb.LynxBar"` to the generated Homebrew Cask so `brew upgrade --cask swnb/tap/lynxbar` quits the running menu bar app before replacing `/Applications/LynxBar.app` and automatically reopens the upgraded version instead of leaving the previous binary running in memory.
  - Updated `depends_on macos: ">= :sonoma"` to `depends_on macos: :sonoma` to eliminate Homebrew's deprecated string-comparison warning, and added regression tests in `scripts/test_render_cask.py`.

## [0.3.3] - 2026-12-07

### Added
- **Bounded LZFSE Disk Snapshot Cache for Disk Cleanup `Analyze` Mode (`AnalyzeSnapshotStore`)**:
  - Persisted bounded `Analyze` scan trees as compact relative-name binary property lists compressed with native Foundation LZFSE under `~/Library/Caches/com.swnb.LynxBar/analyze-snapshots/` (already excluded from `Clean` self-cleanup) with strict hard caps (at most 3 LRU root entries, `<= 2 MiB` per file, `<= 4 MiB` total, 7-day TTL, and `32 MiB` decompression guard).
  - Eliminated redundant full-directory re-scans on window reopen, root switching, and returning from truncated deep folder or `.app` bundle drill-downs while keeping closed-window resident memory at `0 B` and background I/O at zero.
  - Added live `lstat(2)` `(st_dev, st_ino)` root identity validation, automatic Full Disk Access upgrade re-scan when prior snapshots skipped inaccessible directories, and a compact bottom-bar freshness badge (`Snapshot · <age>` or clickable amber `Disk changed · Refresh`) with bilingual `en` / `zh-Hans` localization.
- **In-Place Tree Pruning & Cross-Mode Stale Tracking**:
  - Added pure `SpaceTreeNode.pruning(removedTargets:)` and `filterLargeFiles(_:removingPaths:)` so moving items to Trash in `Analyze` (both directory tree and deep `Large files` rows) updates ancestor totals and persists the pruned snapshot without triggering a full rescan, preserving rolled-up `hasUnloadedChildren` bytes.
  - Added a monotonic `mutation-marker.plist` marker updated by `Clean`, `Purge`, and `Uninstall` mutations so `Analyze` snapshots surface an inline refresh hint across window closes and app restarts.

## [0.3.2] - 2026-12-04

### Added
- **Direct In-Sheet Quit & Force Quit Across All 5 Process/App Detail Sheets**:
  - Unified `MemoryAppDetailSheet`, `CPUAppAttributionSheet`, `NetworkProcessDetailSheet`, `DiskProcessWriteTargetsSheet`, and `ProcessRemediationSheet` on `DirectProcessActionController` so users can Quit or Force Quit processes directly in place without nested modal jumps or switching to Activity Monitor.
  - Extended `ProcessActionProvider` (`DirectProcessTarget`, `evaluateDirect(_:)`, `requestDirectTermination(_:kind:)`) to support both GUI applications (`NSRunningApplication`) and current-user non-protected CLI/Helper processes (`SIGTERM` / `SIGKILL`) with exact `(pid, startTime, ownerUID, name)` TOCTOU revalidation and post-signal exit verification, while keeping `root`, other users, and protected macOS system/desktop processes read-only.
  - Added one-click Force Quit escalation on normal-quit timeout or refusal, and a concise top-bar quit note for LynxBar's own process instead of a redundant self-quit button.
- **Compact Inline Copy & Reveal Controls**:
  - Replaced bulky bottom "Inspect without changing…" action cards with compact `20×20` inline copy icons beside process/app names, plain-integer PIDs (without locale thousand separators), and identifiers/paths (plus inline Finder reveal for local paths), moving `Open Activity Monitor` to a quiet header icon button.
- **Repository Release & Local Deploy Skill**:
  - Added `.agents/skills/lynxbar-release-deploy/` with reusable preflight (`preflight.sh`) and atomic local `/Applications/LynxBar.app` deployment (`deploy-local.sh`) scripts.

## [0.3.1] - 2026-12-04

### Added
- **Top-Bar More Actions Menu (`⋯`)**: Added a compact overflow menu button next to Settings in `DashboardHeader` exposing one-click `About LynxBar`, `Report Issue…` (with a subtle indicator dot when a prior abnormal exit is detected), and `Quit LynxBar`.
- **Local-First Diagnostics & Crash Collector (`AppDiagnostics`, Zero Telemetry)**:
  - Subscribed to native `MetricKit` (`MXMetricManagerSubscriber`) crash, hang, CPU, and disk-write diagnostics alongside a `Clean Exit Sentinel` and local `LynxBar*.ips` crash header scanner, storing up to 10 sanitized incident summaries in a local ring buffer (`~/Library/Application Support/LynxBar/Diagnostics/`).
  - Added live `task_vm_info` self-memory/uptime reporting, active monitoring module summaries, sanitized current-process `OSLogStore` recent error log collection (`DiagnosticSanitizer`), a 60-second `512 MB` high-water memory watchdog that safely evicts hidden Disk Cleanup caches, and one-click `Export…` in `Report Issue…` outputting a redacted `.txt` diagnostic bundle with a versioned JSON `DiagnosticReportPayload`.

### Fixed
- **Disk Cleanup Multi-GB Memory Explosion (`FastDiskScanner` & `DiskCleanupStudioViewModel`)**:
  - Replaced unbounded full-filesystem `SpaceTreeNode` retention with a strictly bounded tree (`maxRetainedDepth = 4`, `maxRetainedDirectoryNodes = 15_000`, `maxRetainedFileNodes = 40_000`, `maxDirectFilesPerDirectory = 100`, opaque `.app`/`.framework`/`.xcarchive` bundle rollup, and on-demand `URL` derivation) while keeping exact recursive byte/item totals, top-500 large-file discovery, and seamless on-demand drill-down for truncated deep folders.
  - Eliminated 2x copy-on-write materialization spikes and double-tree retention on same-root refresh, cancelled inactive mode scans on tab switch, switched `Analyze` and `Purge` lists to `LazyVStack`, and immediately released all cached scan trees and candidate lists when the Disk Cleanup window closes.
- **Long-Window Chart Revision Accumulation & 60 FPS Rebuild Churn**:
  - Compacted superseded historical bucket revisions and synthetic hold anchors in `ContinuousChartPlayback.prune(before:)` with a hard ceiling (`1,200` samples) and range-appropriate `TimelineView` frame intervals (`1m`: 60 FPS, `1h`: 15 FPS, `5h/1d/1w`: 10 FPS).
  - Decoupled `NetworkThroughputChart`'s static Swift Charts shell from curve playback redraws so axes only animate during active Y-scale transitions.
- **Kernel Handle, Accessory Adapter, Subprocess & AI Session Leaks**:
  - Paired all `mach_host_self()` calls in `CPUProvider` and `MemoryProvider` with `mach_port_deallocate`, and fixed the early-return `IOIteratorNext` IOKit handle leak in `DiskActivityProvider.inspectWholeMediaChild`.
  - Wrapped `PairedAppleDeviceAdapter` `CFRunLoop` worker callbacks in `autoreleasepool` and fixed the `AMDCreateDeviceList` use-after-free lifetime bug.
  - Fixed the strong `Timer` retain cycle in `StandardBLEBatteryAdapter`, released disconnected `CBPeripheral` handles with a 64-entry cap on inactive records, and migrated `GameControllerAdapter` session IDs to weak-key `NSMapTable` so disconnected `GCController` instances deallocate cleanly.
  - Added a 5-second timeout (`SIGTERM -> SIGKILL`), explicit pipe cleanup, and 4 MB stdout cap to `NetworkProcessProvider` (`nettop`) plus task cancellation in `NetworkViewModel`; capped `CleanupCommandRunner.runReadOnlyCapture` stdout at 4 MB; and shut down persistent Antigravity CLI sessions when stopping AI sampling or disabling Antigravity.

## [0.3.0] - 2026-12-04

### Added
- **Mole-Style 4-Mode Native Disk Cleanup (`Clean`, `Purge`, `Analyze`, `Uninstall`)**:
  - Built a clean-room MIT Swift 6 `760×520` cleanup window combining category cache cleaning, developer workspace build-artifact purging (`node_modules`, `target`, `.build`, `.venv`, `Pods`, etc. with 7-day active project protection), keyboard-navigable space analysis with Quick Look (`QLPreviewPanel`), and third-party `.app` uninstallation with exact `~/Library` leftover mapping.
  - Added `FastDiskScanner` powered by `getattrlistbulk(2)` with APFS mount-boundary enforcement, `(st_dev, st_ino)` hardlink deduplication, and `SF_DATALESS` iCloud placeholder skipping.
  - Added `ProtectedPathGuard`, user-managed whitelist paths, non-blocking Full Disk Access (FDA) guidance, `O_NOFOLLOW` + `fstat` TOCTOU revalidation before Trash staging, and a single `CleanupCommandRunner` boundary executing closed fixed-argument developer tool commands (`brew`, `xcrun simctl`, `npm`, `pnpm`, `yarn`, `bun`, `uv`, `pip3`, `go`, `docker`, `ollama`) with live streaming output logs and post-run capacity verification.
- **Disk Dual-Tab Demand Isolation, Physical I/O & Background Interval Stats**:
  - Split the Disk panel into `Storage` and `Activity` views with strict `PanelDemandContext` demand isolation and diff-based `PanelHost` token reconciliation so `Storage` never triggers live `libproc` process attribution.
  - Added physical IOKit throughput/IOPS tracking, per-process disk I/O attribution with write-target inspection sheet, configurable background `.diskActivity` sampling (default `1 min`) using byte-conserving prorated 15-second buckets with sleep-gap reset, `1h / 1d / 1w` capacity net delta badges, and single-volume card deduplication.
- **Unified Background Scheduled Refresh**: Added configurable background refresh intervals across CPU, GPU, Memory, Battery, Disk capacity, Disk activity, Network, and AI quota with system-wake catch-up.
- **CPU Dual-Distribution, P/E Core Topology & Metric Help**: Added side-by-side Performance/Efficiency core layout, dual-rate app CPU attribution buckets, and a non-key floating hover `MetricHelpBadge` explanation system across resource and AI panels.
- **Memory, Network, GPU & Battery Telemetry Upgrades**:
  - Memory composition bar, Swap trend history, and app-level memory ranking sheet.
  - Network session traffic totals, sort modes, VPN/IPv6 inspection, range peaks, and detail sheet.
  - GPU multi-range history, Apple Silicon memory/core metrics, and multi-device view.
  - Battery power watts, `AppleSmartBattery` telemetry, charging indicators, and Bluetooth, HID, BLE, plus opt-in paired iOS accessory battery discovery.
- **AI Quota Burn Rate, Settings Governance & Native GitHub Issue Reporter**:
  - Added in-memory burn-rate pace badges and per-provider pinned quota windows in `AIUsagePanelView`.
  - Added live menu bar preview, local history export/governance, and clean `Reset to Defaults` in `SettingsView`.
  - Added native GitHub Issue reporter window with sanitized diagnostics, session state continuity, keyboard shortcuts, and low-battery / opt-in AI health alerts.

### Fixed
- Adopted hybrid `/bin/ps` + `libproc` process sampling and fixed Mach timebase scaling for accurate CPU attribution.
- Isolated `XCTest` UserDefaults and history persistence, normalized settings storage, and hardened history flush ordering.
- Sanitized non-positive Unix epoch sentinel (`1970-01-01`) AI quota reset timestamps and deduplicated Antigravity summary windows.
- Eliminated CoreGraphics pill edge artifacts by standardizing stroked pills on circular `Capsule` geometry.

## [0.2.0] - 2026-11-26

### Added
- **macOS Native Glass UI Refresh**: Upgraded the `420×600` panel with `VisualEffectBackdrop`, `0.5pt` hairlines, continuous corners, `V2Card(accentTint:)`, `LynxProgressBar`, `LynxSegmentedPill`, `LynxActionPillButton`, and gradient-filled live charts with glowing head markers.
- **Multi-Provider AI Subscription Quota (`Claude`, `OpenAI Codex`, `Antigravity`) powered by `CodexBarCore` (MIT)**:
  - Integrated `CodexBarCore` (`v0.85.0`, MIT) via SwiftPM with `CodexBarUsageProvider` (`cookieSource = .off`, `webExtrasEnabled = false`, `desktopCookiesEnabled = false`), replacing the sunset consumer Gemini CLI provider with **Antigravity** (`agy login` / local app & CLI probes) alongside **Claude** and **OpenAI Codex**.
  - Added independent opt-in toggles (`claudeUsageEnabled`, `codexUsageEnabled`, `antigravityUsageEnabled`, all defaulting to `false`) with isolated per-provider polling, cooldown, single-flight deduplication, `429` backoff, stale-while-error retention, `LoginShellPathCache` warmup, and persistent CLI session cleanup on app termination.
  - Upgraded `AIUsagePanelView` to simultaneous multi-card display with per-provider CLI login remediation (`claude /login`, `codex login`, `agy login`), extended `OverviewAIQuotaRow` (`36pt` height within the `420×600` budget), and updated `MenuBarStatusModel` / `MenuBarStatusPresenter` (`132pt` Focus / `300pt` Compact width budgets, `900s` TTL, bilingual VoiceOver announcements).
  - Updated `SettingsView` Privacy toggles and bilingual `en` / `zh-Hans` localization strings.
- **Overview Multi-Issue Switcher**: Added an inline `1/N ▸` pager pill in the Overview attention banner when multiple health issues are active so users can inspect and jump to any active issue directly.
- **Disk & Memory Product Polish**: Promoted safe Disk Cleanup CTA, added elevated/high Swap alerts in Memory, and unified card/bar visual alignment across Overview, Disk, Memory, and AI onboarding.

### Changed
- Raised minimum macOS deployment target from `macOS 13.0` to `macOS 14.0` to support `CodexBarCore`.
- Upgraded GitHub Actions CI & Release workflows to `macos-26` (Xcode 26) and migrated Swift Charts / SwiftUI modifiers to macOS 14 APIs (`plotFrame`, two-parameter `onChange`) to maintain a zero-warning build gate.

### Fixed
- Anchored `SystemHealthEvaluator`'s 30-second sustained CPU window to the latest fresh sample timestamp so wall-clock jitter between sampling ticks no longer causes the Overview attention card to flicker between CPU and Disk alerts.
- Fixed horizontal staircase misalignment in `AIUsagePanelView` onboarding rows and `SettingsView` toggle labels.
- Fixed `CodexBarUsageProvider` offline fallback snapshots to surface underlying live probe failures instead of generic decoding errors.

## [0.1.0] - 2026-11-25

Initial open-source release of **LynxBar** (`com.swnb.LynxBar`).

### Added
- **Brand & Bundle Identity**: Introduced the `LynxBar` application identity (`com.swnb.LynxBar`, `com.swnb.LynxBarTests`, `com.swnb.LynxBar.ProcessQAHelper`), `~/Library/Application Support/LynxBar/history-v3.plist` storage path, and `Assets.xcassets` (`AppIcon` and `MenuBarIcon`) scaffolding with SF Symbol fallbacks.
- **Structured Logging & Entitlements**: Added `Log` (`os.Logger` subsystem `com.swnb.LynxBar`) with secret-redaction rules across `try?`/`catch` paths, plus `LynxBar.entitlements` (Hardened Runtime, `network.client`).
- **Appearance Preferences**: Added `AppAppearanceMode` (`System` default, `Dark`, `Light`) in `SettingsView` and dynamic `NSApp.appearance` updates in `AppDelegate`.
- **Opt-In AI Subscription Quota Module (`AI Quota`)**:
  - Extensible `AIUsageProvider` protocol and data models (`AIUsageProviderID`, `AIQuotaWindow`, `AIExtraUsageSummary`, `AIProviderQuotaSnapshot`, `AIUsageFetchError`, `AIQuotaDisplayStyle`).
  - Read-only `ClaudeCredentialReader` (macOS Keychain `"Claude Code-credentials"` skipping MCP-only entries + `~/.claude/.credentials.json` fallback + expiry pre-check).
  - `ClaudeUsageProvider` (`actor`) querying `api.anthropic.com/api/oauth/usage` via an ephemeral `URLSession`.
  - Demand-driven `AIUsageViewModel` gated by `aiUsageEnabled = false` default, `MonitoringModule.aiUsage` (excluded from `overviewHealthModules`), 5-minute polling, 60-second cooldown, single-flight deduplication, `429` exponential backoff, and stale-while-error retention.
  - `AIUsagePanelView` (5-hour session, 7-day weekly, model breakdowns, extra usage, reset countdowns, `claude /login` remediation), `OverviewAIQuotaRow`, `MenuBarStatusSlot.aiUsage` (15-minute TTL), and `Remaining quota` / `Used quota` display toggle.
- **Header Settings Gear**: Moved Settings access to a dedicated gear button in `DashboardHeader`, freeing space in `BottomNavigation` for the `AI` tab (toggleable under `Visible destinations`).
- **Open-Source Standards & CI/CD**: Added MIT `LICENSE`, English `README.md`, Simplified Chinese `README.zh-CN.md`, `CONTRIBUTING.md`, `SECURITY.md`, `CHANGELOG.md`, `.github` issue/PR templates, slim `docs/` hierarchy, `Casks/lynxbar.rb`, and CI/release workflows with a 0-warning Swift 6 cold-build gate.

### Changed
- Flipped `Settings.showPublicIP` default to `false` (preserving explicit existing user preferences) and added clear privacy disclosures in `SettingsView`.
- Adjusted `OverviewView` card layout metrics to accommodate the optional `OverviewAIQuotaRow` within the fixed `420×600` panel without overflow.

### Removed
- Removed environment-specific cargo cache cleanup code, scripts, tests, and localization strings while keeping the general Trash-safe `DiskCleanup` workflow.
- Removed oversized historical QA screenshots, redundant product/design scratch directories, and standalone site files to keep the repository lightweight.
