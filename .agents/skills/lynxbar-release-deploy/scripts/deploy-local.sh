#!/usr/bin/env bash
#
# Build a Release native-architecture LynxBar.app (ad-hoc signed, 0-warning gate),
# atomically replace /Applications/LynxBar.app with rollback protection, relaunch it,
# and verify live PID, version, and resident memory footprint.
#
# Usage:
#   .agents/skills/lynxbar-release-deploy/scripts/deploy-local.sh [--skip-build]
#
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

APP_NAME="LynxBar"
BUNDLE_ID="com.swnb.LynxBar"
DERIVED_DATA="${REPO_ROOT}/build/DerivedData.noindex"
BUILD_LOG="${REPO_ROOT}/build/local-release-build.log"
BUILT_APP="${DERIVED_DATA}/Build/Products/Release/${APP_NAME}.app"
TARGET_APP="/Applications/${APP_NAME}.app"
STAGING_APP="/Applications/.${APP_NAME}.app.staging.$$"
BACKUP_APP="/Applications/.${APP_NAME}.app.backup.$$"

SKIP_BUILD="false"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-build)
      SKIP_BUILD="true"
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--skip-build]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

SWAP_IN_PROGRESS="false"
cleanup() {
  local exit_code=$?
  rm -rf "$STAGING_APP" 2>/dev/null || true
  if [[ "$exit_code" -ne 0 && "$SWAP_IN_PROGRESS" == "true" && -d "$BACKUP_APP" && ! -d "$TARGET_APP" ]]; then
    echo "WARNING: Swap failed; restoring previous ${TARGET_APP}" >&2
    mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if [[ "$SKIP_BUILD" != "true" ]]; then
  echo "==> [1/5] Generating Xcode project"
  xcodegen generate

  echo "==> [2/5] Building Release ${APP_NAME}.app (0-warning gate)"
  mkdir -p "${REPO_ROOT}/build"
  set -o pipefail
  xcodebuild \
    -project "${APP_NAME}.xcodeproj" \
    -scheme "${APP_NAME}" \
    -configuration Release \
    -destination platform=macOS \
    -derivedDataPath "${DERIVED_DATA}" \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGNING_ALLOWED=YES \
    build 2>&1 | tee "${BUILD_LOG}" | tail -n 15

  if grep -Eq "^${REPO_ROOT}/(Sources|Tests)/.*: warning:" "${BUILD_LOG}"; then
    echo "ERROR: Release build emitted compiler warnings in LynxBar sources/tests:" >&2
    grep -E "^${REPO_ROOT}/(Sources|Tests)/.*: warning:" "${BUILD_LOG}" | sort -u >&2
    exit 1
  fi
else
  echo "==> [1-2/5] Skipping build (--skip-build)"
fi

echo "==> [3/5] Verifying built bundle and ad-hoc signature"
[[ -d "$BUILT_APP" ]] || {
  echo "ERROR: Built app not found at ${BUILT_APP}" >&2
  exit 1
}
codesign --verify --deep --strict "$BUILT_APP"

EXPECTED_SHORT_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${BUILT_APP}/Contents/Info.plist")"
EXPECTED_BUILD_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${BUILT_APP}/Contents/Info.plist")"
echo "Verified bundle: ${APP_NAME} ${EXPECTED_SHORT_VER} (${EXPECTED_BUILD_VER})"

echo "==> [4/5] Stopping running ${APP_NAME} and replacing ${TARGET_APP}"
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6; do
    pgrep -x "$APP_NAME" >/dev/null 2>&1 || break
    sleep 0.5
  done
  if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    pkill -x "$APP_NAME" || true
    sleep 0.5
  fi
fi

rm -rf "$STAGING_APP" "$BACKUP_APP"
ditto "$BUILT_APP" "$STAGING_APP"
xattr -cr "$STAGING_APP" 2>/dev/null || true

SWAP_IN_PROGRESS="true"
if [[ -d "$TARGET_APP" ]]; then
  mv "$TARGET_APP" "$BACKUP_APP"
fi
mv "$STAGING_APP" "$TARGET_APP"
SWAP_IN_PROGRESS="false"
rm -rf "$BACKUP_APP"

echo "==> [5/5] Launching ${TARGET_APP} and verifying live process"
open -a "$TARGET_APP"

LIVE_PID=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  LIVE_PID="$(pgrep -xo "$APP_NAME" || true)"
  if [[ -n "$LIVE_PID" ]]; then
    break
  fi
  sleep 0.5
done

[[ -n "$LIVE_PID" ]] || {
  echo "ERROR: ${TARGET_APP} did not appear in running process list after launch." >&2
  exit 1
}

# Wait briefly for initial UI/menu bar startup and non-zero RSS reading.
RSS_KB="0"
for _ in 1 2 3 4 5 6; do
  sleep 0.5
  RSS_KB="$(ps -o rss= -p "$LIVE_PID" 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -n "$RSS_KB" && "$RSS_KB" -gt 0 ]]; then
    break
  fi
done
INSTALLED_SHORT_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${TARGET_APP}/Contents/Info.plist")"
INSTALLED_BUILD_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${TARGET_APP}/Contents/Info.plist")"
RSS_MB="$(awk -v kb="${RSS_KB:-0}" 'BEGIN { printf "%.1f", kb / 1024.0 }')"

echo "==> Deploy SUCCEEDED"
echo "    App:     ${TARGET_APP}"
echo "    Version: ${INSTALLED_SHORT_VER} (${INSTALLED_BUILD_VER})"
echo "    PID:     ${LIVE_PID}"
echo "    RSS:     ${RSS_MB} MB"
