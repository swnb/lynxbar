---
name: lynxbar-release-deploy
description: >-
  End-to-end LynxBar local app deployment, versioned GitHub Release publishing,
  and Homebrew Cask synchronization workflow. Use whenever the user asks to
  replace/deploy local /Applications/LynxBar.app, bump version, cut a new
  release, push tags, or update Homebrew (e.g. "替换本机 app", "部署本机",
  "发版", "发布新版本", "推送发版", "更新 brew", "release", "deploy local app").
---

# LynxBar Release & Local Deploy Workflow

Standardized procedure for deploying LynxBar locally to `/Applications/LynxBar.app` and publishing versioned releases via GitHub Actions (`.github/workflows/release.yml`) with automatic Homebrew Cask synchronization (`swnb/lynxbar` and `swnb/homebrew-tap`).

## Choose Mode From User Request

Match the user's request to one of three modes before running commands:

| Mode | Trigger examples | Steps to run |
| :--- | :--- | :--- |
| **Local Deploy Only** | "替换部署本机 app", "deploy locally" | Steps 3 (preflight without version bump) -> 4 -> 6 |
| **Release & Push Only** | "发一个新版本", "cut release vX.Y.Z" | Steps 1 -> 2 -> 3 -> 4 -> 5 -> 7 |
| **Full Release + Local Deploy** | "推送并替换本机 app，发新版本" | Steps 1 -> 2 -> 3 -> 4 -> 5 -> 6 -> 7 |

Never push to `origin`, tag a release, or replace `/Applications/LynxBar.app` unless the user explicitly requested that part.

---

## Step 1: Sync Remote `origin/main` First

Every prior tag release triggers `sync-homebrew-cask` in `.github/workflows/release.yml`, which automatically pushes a bot commit (`chore(cask): update lynxbar to vX.Y.Z`) to `origin/main`. Local `main` frequently lags behind `origin/main` by that commit.

1. Confirm working tree is clean (`git status --short`).
2. Fetch remote refs and tags:
   ```sh
   git fetch origin --tags
   ```
3. On `main`, inspect divergence against `origin/main`:
   ```sh
   git log --oneline --left-right main...origin/main
   ```
4. If `origin/main` is ahead (for example, the Homebrew Cask bot commit), integrate it before cutting a release branch:
   - If `main` has no unpushed commits: `git merge --ff-only origin/main`
   - If `main` already has local merge commits: `git merge --no-ff origin/main -m "Merge remote-tracking branch 'origin/main' into main"`

---

## Step 2: Bump Version & Changelog on a Semantic Branch

Never commit directly to `main`. Create a dedicated release branch:

```sh
git checkout -b chore/release-vX.Y.Z
```

1. **Determine version and build number**:
   - Inspect current `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml` and recent tags via `git tag --sort=-v:refname | head -5`.
   - Bump `MARKETING_VERSION` to the target SemVer (`X.Y.Z`, patch bump by default unless user asks for minor/major).
   - Increment `CURRENT_PROJECT_VERSION` by `+1` (strictly monotonic integer string).
2. **Update `CHANGELOG.md`**:
   - Insert `## [X.Y.Z] - YYYY-MM-DD` directly below `## [Unreleased]`.
   - Summarize user-visible changes since the previous tag (`git log vPREV..HEAD --oneline`) grouped under `### Added`, `### Changed`, `### Fixed`.
   - Keep the exact `## [X.Y.Z]` heading format: `.github/workflows/release.yml` extracts release notes via `^## \[{version}\][^\n]*\n(.*?)(?=^## \[|\Z)`.

---

## Step 3: Run Preflight Validation

Execute the bundled preflight script [scripts/preflight.sh](./scripts/preflight.sh):

- For a release (`X.Y.Z`):
  ```sh
  .agents/skills/lynxbar-release-deploy/scripts/preflight.sh --version X.Y.Z
  ```
- For local-deploy-only (no version bump):
  ```sh
  .agents/skills/lynxbar-release-deploy/scripts/preflight.sh
  ```

The script verifies:
1. `xcodegen generate` succeeds and updates `LynxBar.xcodeproj` + `Info.plist`.
2. `plutil -lint` passes on both `en.lproj/Localizable.strings` and `zh-Hans.lproj/Localizable.strings`.
3. Zero duplicate keys, exact `en`/`zh-Hans` key parity, and matching format specifiers (identical to CI).
4. When `--version` is provided: `project.yml` matches `X.Y.Z`, `CHANGELOG.md` has a non-empty `## [X.Y.Z]` section, and tag `vX.Y.Z` does not already exist locally or on `origin`.

---

## Step 4: Run Zero-Warning Debug Build & Full Unit Tests

Match the exact CI Debug 0-warning and XCTest gates before merging or deploying:

```sh
set -o pipefail
xcodebuild \
  -project LynxBar.xcodeproj \
  -scheme LynxBar \
  -configuration Debug \
  -destination platform=macOS \
  -derivedDataPath build/DerivedData.noindex \
  CODE_SIGNING_ALLOWED=NO \
  test 2>&1 | tee build/preflight-test.log
```

Verify zero compiler warnings in project sources/tests:

```sh
if grep -Eq "^${PWD}/(Sources|Tests)/.*: warning:" build/preflight-test.log; then
  echo "Warnings detected in LynxBar sources/tests"
  exit 1
fi
```

Stop and fix any test failure or compiler warning before continuing.

---

## Step 5: Commit Release Branch & Merge to `main` (`--no-ff`)

```sh
git add project.yml CHANGELOG.md
git commit -m "chore(release): prepare vX.Y.Z"
git checkout main
git merge --no-ff chore/release-vX.Y.Z -m "Merge branch 'chore/release-vX.Y.Z' into main"
```

Confirm `git status --short` is clean and `git log --oneline -n 5` shows the merge commit cleanly on `main`.

---

## Step 6: Build & Replace Local `/Applications/LynxBar.app`

Run the bundled deployment script [scripts/deploy-local.sh](./scripts/deploy-local.sh):

```sh
.agents/skills/lynxbar-release-deploy/scripts/deploy-local.sh
```

What the script performs automatically:
1. Runs `xcodegen generate` and builds a Release native-architecture `.app` with ad-hoc signing (`CODE_SIGN_IDENTITY="-" CODE_SIGNING_ALLOWED=YES`).
2. Fails fast if any compiler warning is emitted in `Sources/` or `Tests/`.
3. Validates `codesign --verify --deep --strict` and reads `CFBundleShortVersionString` + `CFBundleVersion`.
4. Gracefully quits running `LynxBar` (`osascript` quit, 3s wait, `pkill -x LynxBar` fallback).
5. Atomically replaces `/Applications/LynxBar.app` via same-volume staging + backup with automatic rollback on failure, then clears `com.apple.quarantine`.
6. Launches `/Applications/LynxBar.app` and verifies the live running PID, installed version/build, and initial RSS memory footprint.

---

## Step 7: Push `main`, Tag `vX.Y.Z`, and Verify CI & Homebrew Sync

1. Push `main`:
   ```sh
   git push origin main
   ```
2. Create an annotated tag on `main` HEAD and push it:
   ```sh
   git tag -a vX.Y.Z -m "LynxBar vX.Y.Z"
   git push origin vX.Y.Z
   ```
3. Verify GitHub Actions `Release` workflow triggered:
   ```sh
   gh run list --workflow release.yml --limit 3
   ```
   Report the triggered workflow run URL and current status to the user.

### What CI Does Automatically After Tag Push
- Runs localization parity, 0-warning Debug build, and full `LynxBarTests` on `macos-26`.
- Builds universal (`arm64` + `x86_64`) Release `.dmg` + `.zip` + `SHA256SUMS.txt` (signed & notarized if Apple secrets exist; ad-hoc universal fallback otherwise).
- Publishes GitHub Release `vX.Y.Z` with release notes parsed from `CHANGELOG.md`.
- Runs `sync-homebrew-cask` to update `Casks/lynxbar.rb` in both `swnb/lynxbar` and `swnb/homebrew-tap` (using `HOMEBREW_TAP_DEPLOY_KEY`).

### Guardrails & Recovery
- **Never delete or force-push an already-published `vX.Y.Z` tag.** If CI fails after tagging, fix the root cause on a new semantic branch, merge with `--no-ff`, and cut the next patch version (`vX.Y.(Z+1)`).
- **Do not manually edit `Casks/lynxbar.rb`** during normal releases; CI calculates the exact universal DMG SHA-256 and updates both repositories automatically.
- **Sandbox note**: `scripts/preflight.sh` runs cleanly inside the default workspace sandbox. Commands touching `.git/` writes, `xcodebuild` clang module cache, `/Applications/`, network (`git push`/`git fetch`), or `gh` CLI require running outside the sandbox.
