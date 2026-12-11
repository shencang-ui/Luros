"""Sync and verify vendored SwiftPM packages in Vendor/packages/ from Package.resolved."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

from .env import ROOT

PACKAGE_RESOLVED = (
    ROOT / "Luros.xcodeproj" / "project.xcworkspace" / "xcshareddata" / "swiftpm" / "Package.resolved"
)
VENDOR_PACKAGES = ROOT / "Vendor" / "packages"


# Upstream packages whose latest Package.resolved pin requires Swift 6.2+
# features (e.g. ~Escapable / unsafe expressions / Span) that Swift 5.10 cannot
# parse, while an earlier semver-compatible release compiles natively on 5.10.
# Vendor/packages/ is gitignored and only used on-device; Mac/CI stays on Package.resolved.
SWIFT510_PIN_OVERRIDES: dict[str, str] = {
    "swift-collections": "1.1.4",
    "swift-nio": "2.82.0",
    "swift-nio-ssl": "2.31.0",
    "swift-nio-http2": "1.36.0",
}


def load_pins() -> list[dict]:
    data = json.loads(PACKAGE_RESOLVED.read_text(encoding="utf-8"))
    return data.get("pins", [])


def _git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=check,
    )


def package_status(pin: dict) -> tuple[str, str]:
    """Return (status, current_rev) for one pin: ok, missing, empty, mismatched."""
    identity = pin["identity"]
    wanted = pin["state"]["revision"]
    dest = VENDOR_PACKAGES / identity
    if not dest.is_dir():
        return "missing", ""
    if not (dest / "Package.swift").is_file() and not list(dest.glob("*.xcframework")):
        return "empty", ""
    if not (dest / ".git").exists():
        return "ok", wanted
    res = _git(dest, "rev-parse", "HEAD", check=False)
    if res.returncode != 0:
        return "empty", ""
    current = res.stdout.strip()
    if current != wanted:
        return "mismatched", current
    return "ok", current


def sync_packages(only: set[str] | None = None, force_update: set[str] | None = None) -> None:
    """Ensure required packages in Package.resolved are checked out under Vendor/packages/."""
    VENDOR_PACKAGES.mkdir(parents=True, exist_ok=True)
    pins = load_pins()
    for pin in pins:
        identity = pin["identity"]
        if only is not None and identity not in only:
            continue
        url = pin["location"]
        wanted = SWIFT510_PIN_OVERRIDES.get(identity, pin["state"]["revision"])
        status, current = package_status(pin)
        if identity in SWIFT510_PIN_OVERRIDES:
            # Resolve override ref cleanly
            pass
        elif status == "ok":
            continue
        elif status == "mismatched" and (force_update is None or identity not in force_update):
            print(f"  [vendor] {identity}: keeping local rev {current[:8]} (pinned {wanted[:8]})")
            continue

        dest = VENDOR_PACKAGES / identity
        print(f"  [vendor] fetching {identity} @ {wanted[:10]} from {url} ...")
        if not (dest / ".git").exists():
            dest.mkdir(parents=True, exist_ok=True)
            _git(dest, "init")
            _git(dest, "remote", "add", "origin", url)
        else:
            # Ensure remote URL matches Package.resolved (e.g. kwwk moved from EYHN to yellowplushq)
            cur_url = _git(dest, "remote", "get-url", "origin", check=False).stdout.strip()
            if cur_url != url:
                _git(dest, "remote", "set-url", "origin", url)
        _git(dest, "fetch", "--depth", "1", "origin", wanted)
        _git(dest, "checkout", "-f", "FETCH_HEAD")
        if (dest / ".gitmodules").is_file():
            print(f"  [vendor] {identity}: initializing git submodules ...")
            _git(dest, "submodule", "update", "--init", "--recursive", "--depth", "1")
        print(f"  [vendor] {identity}: ready at {wanted[:10]}")


def report_status() -> list[tuple[str, str, str, str]]:
    rows = []
    for pin in load_pins():
        ident = pin["identity"]
        wanted = pin["state"]["revision"]
        status, cur = package_status(pin)
        rows.append((ident, status, cur[:10], wanted[:10]))
    return rows
