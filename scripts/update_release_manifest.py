#!/usr/bin/env python3
"""
AI NetController - Release Manifest & SHA-256 Checksum Generator
Regenerates public/releases/<tag>/SHA256SUMS.txt and RELEASE_MANIFEST.json atomically.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Tuple

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import (
    atomic_write_text,
    format_beta_label,
    format_size,
    get_release_tag,
    resolve_release_dir,
    sha256_file,
)


def artifact_specs_for_tag(rel_tag: str) -> List[Tuple[str, str, str]]:
    return [
        (
            f"AI_NetController_HostAgent_{rel_tag}_win64.exe",
            "Windows 10/11 x64 (Standalone Host Agent .EXE)",
            "exe",
        ),
        (
            f"AI_NetController_HostAgent_{rel_tag}_win64_portable.zip",
            "Windows Signed --onedir Bundle + Source & MSIX Manifest (.ZIP)",
            "zip",
        ),
        (
            f"AI_NetController_{rel_tag}_arm64-v8a.apk",
            "Android 10\u201315 arm64-v8a (Mobile Companion .APK)",
            "apk",
        ),
        (
            f"AI_NetController_{rel_tag}.apk",
            "Android Universal (Mobile Companion .APK)",
            "apk",
        ),
    ]


def update_manifest(rel_tag: str) -> Dict:
    rel_dir = resolve_release_dir(rel_tag)
    rel_dir.mkdir(parents=True, exist_ok=True)

    arm64_apk = rel_dir / f"AI_NetController_{rel_tag}_arm64-v8a.apk"
    univ_apk = rel_dir / f"AI_NetController_{rel_tag}.apk"
    if arm64_apk.is_file() and not univ_apk.is_file():
        print(
            f"[WARN] Universal APK missing ({univ_apk.name}); "
            "not aliasing arm64-v8a split APK to avoid mislabeling ABI coverage."
        )

    patch_notes_src = ROOT_DIR / "PATCH_NOTES.md"
    patch_notes_dst = rel_dir / "PATCH_NOTES.md"
    if patch_notes_src.is_file() and (rel_tag == get_release_tag() or not patch_notes_dst.exists()):
        shutil.copy2(patch_notes_src, patch_notes_dst)

    artifacts = []
    sums_lines = []

    for fname, plat, kind in artifact_specs_for_tag(rel_tag):
        fpath = rel_dir / fname
        if not fpath.is_file():
            continue
        size_bytes = fpath.stat().st_size
        digest = sha256_file(fpath)
        sums_lines.append(f"{digest}  {fname}")
        artifacts.append(
            {
                "filename": fname,
                "kind": kind,
                "platform": plat,
                "sizeBytes": size_bytes,
                "sizeFormatted": format_size(size_bytes),
                "sha256": digest,
                "downloadUrl": f"/releases/{rel_tag}/{fname}",
            }
        )

    sums_path = rel_dir / "SHA256SUMS.txt"
    atomic_write_text(sums_path, "\n".join(sums_lines) + ("\n" if sums_lines else ""))

    manifest_data = {
        "version": rel_tag,
        "tag": rel_tag,
        "releaseName": f"AI NetController {rel_tag} ({format_beta_label(rel_tag)})",
        "publishedAt": datetime.now(timezone.utc).isoformat(),
        "artifacts": artifacts,
    }

    manifest_path = rel_dir / "RELEASE_MANIFEST.json"
    atomic_write_text(manifest_path, json.dumps(manifest_data, indent=2) + "\n")

    print("[SUCCESS] Checksums and manifest regenerated:")
    for a in artifacts:
        print(f"  {a['filename']}: {a['sizeFormatted']} (SHA-256: {a['sha256'][:16]}...)")
    return manifest_data


def main() -> None:
    parser = argparse.ArgumentParser(description="Regenerate SHA256SUMS.txt and RELEASE_MANIFEST.json")
    parser.add_argument("--tag", default=None, help="Target release tag (defaults to package.json version)")
    args = parser.parse_args()
    rel_tag = args.tag or get_release_tag()
    try:
        update_manifest(rel_tag)
    except ValueError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
