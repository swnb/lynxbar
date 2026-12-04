#!/usr/bin/env bash
#
# Preflight validation for LynxBar local deploy and versioned releases.
# Mirrors CI's XcodeGen + localization parity + version/changelog/tag gates.
#
# Usage:
#   .agents/skills/lynxbar-release-deploy/scripts/preflight.sh [--version X.Y.Z]
#
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

EXPECTED_VERSION=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      EXPECTED_VERSION="${2:-}"
      EXPECTED_VERSION="${EXPECTED_VERSION#v}"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--version X.Y.Z]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

echo "==> [1/4] Generating Xcode project via XcodeGen"
xcodegen generate

echo "==> [2/4] Verifying localization syntax, uniqueness, parity, and format specifiers"
plutil -lint \
  Sources/LynxBar/Resources/en.lproj/Localizable.strings \
  Sources/LynxBar/Resources/zh-Hans.lproj/Localizable.strings

python3 - <<'PY'
import plistlib
import re
import subprocess
import sys

en_path = "Sources/LynxBar/Resources/en.lproj/Localizable.strings"
zh_path = "Sources/LynxBar/Resources/zh-Hans.lproj/Localizable.strings"

def find_duplicates(path: str) -> list[str]:
    with open(path, encoding="utf-8") as f:
        text = f.read()
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"//.*", "", text)
    keys = re.findall(r'"((?:\\.|[^"\\])*)"\s*=', text)
    seen: set[str] = set()
    dups: list[str] = []
    for key in keys:
        if key in seen:
            dups.append(key)
        seen.add(key)
    return dups

def load_strings(path: str) -> dict[str, str]:
    xml = subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", path])
    return plistlib.loads(xml)

for path in (en_path, zh_path):
    dups = find_duplicates(path)
    if dups:
        print(f"ERROR: Duplicate localization keys in {path}: {dups}", file=sys.stderr)
        sys.exit(1)

en = load_strings(en_path)
zh = load_strings(zh_path)
only_en = sorted(set(en) - set(zh))
only_zh = sorted(set(zh) - set(en))
if only_en or only_zh:
    print(f"ERROR: Missing in zh-Hans: {only_en}", file=sys.stderr)
    print(f"ERROR: Missing in en: {only_zh}", file=sys.stderr)
    sys.exit(1)

spec_re = re.compile(r"%(?:\d+\$)?(?:\.\d+)?(?:ll|l)?[@difuxs]|%%")
mismatches = []
for key in sorted(en):
    en_specs = sorted(m.group(0) for m in spec_re.finditer(en[key]) if m.group(0) != "%%")
    zh_specs = sorted(m.group(0) for m in spec_re.finditer(zh[key]) if m.group(0) != "%%")
    if en_specs != zh_specs:
        mismatches.append((key, en_specs, zh_specs))
if mismatches:
    print(f"ERROR: Format specifier mismatches: {mismatches}", file=sys.stderr)
    sys.exit(1)

print(f"Localization parity OK: {len(en)} aligned keys.")
PY

echo "==> [3/4] Reading project.yml version metadata"
MARKETING_VERSION="$(awk -F'"' '/MARKETING_VERSION:/ { print $2; exit }' project.yml)"
BUILD_NUMBER="$(awk -F'"' '/CURRENT_PROJECT_VERSION:/ { print $2; exit }' project.yml)"
[[ -n "$MARKETING_VERSION" && -n "$BUILD_NUMBER" ]] || {
  echo "ERROR: Could not parse MARKETING_VERSION or CURRENT_PROJECT_VERSION from project.yml" >&2
  exit 1
}
echo "project.yml: MARKETING_VERSION=${MARKETING_VERSION}, CURRENT_PROJECT_VERSION=${BUILD_NUMBER}"

echo "==> [4/4] Checking release version consistency"
if [[ -n "$EXPECTED_VERSION" ]]; then
  if [[ "$MARKETING_VERSION" != "$EXPECTED_VERSION" ]]; then
    echo "ERROR: project.yml MARKETING_VERSION (${MARKETING_VERSION}) != expected (${EXPECTED_VERSION})" >&2
    exit 1
  fi

  if ! [[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "ERROR: CURRENT_PROJECT_VERSION (${BUILD_NUMBER}) must be an integer" >&2
    exit 1
  fi

  python3 - "$EXPECTED_VERSION" <<'PY'
import re
import sys

version = sys.argv[1]
with open("CHANGELOG.md", encoding="utf-8") as f:
    text = f.read()

pattern = rf"^## \[{re.escape(version)}\][^\n]*\n(.*?)(?=^## \[|\Z)"
match = re.search(pattern, text, flags=re.M | re.S)
if not match or not match.group(1).strip():
    print(f"ERROR: CHANGELOG.md is missing a non-empty '## [{version}]' section.", file=sys.stderr)
    sys.exit(1)
print(f"CHANGELOG.md section OK for [{version}] ({len(match.group(1).strip().splitlines())} lines).")
PY

  if git rev-parse -q --verify "refs/tags/v${EXPECTED_VERSION}" >/dev/null; then
    echo "ERROR: Local git tag v${EXPECTED_VERSION} already exists." >&2
    exit 1
  fi
  echo "Tag v${EXPECTED_VERSION} is available."
else
  echo "No --version passed; skipped release tag and CHANGELOG gate."
fi

echo "==> Preflight PASSED"
