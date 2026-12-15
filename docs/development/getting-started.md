# Developer Getting Started

> **Language**: English | **Related**: [Contributing Guide](../../CONTRIBUTING.md) · [Architecture Specification](../architecture/v2-architecture-design.md) · [Security Policy](../../SECURITY.md)

This guide covers building, running, testing, and verifying **LynxBar** locally.

---

## 1. Prerequisites

- **macOS 13.0 (Ventura)** or later (macOS 14.0+ recommended for `LynxBarTests` and `LynxBarProcessQAHelper`)
- **Xcode** with **Swift 6** (`SWIFT_STRICT_CONCURRENCY: complete`)
- **XcodeGen** `2.46.0` or newer:

```sh
brew install xcodegen
```

---

## 2. Quick Start

`LynxBar.xcodeproj` and `Sources/LynxBar/Resources/Info.plist` are generated from `project.yml` and are excluded from Git.

```sh
# Generate LynxBar.xcodeproj
xcodegen generate

# Build Debug configuration (runs xcodegen generate automatically)
make build

# Launch the built Debug app from DerivedData
make run

# Remove build/ and generated LynxBar.xcodeproj
make clean
```

To inspect the project in Xcode:

```sh
xcodegen generate && open LynxBar.xcodeproj
```

---

## 3. Repository Structure

```text
.
├── Sources/
│   ├── LynxBar/
│   │   ├── App/          # LynxBarApp, AppDelegate, MenuBarStatusPresenter
│   │   ├── Kit/          # Log, Settings, MonitoringDemand*, MenuBar*, MetricHistory, Theme, PanelHost
│   │   ├── Providers/    # System probes, DiskCleanup/, AIUsage/ (CodexBarCore adapter for Claude, Codex, Antigravity + offline protocol test harnesses)
│   │   ├── Modules/      # Dashboard/, Settings/, DiskCleanup/, AIUsage/, per-metric views & view models
│   │   └── Resources/    # LynxBar.entitlements, Assets.xcassets, en.lproj/, zh-Hans.lproj/
│   └── LynxBarProcessQAHelper/
├── Tests/
│   └── LynxBarTests/     # Offline unit tests (zero Keychain prompts or network requests)
├── Casks/
│   └── lynxbar.rb        # Homebrew cask definition
├── scripts/
│   ├── release.sh        # Local DMG archive, notarization, and stapling helper
│   └── render-cask.py    # Homebrew Cask generator and syntax validator
├── docs/
│   ├── architecture/     # Core V2 architecture and AI quota design baseline
│   ├── development/      # Developer guides
│   └── guides/           # End-user documentation
└── project.yml           # XcodeGen project specification
```

---

## 4. Running Tests & 0-Warning Cold-Build Gate

### Full Unit Test Suite

```sh
xcodegen generate
xcodebuild \
  -project LynxBar.xcodeproj \
  -scheme LynxBar \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  test
```

Unit tests run completely offline using dependency injection (`ClaudeCredentialReading`, `AIUsageHTTPTransport`, mock clocks, and test doubles). When running inside the `LynxBar.app` test host, `AppDelegate.isRunningUnderXCTest` and `Settings.makeDefaultStore()` isolate `Settings.shared` to an ephemeral per-process `UserDefaults` suite and skip `SMAppService` / `~/Library/Application Support/LynxBar/` mutations so live user preferences are never overwritten. Environment-gated native integration tests (such as `LocalDiskTrashIntegrationTests`) skip cleanly unless explicitly opted in.

> **Note on local ad-hoc builds**: Local builds use ad-hoc signing (`CODE_SIGN_IDENTITY = "-"`). Replacing `/Applications/LynxBar.app` preserves `UserDefaults` (`com.swnb.LynxBar`) and `~/Library/Application Support/LynxBar/`, while rotating the binary CDHash may prompt macOS to re-authorize Keychain (`Claude Code-credentials`) or `SMAppService` login items.

### Cold-Build Zero-Warning Verification

CI enforces **zero** compiler warnings on a fresh `DerivedData` build. To reproduce locally:

```sh
rm -rf ./build/DerivedDataCI.noindex
mkdir -p ./build
xcodegen generate
xcodebuild \
  -project LynxBar.xcodeproj \
  -scheme LynxBar \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath ./build/DerivedDataCI.noindex \
  CODE_SIGNING_ALLOWED=NO \
  build-for-testing 2>&1 | tee ./build/build.log

grep -n ": warning:" ./build/build.log && exit 1 || echo "0 warnings"
```

> **Tip**: Keep the `.noindex` suffix on local `-derivedDataPath` directories so macOS Spotlight does not index development `LynxBar.app` and `LynxBar Process QA Helper.app` bundles into the Apps launcher.

---

## 5. Localization Workflow (`en` & `zh-Hans`)

LynxBar maintains 100% key and format-specifier parity between:
- `Sources/LynxBar/Resources/en.lproj/Localizable.strings`
- `Sources/LynxBar/Resources/zh-Hans.lproj/Localizable.strings`

Validate syntax before committing changes:

```sh
plutil -lint \
  Sources/LynxBar/Resources/en.lproj/Localizable.strings \
  Sources/LynxBar/Resources/zh-Hans.lproj/Localizable.strings
```

---

## 6. Debug Visual QA Flags (`#if DEBUG`)

`AppDelegate` exposes launch arguments in `Debug` builds for inspecting the `420×600` dashboard or `DiskCleanup` window in a regular foreground window:

| Argument | Purpose |
| --- | --- |
| `--visual-qa <section>` | Open QA window at section (`overview`, `cpu`, `memory`, `disk`, `network`, `gpu`, `battery`, `ai`, `settings`) |
| `--visual-qa-appearance <light\|dark>` | Override QA window appearance without mutating user settings |
| `--visual-qa-text-size <size>` | Test Dynamic Type sizes (`xsmall` through `accessibility5`) |
| `--visual-qa-cleanup` | Launch the **LynxBar — Free Up Space Safely** window |
| `--visual-qa-cleanup-root <path>` | Auto-scan a disposable test root in cleanup QA mode |
| `--visual-qa-capture <path>` | Capture the QA window bitmap as a PNG after layout settles |

---

## 7. Extending AI Quota Providers

See [Contributing Guide — Adding a New `AIUsageProvider`](../../CONTRIBUTING.md#adding-a-new-aiusageprovider) for the protocol, demand gating, localization, and offline testing checklist.

---

## 8. Homebrew Cask release automation

When `.github/workflows/release.yml` publishes a stable release (any `vMAJOR.MINOR.PATCH` version without a prerelease hyphen), it validates and syncs `Casks/lynxbar.rb` automatically.

1. Before creating the GitHub Release, the `release` job runs `scripts/render-cask.py --sha256-from-sums dist/SHA256SUMS.txt --verify-ruby`. It emits `depends_on macos: :sonoma` and `uninstall quit: "com.swnb.LynxBar"` (so `brew upgrade` quits and reopens the menu bar app cleanly), selecting `-universal.dmg` without a `postflight_steps` block for Developer ID signed builds, and `-universal-unsigned.dmg` with the `xattr -cr` `postflight_steps` block for unsigned builds.
2. After the release publishes, the `sync-homebrew-cask` job updates `Casks/lynxbar.rb` on `swnb/lynxbar` (`main`) and in the Homebrew tap repository. Both updates pass `--skip-if-older` so backport releases never overwrite a newer Cask version. If branch protection blocks the push to `swnb/lynxbar` `main`, the job emits a warning and continues syncing the tap repository.

### GitHub Actions configuration

Configure these repository settings in `swnb/lynxbar` to enable tap syncing:

- **`HOMEBREW_TAP_DEPLOY_KEY` (required secret for tap sync).** Store the full OpenSSH private key, including its header and footer, in this Actions secret. Add the matching public key under **Settings → Deploy keys** in the target tap repository and enable **Allow write access**. When this secret is unset, the workflow skips tap sync with a notice.
- **`HOMEBREW_TAP_REPO` (optional repository variable).** Target tap repository in `OWNER/REPO` format. Defaults to `swnb/homebrew-tap`.

### Local Cask rendering

Run `scripts/render-cask.py` locally to preview or regenerate `Casks/lynxbar.rb`:

```sh
# Render from a local SHA256SUMS.txt and verify Ruby syntax
python3 scripts/render-cask.py \
  --version 0.3.0 \
  --sha256-from-sums dist/SHA256SUMS.txt \
  --unsigned \
  --output Casks/lynxbar.rb \
  --verify-ruby

# Preview a Developer ID signed Cask on stdout
python3 scripts/render-cask.py \
  --version 0.4.0 \
  --sha256 <64-char-lowercase-sha256> \
  --signed \
  --verify-ruby
```
