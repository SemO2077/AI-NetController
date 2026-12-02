#!/usr/bin/env python3
"""
Shared version, validation, hashing, and atomic I/O helpers for repository scripts.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import tempfile
import urllib.parse
from pathlib import Path
from typing import Dict, List, Optional, Tuple

ROOT_DIR = Path(__file__).resolve().parent.parent
RELEASES_ROOT = ROOT_DIR / "public" / "releases"
SEMVER_TAG_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$")
GITHUB_REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")


def get_release_tag(default: str = "v0.110.0") -> str:
    """Read package.json version and normalize to a leading-'v' tag."""
    pkg_json = ROOT_DIR / "package.json"
    if pkg_json.is_file():
        try:
            with pkg_json.open("r", encoding="utf-8") as fh:
                ver = str(json.load(fh).get("version", "")).strip()
            if ver:
                tag = ver if ver.startswith("v") else f"v{ver}"
                if SEMVER_TAG_RE.match(tag):
                    return tag
        except (OSError, ValueError, TypeError):
            pass
    return default


def validate_release_tag(tag: str) -> str:
    """Validate a release tag against strict semver format to prevent path traversal."""
    cleaned = str(tag or "").strip()
    if not SEMVER_TAG_RE.match(cleaned):
        raise ValueError(f"Invalid release tag format (expected vX.Y.Z): {tag!r}")
    return cleaned


def resolve_release_dir(tag: str) -> Path:
    """Resolve public/releases/<tag> and verify strict containment under RELEASES_ROOT."""
    valid_tag = validate_release_tag(tag)
    base = RELEASES_ROOT.resolve()
    target = (base / valid_tag).resolve()
    try:
        target.relative_to(base)
    except ValueError as exc:
        raise ValueError(f"Release path escapes releases root: {target}") from exc
    return target


def format_beta_label(tag: str) -> str:
    """Format e.g. 'v0.100.0' -> 'Beta 0.100.00'."""
    ver = tag.lstrip("v")
    core = ver.split("-", 1)[0]
    parts = [p for p in core.split(".")[:3] if p.isdigit()]
    if len(parts) == 3 and parts[0] == "0":
        return f"Beta 0.{int(parts[1]):02d}.{int(parts[2]):02d}"
    return f"v{ver}"


def version_name_and_code(tag: str) -> Tuple[str, int]:
    """Compute Android versionName and numeric versionCode from a semver tag."""
    ver = tag.lstrip("v")
    core = ver.split("-", 1)[0]
    parts = [int(p) for p in core.split(".")[:3] if p.isdigit()]
    if len(parts) == 3:
        code = parts[0] * 1000 + parts[1] * 10 + parts[2]
        name = f"0.{parts[1]:02d}.{parts[2]:02d}-beta" if parts[0] == 0 else ver
        return name, code
    return ver, 1000


def format_size(size_bytes: int) -> str:
    if size_bytes >= 1024 * 1024:
        return f"{size_bytes / (1024 * 1024):.2f} MB"
    return f"{size_bytes / 1024:.1f} KB"


def sha256_file(path: os.PathLike[str] | str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        while chunk := fh.read(65536):
            h.update(chunk)
    return h.hexdigest()


def parse_version_tuple(label: str) -> Tuple[int, ...]:
    """Extract numeric segments for proper version sorting (e.g., '35.0.0' > '9.0.0')."""
    nums = [int(m) for m in re.findall(r"\d+", label)]
    return tuple(nums) if nums else (0,)


def validate_https_url(url: str, allowed_hosts: Optional[Tuple[str, ...]] = None) -> str:
    """Ensure a URL uses HTTPS (and optionally matches an exact allowed hostname)."""
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme.lower() != "https" or not parsed.hostname:
        raise ValueError(f"Refusing non-HTTPS URL: {url!r}")
    host = parsed.hostname.lower()
    if allowed_hosts is not None and host not in allowed_hosts:
        raise ValueError(f"Host {host!r} is not in allowlist {allowed_hosts}")
    return url


def atomic_write_text(path: os.PathLike[str] | str, content: str, encoding: str = "utf-8") -> None:
    """Write text atomically via temp file in the same directory + os.replace."""
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=str(target.parent))
    try:
        with os.fdopen(fd, "w", encoding=encoding, newline="\n") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, target)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def atomic_write_bytes(path: os.PathLike[str] | str, data: bytes) -> None:
    """Write bytes atomically via temp file in the same directory + os.replace."""
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=str(target.parent))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, target)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def verify_release_checksums(release_dir: Path, filenames: List[str]) -> Tuple[bool, List[str]]:
    """
    Verify binary artifacts against SHA256SUMS.txt before publishing.
    Returns (ok, errors). If SHA256SUMS.txt is absent, fails closed if binary files exist.
    """
    sums_path = release_dir / "SHA256SUMS.txt"
    binary_files = [f for f in filenames if f.endswith((".exe", ".apk", ".zip", ".msix"))]
    if not binary_files:
        return True, []
    if not sums_path.is_file():
        return False, [f"Missing {sums_path.name} for binary verification"]

    expected: Dict[str, str] = {}
    for line in sums_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) == 2 and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0]):
            expected[parts[1].strip().lstrip("*")] = parts[0].lower()

    errors: List[str] = []
    for fname in binary_files:
        fpath = release_dir / fname
        if fname not in expected:
            errors.append(f"No SHA-256 entry in SHA256SUMS.txt for {fname}")
            continue
        actual = sha256_file(fpath).lower()
        if actual != expected[fname]:
            errors.append(
                f"SHA-256 mismatch for {fname}: expected {expected[fname][:16]}..., got {actual[:16]}..."
            )
    return len(errors) == 0, errors
