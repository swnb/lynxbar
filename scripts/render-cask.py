#!/usr/bin/env python3
"""Render and validate the LynxBar Homebrew Cask definition."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile

DEFAULT_REPO = "swnb/lynxbar"
VERSION_RE = re.compile(r"\d+\.\d+\.\d+")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
REPO_RE = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
EXISTING_VERSION_RE = re.compile(r'^\s*version\s+"(\d+\.\d+\.\d+)"\s*$', re.MULTILINE)
SUMS_LINE_RE = re.compile(r"^(\S+)(?:  | \*)(.+)$")


@dataclass(frozen=True)
class CaskSpec:
    """Validated inputs required to render the LynxBar Homebrew Cask."""

    version: str
    sha256: str
    signed: bool
    repo: str = DEFAULT_REPO

    def __post_init__(self) -> None:
        """Enforce strict format invariants on version, sha256, and repo."""
        if not VERSION_RE.fullmatch(self.version):
            raise ValueError(
                f"Invalid version {self.version!r}: expected strict SemVer MAJOR.MINOR.PATCH."
            )
        if not SHA256_RE.fullmatch(self.sha256):
            raise ValueError(
                f"Invalid sha256 {self.sha256!r}: expected 64 lowercase hexadecimal characters."
            )
        if not REPO_RE.fullmatch(self.repo):
            raise ValueError(
                f"Invalid repo {self.repo!r}: expected OWNER/REPO with [A-Za-z0-9_.-] characters."
            )


def normalize_version(raw: str) -> str:
    """Strip a single optional leading 'v' and validate strict MAJOR.MINOR.PATCH SemVer."""
    normalized = raw[1:] if raw.startswith("v") else raw
    if not VERSION_RE.fullmatch(normalized):
        raise ValueError(
            f"Invalid version {raw!r}: expected strict SemVer MAJOR.MINOR.PATCH (no prerelease suffix)."
        )
    return normalized


def parse_semver_tuple(version: str) -> tuple[int, int, int]:
    """Convert a validated MAJOR.MINOR.PATCH string into a comparable 3-int tuple."""
    major, minor, patch = version.split(".")
    return (int(major), int(minor), int(patch))


def expected_dmg_filename(version: str, signed: bool) -> str:
    """Return the expected release DMG asset filename for the given version and signing mode."""
    suffix = "" if signed else "-unsigned"
    return f"LynxBar-{version}-universal{suffix}.dmg"


def extract_sha256_from_sums(sums_path: Path, filename: str) -> str:
    """Extract the unique lowercase SHA-256 digest for filename from a SHA256SUMS.txt file."""
    if not sums_path.is_file():
        raise ValueError(f"Checksum file does not exist: {sums_path}")

    matches: list[str] = []
    content = sums_path.read_text(encoding="utf-8")
    for line_number, raw_line in enumerate(content.splitlines(), start=1):
        if not raw_line.strip():
            continue
        match = SUMS_LINE_RE.fullmatch(raw_line)
        if not match:
            raise ValueError(
                f"Malformed checksum line {line_number} in {sums_path}: {raw_line!r}"
            )
        digest, entry_name = match.group(1), match.group(2)
        if entry_name == filename:
            matches.append(digest)

    if not matches:
        raise ValueError(f"Checksum for {filename!r} not found in {sums_path}")
    if len(matches) > 1:
        raise ValueError(
            f"Ambiguous checksum entries for {filename!r} in {sums_path}: found {len(matches)} matches"
        )

    digest = matches[0]
    if not SHA256_RE.fullmatch(digest):
        raise ValueError(
            f"Invalid SHA-256 digest {digest!r} for {filename!r} in {sums_path}: "
            "expected 64 lowercase hexadecimal characters."
        )
    return digest


def render_cask(spec: CaskSpec) -> str:
    """Render the complete Ruby Homebrew Cask definition from a validated CaskSpec.

    Includes ``uninstall quit: "com.swnb.LynxBar"`` so Homebrew quits the running
    menu bar app before replacing it on upgrade/uninstall and reopens it after
    upgrade.
    """
    dmg_suffix = "" if spec.signed else "-unsigned"
    lines = [
        'cask "lynxbar" do',
        f'  version "{spec.version}"',
        f'  sha256 "{spec.sha256}"',
        "",
        f'  url "https://github.com/{spec.repo}/releases/download/v#{{version}}/LynxBar-#{{version}}-universal{dmg_suffix}.dmg"',
        '  name "LynxBar"',
        '  desc "Native, privacy-first macOS menu bar system monitor and AI quota tracker"',
        f'  homepage "https://github.com/{spec.repo}"',
        "",
        "  livecheck do",
        "    url :url",
        "    strategy :github_latest",
        "  end",
        "",
        "  depends_on macos: :sonoma",
        "",
        '  app "LynxBar.app"',
        "",
    ]

    if not spec.signed:
        lines.extend(
            [
                "  postflight do",
                '    system_command "/usr/bin/xattr",',
                '                   args: ["-cr", "#{appdir}/LynxBar.app"]',
                "  end",
                "",
            ]
        )

    lines.extend(
        [
            '  uninstall quit: "com.swnb.LynxBar"',
            "",
            "  zap trash: [",
            '    "~/Library/Application Support/LynxBar",',
            '    "~/Library/Preferences/com.swnb.LynxBar.plist",',
            "  ]",
            "end",
        ]
    )
    return "\n".join(lines) + "\n"


def extract_existing_version(cask_text: str) -> str | None:
    """Extract the SemVer version string from an existing Cask file, or None if absent."""
    match = EXISTING_VERSION_RE.search(cask_text)
    return match.group(1) if match else None


def verify_ruby_syntax(path: Path) -> None:
    """Run 'ruby -c' against path and raise RuntimeError if validation fails."""
    try:
        result = subprocess.run(
            ["ruby", "-c", str(path)],
            capture_output=True,
            text=True,
            check=False,
        )
    except FileNotFoundError as exc:
        raise RuntimeError("Ruby interpreter ('ruby') not found in PATH for --verify-ruby.") from exc

    if result.returncode != 0:
        details = (result.stderr or result.stdout).strip()
        raise RuntimeError(f"Ruby syntax check failed for {path}: {details}")


def verify_rendered_ruby_in_temp(rendered: str) -> None:
    """Validate rendered Ruby content via a temporary file without modifying any target path."""
    tmp_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb",
            prefix=".lynxbar-cask-",
            suffix=".rb",
            delete=False,
        ) as tmp_file:
            tmp_path = Path(tmp_file.name)
            tmp_file.write(rendered.encode("utf-8"))
        verify_ruby_syntax(tmp_path)
    finally:
        if tmp_path is not None and tmp_path.exists():
            tmp_path.unlink()


def write_cask_atomic(output_path: Path, rendered: str, *, verify_ruby: bool) -> bool:
    """Atomically write rendered Cask bytes to output_path if changed, verifying Ruby syntax first.

    Returns True when output_path was created or replaced, and False when already identical.
    """
    rendered_bytes = rendered.encode("utf-8")
    output_path.parent.mkdir(parents=True, exist_ok=True)

    existing_mode: int | None = None
    if output_path.exists():
        existing_bytes = output_path.read_bytes()
        if existing_bytes == rendered_bytes:
            if verify_ruby:
                verify_ruby_syntax(output_path)
            return False
        existing_mode = stat.S_IMODE(output_path.stat().st_mode)

    tmp_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb",
            dir=output_path.parent,
            prefix=f".{output_path.name}.",
            suffix=".tmp",
            delete=False,
        ) as tmp_file:
            tmp_path = Path(tmp_file.name)
            tmp_file.write(rendered_bytes)
            tmp_file.flush()
            os.fsync(tmp_file.fileno())

        os.chmod(tmp_path, existing_mode if existing_mode is not None else 0o644)
        if verify_ruby:
            verify_ruby_syntax(tmp_path)

        os.replace(tmp_path, output_path)
        tmp_path = None
        return True
    finally:
        if tmp_path is not None and tmp_path.exists():
            tmp_path.unlink()


def build_arg_parser() -> argparse.ArgumentParser:
    """Build and return the CLI argument parser for render-cask.py."""
    parser = argparse.ArgumentParser(
        description="Render and validate the LynxBar Homebrew Cask definition."
    )
    parser.add_argument(
        "--version",
        required=True,
        help="Strict SemVer release version (MAJOR.MINOR.PATCH; optional leading 'v' is stripped).",
    )

    checksum_group = parser.add_mutually_exclusive_group(required=True)
    checksum_group.add_argument(
        "--sha256",
        help="64-character lowercase hexadecimal SHA-256 digest of the release DMG.",
    )
    checksum_group.add_argument(
        "--sha256-from-sums",
        type=Path,
        help="Path to SHA256SUMS.txt containing the release DMG checksum.",
    )

    signing_group = parser.add_mutually_exclusive_group()
    signing_group.add_argument(
        "--signed",
        dest="signed",
        action="store_true",
        help="Render a Developer ID signed Cask (-universal.dmg, no postflight xattr step).",
    )
    signing_group.add_argument(
        "--unsigned",
        dest="signed",
        action="store_false",
        help="Render an unsigned Cask (-universal-unsigned.dmg with postflight xattr -cr). Default.",
    )
    parser.set_defaults(signed=False)

    parser.add_argument(
        "--repo",
        default=DEFAULT_REPO,
        help=f"GitHub repository slug in OWNER/REPO format (default: {DEFAULT_REPO}).",
    )
    parser.add_argument(
        "--output",
        type=Path,
        help="Output file path to update atomically. Prints rendered Cask to stdout if omitted.",
    )
    parser.add_argument(
        "--verify-ruby",
        action="store_true",
        help="Validate rendered output with 'ruby -c' before replacing --output.",
    )

    downgrade_group = parser.add_mutually_exclusive_group()
    downgrade_group.add_argument(
        "--skip-if-older",
        action="store_true",
        help="Exit 0 without modifying --output if its current version is strictly greater.",
    )
    downgrade_group.add_argument(
        "--allow-downgrade",
        action="store_true",
        help="Permit overwriting --output with a strictly older version.",
    )

    parser.add_argument(
        "--print-sha256",
        action="store_true",
        help="Print the resolved 64-character lowercase SHA-256 digest to stdout.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    """Parse CLI arguments, validate inputs, render the Cask, and apply requested output actions."""
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    try:
        version = normalize_version(args.version)
        if args.sha256 is not None:
            sha256 = args.sha256
        else:
            dmg_name = expected_dmg_filename(version, args.signed)
            sha256 = extract_sha256_from_sums(args.sha256_from_sums, dmg_name)

        spec = CaskSpec(
            version=version,
            sha256=sha256,
            signed=args.signed,
            repo=args.repo,
        )
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    rendered = render_cask(spec)

    if args.output is not None:
        if args.output.exists():
            existing_text = args.output.read_text(encoding="utf-8")
            existing_version = extract_existing_version(existing_text)
            if existing_version is not None and (
                parse_semver_tuple(spec.version) < parse_semver_tuple(existing_version)
            ):
                if args.skip_if_older:
                    print(
                        f"Skipping {args.output}: existing version {existing_version} "
                        f"is newer than target {spec.version}.",
                        file=sys.stderr,
                    )
                    return 0
                if not args.allow_downgrade:
                    print(
                        f"error: Refusing to downgrade {args.output} from {existing_version} "
                        f"to {spec.version}. Pass --allow-downgrade or --skip-if-older.",
                        file=sys.stderr,
                    )
                    return 1

        try:
            write_cask_atomic(args.output, rendered, verify_ruby=args.verify_ruby)
        except (OSError, RuntimeError) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1

        if args.print_sha256:
            print(spec.sha256)
        return 0

    if args.verify_ruby:
        try:
            verify_rendered_ruby_in_temp(rendered)
        except (OSError, RuntimeError) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1

    if args.print_sha256:
        print(spec.sha256)
    else:
        sys.stdout.write(rendered)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
