# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.3.x` | Yes |
| `< 0.3.0` | No |

---

## Reporting a Vulnerability

If you discover a security or privacy vulnerability in **LynxBar** (such as accidental credential exposure, privilege boundary bypass, or unsafe file deletion):

- **Do not** open a public GitHub issue with exploit details, OAuth tokens, Keychain payloads, or personal system logs.
- Report privately via **GitHub Security Advisories** on [`github.com/swnb/lynxbar/security/advisories`](https://github.com/swnb/lynxbar/security/advisories).
- Include the affected LynxBar version, macOS version, reproduction steps, and expected vs. actual behavior.

We will acknowledge reports as quickly as possible and coordinate a fix before public disclosure.

---

## Security & Privacy Architecture

### 1. Read-Only Keychain & Local CLI Credential Boundary
When any opt-in **AI subscription quota** provider (`claudeUsageEnabled`, `codexUsageEnabled`, or `antigravityUsageEnabled`) is enabled by the user:
- **Claude** (`CodexBarUsageProvider` / `ClaudeCredentialReader` in `Sources/LynxBar/Providers/AIUsage/`): queries macOS Keychain via `SecItemCopyMatching` (`kSecClassGenericPassword`, `kSecAttrService = "Claude Code-credentials"`, `kSecReturnData: true`) in **strictly read-only** mode, skipping MCP-only Keychain items lacking `claudeAiOauth.accessToken`, and falls back to read-only `~/.claude/.credentials.json` if needed. If Keychain access is denied (`errSecAuthFailed` / `errSecUserCanceled` / `errSecInteractionNotAllowed`) and no valid file token exists, automatic retries stop immediately.
- **OpenAI Codex** (`CodexBarUsageProvider` / `CodexCredentialReader` in `Sources/LynxBar/Providers/AIUsage/`): reads `$CODEX_HOME/auth.json` or `~/.codex/auth.json` **strictly read-only**.
- **Antigravity** (`CodexBarUsageProvider` via `CodexBarCore` with `cookieSource = .off`, `webExtrasEnabled = false`, `desktopCookiesEnabled = false`): queries your local Antigravity desktop app, IDE, or `agy` CLI session without reading browser cookies.
- LynxBar **never** writes to Keychain, `~/.claude/`, `~/.codex/`, or `~/.gemini/`, **never** reads browser cookies, **never** stores plaintext passwords, and **never** silently launches browsers.

### 2. Zero Telemetry, Process `envp` Isolation & Secret-Redacting Logging
- LynxBar collects **zero** telemetry, analytics, or remote crash reports.
- Diagnostic logs use Apple's unified logging (`os.Logger`, subsystem `com.swnb.LynxBar` in `Sources/LynxBar/Kit/Log.swift`).
- OAuth tokens, `Authorization` headers, raw Keychain JSON, and HTTP response bodies are strictly forbidden at every log level.
- IP addresses, file system paths, usernames, and OS error descriptions are marked `.private` or omitted.
- On-demand process execution context inspection (`ProcessExecutionContextInspector` in `Sources/LynxBar/Providers/ProcessExecutionContext.swift`) parses `sysctl(CTL_KERN, KERN_PROCARGS2)` strictly up to `Int(argc)` arguments and halts before the `envp` region so process environment variables (such as API keys or tokens) are never read or decoded, validates `(pid, pbi_start_tvsec)` via pre/post `PROC_PIDTBSDINFO` checks to prevent PID-reuse misattribution, and keeps session CLI working-directory history (`CommandLineDirectoryLedger`) strictly in memory (never persisted to `history-v3.plist`).

### 3. Opt-In Outbound Network Calls
By default, LynxBar makes **zero** outbound network requests:
- `Settings.showPublicIP` defaults to `false`. When enabled, it queries `api.ipify.org`, `ifconfig.me/ip`, or `icanhazip.com` over HTTPS at most once every 10 minutes.
- Per-provider AI toggles (`Settings.claudeUsageEnabled`, `Settings.codexUsageEnabled`, `Settings.antigravityUsageEnabled`, and aggregate `Settings.aiUsageEnabled`) all default to `false`. When enabled, each active provider uses non-cookie local credentials only while the AI tab, Overview, or an AI menu bar slot has active demand (`api.anthropic.com/api/oauth/usage`, `chatgpt.com/backend-api/wham/usage`, and local Antigravity / `agy` sessions).

### 4. Non-Sandboxed Entitlements Rationale
`Sources/LynxBar/Resources/LynxBar.entitlements` enables Hardened Runtime with:
- `com.apple.security.app-sandbox = false`
- `com.apple.security.network.client = true`

App Sandbox is disabled solely so `NetworkProcessProvider` can invoke `/usr/bin/nettop` for on-demand per-process network attribution and the read-only AI credential readers can inspect `~/.claude/.credentials.json`, `$CODEX_HOME/auth.json` (`~/.codex/auth.json`), and `~/.gemini/` without requesting persistent broad filesystem bookmarks.

### 5. Trash-Safe Disk Cleanup Guardrails
`DiskCleanup` (`LocalDiskReadAdapter`, `DiskScanPolicy`, `DiskCleanupExecutor`):
- Refuses volume roots, home root (`~`), `~/Library` and its descendants, symbolic links, `.app` bundles/packages, and non-local volumes.
- Excludes hidden files, cloud-only placeholders, and multi-hard-link files.
- Preselects zero items, revalidates root identity and per-file fingerprints immediately before execution, and moves items only to macOS **Trash** (never permanent deletion).
