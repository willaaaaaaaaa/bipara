#!/usr/bin/env python3
"""Render a Homebrew Cask (Casks/bipara.rb) from verified GitHub Release DMG SHA-256 digests."""

from __future__ import annotations

import argparse
import contextlib
import os
from pathlib import Path
import re
import sys
import tempfile

if sys.version_info < (3, 12):
    raise SystemExit("render_homebrew_cask: Python 3.12 or newer is required")

DEFAULT_OWNER = "willaaaaaaaaa"
DEFAULT_REPO = "bipara"

VERSION_PATTERN = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
SHA256_PATTERN = re.compile(r"[0-9a-fA-F]{64}")
IDENTIFIER_PATTERN = re.compile(r"[A-Za-z0-9_.-]+")

AD_HOC_CAVEATS = """\
  caveats <<~EOS
    Bipara releases are currently ad-hoc signed and not notarized by Apple.
    On first launch, if macOS blocks the app because it cannot verify the developer,
    open System Settings -> Privacy & Security and click Open Anyway.
  EOS"""


class CaskError(Exception):
    pass


def _validate_version(value: str) -> str:
    if not VERSION_PATTERN.fullmatch(value):
        raise CaskError("version must be strict SemVer MAJOR.MINOR.PATCH without a leading 'v' or prerelease")
    return value


def _validate_sha256(value: str, label: str) -> str:
    if not SHA256_PATTERN.fullmatch(value):
        raise CaskError(f"{label} must be a 64-character hexadecimal SHA-256 digest")
    return value.lower()


def _validate_identifier(value: str, label: str) -> str:
    if value in {".", ".."} or not IDENTIFIER_PATTERN.fullmatch(value):
        raise CaskError(f"{label} must match [A-Za-z0-9_.-]+")
    return value


def render_cask(
    version: str,
    arm64_sha256: str,
    *,
    x86_64_sha256: str | None = None,
    owner: str = DEFAULT_OWNER,
    repo: str = DEFAULT_REPO,
    notarized: bool = False,
) -> str:
    """Render the Homebrew Cask definition as a Ruby string ending in a single newline."""
    clean_version = _validate_version(version)
    clean_arm64_sha = _validate_sha256(arm64_sha256, "--arm64-sha256")
    clean_x86_64_sha = _validate_sha256(x86_64_sha256, "--x86-64-sha256") if x86_64_sha256 is not None else None
    clean_owner = _validate_identifier(owner, "--owner")
    clean_repo = _validate_identifier(repo, "--repo")

    homepage = f"https://github.com/{clean_owner}/{clean_repo}"
    lines = ['cask "bipara" do']

    if clean_x86_64_sha is not None:
        lines.extend([
            '  arch arm: "arm64", intel: "x86_64"',
            "",
            f'  version "{clean_version}"',
            f'  sha256 arm:   "{clean_arm64_sha}",',
            f'         intel: "{clean_x86_64_sha}"',
            "",
            f'  url "{homepage}/releases/download/v#{{version}}/Bipara-#{{version}}-#{{arch}}.dmg"',
        ])
    else:
        lines.extend([
            f'  version "{clean_version}"',
            f'  sha256 "{clean_arm64_sha}"',
            "",
            f'  url "{homepage}/releases/download/v#{{version}}/Bipara-#{{version}}-arm64.dmg"',
        ])

    lines.extend([
        '  name "Bipara"',
        '  desc "LLM-powered English-Chinese translation and bilingual reading app"',
        f'  homepage "{homepage}"',
        "",
    ])

    if clean_x86_64_sha is None:
        lines.append("  depends_on arch: :arm64")
    lines.extend([
        "  depends_on macos: :sonoma",
        "",
        '  app "Bipara.app"',
        "",
        "  zap trash: [",
        '    "~/Library/Caches/dev.bipara.Bipara",',
        '    "~/Library/HTTPStorages/dev.bipara.Bipara",',
        '    "~/Library/Preferences/dev.bipara.Bipara.plist",',
        '    "~/Library/Saved Application State/dev.bipara.Bipara.savedState",',
        "  ]",
    ])

    if not notarized:
        lines.extend(["", AD_HOC_CAVEATS])

    lines.append("end")
    return "\n".join(lines) + "\n"


def write_atomic(output: Path, content: str) -> None:
    output.parent.mkdir(parents=True, exist_ok=True)
    temp_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            newline="\n",
            dir=output.parent,
            prefix=f".{output.name}.",
            suffix=".tmp",
            delete=False,
        ) as handle:
            temp_path = Path(handle.name)
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(temp_path, 0o644)
        os.replace(temp_path, output)
    except BaseException:
        if temp_path is not None:
            with contextlib.suppress(OSError):
                temp_path.unlink()
        raise


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True, help="Strict SemVer MAJOR.MINOR.PATCH release version (no leading 'v')")
    parser.add_argument("--arm64-sha256", required=True, help="64-character hex SHA-256 digest of the Apple silicon DMG")
    parser.add_argument("--x86-64-sha256", default=None, help="Optional 64-character hex SHA-256 digest of the Intel DMG")
    parser.add_argument("--owner", default=DEFAULT_OWNER, help=f"GitHub repository owner (default: {DEFAULT_OWNER})")
    parser.add_argument("--repo", default=DEFAULT_REPO, help=f"GitHub repository name (default: {DEFAULT_REPO})")
    parser.add_argument("--notarized", action="store_true", help="Omit ad-hoc first-launch caveats for notarized releases")
    parser.add_argument("--output", type=Path, default=None, help="Output file path (prints to stdout when omitted)")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        rendered = render_cask(
            args.version,
            args.arm64_sha256,
            x86_64_sha256=args.x86_64_sha256,
            owner=args.owner,
            repo=args.repo,
            notarized=args.notarized,
        )
        if args.output is not None:
            write_atomic(args.output, rendered)
            print(f"Wrote Homebrew Cask: {args.output}")
        else:
            sys.stdout.write(rendered)
    except (CaskError, OSError) as error:
        print(f"render_homebrew_cask: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
