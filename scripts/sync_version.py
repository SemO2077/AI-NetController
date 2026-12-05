#!/usr/bin/env python3
"""
AI NetController — Single Source of Truth Version Synchronizer
==============================================================
Reads root `VERSION.json` and synchronizes version metadata & generated constants across:
  1. package.json
  2. package-lock.json (root + packages[""])
  3. apps/mobile/pubspec.yaml (version line only)
  4. agent/version_info.txt
  5. agent/app_manifest.xml
  6. agent/AppxManifest.xml
  7. agent/_version.py (generated)
  8. apps/web/src/constants/version.ts (generated)
  9. apps/mobile/lib/constants/version.dart (generated)

Usage:
  python scripts/sync_version.py          # Apply updates
  python scripts/sync_version.py --check  # CI drift gate (exits 1 if any file differs)
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Dict, List, Tuple

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import (
    VERSION_FILE,
    atomic_write_text,
    format_beta_label,
    load_version_manifest,
    version_name_and_code,
)

SEMVER_RE = re.compile(r"^([0-9]+)\.([0-9]+)\.([0-9]+)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$")


def _read_with_eol(path: Path) -> Tuple[str, str]:
    raw = path.read_bytes()
    eol = "\r\n" if b"\r\n" in raw else "\n"
    text = raw.decode("utf-8").replace("\r\n", "\n")
    return text, eol


def _write_preserving_eol(path: Path, text: str, eol: str) -> None:
    normalized = text.replace("\r\n", "\n")
    if eol == "\r\n":
        payload = normalized.replace("\n", "\r\n").encode("utf-8")
        from scripts._release_common import atomic_write_bytes

        atomic_write_bytes(path, payload)
    else:
        atomic_write_text(path, normalized, encoding="utf-8")


def _parse_version_manifest() -> Dict:
    if not VERSION_FILE.is_file():
        raise FileNotFoundError(f"Missing root VERSION.json at {VERSION_FILE}")
    data = load_version_manifest()
    semver = str(data.get("semver", "")).strip()
    m = SEMVER_RE.match(semver)
    if not m:
        raise ValueError(f"Invalid semver in VERSION.json: {semver!r}")
    major, minor, patch = int(m.group(1)), int(m.group(2)), int(m.group(3))
    expected_name, expected_code = version_name_and_code(f"v{semver}")
    android_code = int(data.get("androidVersionCode", expected_code))
    if android_code != expected_code:
        raise ValueError(
            f"VERSION.json androidVersionCode={android_code} does not match "
            f"formula major*1_000_000 + minor*1_000 + patch = {expected_code}"
        )
    return {
        "semver": semver,
        "tag": f"v{semver}",
        "major": major,
        "minor": minor,
        "patch": patch,
        "label": str(data.get("label") or expected_name),
        "beta_label": format_beta_label(f"v{semver}"),
        "androidVersionCode": android_code,
        "protocolVersion": int(data.get("protocolVersion", 3)),
        "minCompatibleClient": str(data.get("minCompatibleClient", semver)),
        "minCompatibleAgent": str(data.get("minCompatibleAgent", semver)),
        "channel": str(data.get("channel", "beta")),
        "pubkeyB64": str(data.get("releaseManifestEd25519PubkeyB64", "")),
        "quad": f"{major}.{minor}.{patch}.0",
        "quad_tuple": f"({major}, {minor}, {patch}, 0)",
    }


def _render_package_json(path: Path, meta: Dict) -> Tuple[str, str]:
    text, eol = _read_with_eol(path)
    obj = json.loads(text)
    obj["version"] = meta["semver"]
    desc = str(obj.get("description", ""))
    if desc:
        updated_desc = re.sub(
            r"\((?:Beta\s+[0-9]+\.[0-9]+\.[0-9]+|v?[0-9]+\.[0-9]+\.[0-9]+[^)]*)\)\s*$",
            f"({meta['beta_label']})",
            desc,
        )
        obj["description"] = updated_desc
    return json.dumps(obj, indent=2, ensure_ascii=False) + "\n", eol


def _render_package_lock_json(path: Path, meta: Dict) -> Tuple[str, str]:
    text, eol = _read_with_eol(path)
    obj = json.loads(text)
    obj["version"] = meta["semver"]
    packages = obj.get("packages")
    if isinstance(packages, dict) and isinstance(packages.get(""), dict):
        packages[""]["version"] = meta["semver"]
    return json.dumps(obj, indent=2, ensure_ascii=False) + "\n", eol


def _render_pubspec_yaml(path: Path, meta: Dict) -> Tuple[str, str]:
    text, eol = _read_with_eol(path)
    target_line = f"version: {meta['semver']}+{meta['androidVersionCode']}"
    updated, count = re.subn(r"^version:\s*.*$", target_line, text, count=1, flags=re.MULTILINE)
    if count != 1:
        raise ValueError(f"Could not locate `version:` line in {path}")
    return updated, eol


def _render_version_info_txt(path: Path, meta: Dict) -> Tuple[str, str]:
    text, eol = _read_with_eol(path)
    quad = meta["quad"]
    quad_tuple = meta["quad_tuple"]
    if meta["major"] == 0:
        desc_ver = f"v0.{meta['minor']:02d}.{meta['patch']:02d} Beta"
    else:
        desc_ver = meta["tag"]
    updated = re.sub(r"filevers=\([^)]+\)", f"filevers={quad_tuple}", text)
    updated = re.sub(r"prodvers=\([^)]+\)", f"prodvers={quad_tuple}", updated)
    updated = re.sub(
        r"StringStruct\('FileDescription',\s*'[^']*'\)",
        f"StringStruct('FileDescription', 'AI NetController Host Agent Daemon ({desc_ver})')",
        updated,
    )
    updated = re.sub(
        r"StringStruct\('FileVersion',\s*'[^']*'\)",
        f"StringStruct('FileVersion', '{quad}')",
        updated,
    )
    updated = re.sub(
        r"StringStruct\('ProductVersion',\s*'[^']*'\)",
        f"StringStruct('ProductVersion', '{quad}')",
        updated,
    )
    return updated, eol


def _render_app_manifest_xml(path: Path, meta: Dict) -> Tuple[str, str]:
    text, eol = _read_with_eol(path)
    updated, count = re.subn(
        r'(<assemblyIdentity\b[^>]*?\bversion=")[^"]*(")',
        rf'\g<1>{meta["quad"]}\g<2>',
        text,
        count=1,
        flags=re.DOTALL,
    )
    if count != 1:
        raise ValueError(f"Could not locate <assemblyIdentity version=...> in {path}")
    return updated, eol


def _render_appx_manifest_xml(path: Path, meta: Dict) -> Tuple[str, str]:
    text, eol = _read_with_eol(path)
    updated, count = re.subn(
        r'(<Identity\b[^>]*?\bVersion=")[^"]*(")',
        rf'\g<1>{meta["quad"]}\g<2>',
        text,
        count=1,
        flags=re.DOTALL,
    )
    if count != 1:
        raise ValueError(f"Could not locate <Identity Version=...> in {path}")
    return updated, eol


def _render_agent_version_py(meta: Dict) -> Tuple[str, str]:
    content = (
        "# GENERATED FILE - DO NOT EDIT MANUALLY. Run `python scripts/sync_version.py`.\n"
        f'APP_VERSION = {json.dumps(meta["semver"])}\n'
        f'APP_VERSION_TAG = {json.dumps(meta["tag"])}\n'
        f'APP_VERSION_LABEL = {json.dumps(meta["beta_label"])}\n'
        f'APP_VERSION_BETA_SHORT = {json.dumps(meta["label"])}\n'
        f'ANDROID_VERSION_CODE = {meta["androidVersionCode"]}\n'
        f'PROTOCOL_VERSION = {meta["protocolVersion"]}\n'
        f'MIN_COMPATIBLE_CLIENT = {json.dumps(meta["minCompatibleClient"])}\n'
        f'MIN_COMPATIBLE_AGENT = {json.dumps(meta["minCompatibleAgent"])}\n'
        f'RELEASE_CHANNEL = {json.dumps(meta["channel"])}\n'
        f'RELEASE_MANIFEST_ED25519_PUBKEY_B64 = {json.dumps(meta["pubkeyB64"])}\n'
    )
    return content, "\n"


def _render_web_version_ts(meta: Dict) -> Tuple[str, str]:
    content = (
        "// GENERATED FILE - DO NOT EDIT MANUALLY. Run `python scripts/sync_version.py`.\n"
        f"export const APP_VERSION = '{meta['semver']}';\n"
        "export const APP_VERSION_TAG = `v${APP_VERSION}`;\n"
        f"export const APP_VERSION_LABEL = '{meta['beta_label']}';\n"
        f"export const APP_VERSION_BETA_SHORT = '{meta['label']}';\n"
        f"export const PROTOCOL_VERSION = {meta['protocolVersion']};\n"
        f"export const MIN_COMPATIBLE_CLIENT = '{meta['minCompatibleClient']}';\n"
        f"export const MIN_COMPATIBLE_AGENT = '{meta['minCompatibleAgent']}';\n"
        f"export const RELEASE_CHANNEL = '{meta['channel']}';\n"
        f"export const RELEASE_MANIFEST_ED25519_PUBKEY_B64 = '{meta['pubkeyB64']}';\n"
        "\n"
        "export const RELEASE_BASE_URL = `/releases/${APP_VERSION_TAG}`;\n"
        "export const WIN_EXE_FILENAME = `AI_NetController_HostAgent_${APP_VERSION_TAG}_win64.exe`;\n"
        "export const WIN_ZIP_FILENAME = `AI_NetController_HostAgent_${APP_VERSION_TAG}_win64_portable.zip`;\n"
        "export const APK_ARM64_FILENAME = `AI_NetController_${APP_VERSION_TAG}_arm64-v8a.apk`;\n"
        "export const APK_UNIV_FILENAME = `AI_NetController_${APP_VERSION_TAG}.apk`;\n"
        "\n"
        "export const WIN_EXE_URL = `${RELEASE_BASE_URL}/${WIN_EXE_FILENAME}`;\n"
        "export const WIN_ZIP_URL = `${RELEASE_BASE_URL}/${WIN_ZIP_FILENAME}`;\n"
        "export const APK_ARM64_URL = `${RELEASE_BASE_URL}/${APK_ARM64_FILENAME}`;\n"
        "export const APK_UNIV_URL = `${RELEASE_BASE_URL}/${APK_UNIV_FILENAME}`;\n"
        "export const RELEASE_MANIFEST_URL = `${RELEASE_BASE_URL}/RELEASE_MANIFEST.json`;\n"
        "export const GITHUB_RELEASES_TAG_URL = `https://github.com/SemO2077/AI-NetController/releases/tag/${APP_VERSION_TAG}`;\n"
    )
    return content, "\n"


def _render_mobile_version_dart(meta: Dict) -> Tuple[str, str]:
    content = (
        "// GENERATED FILE - DO NOT EDIT MANUALLY. Run `python scripts/sync_version.py`.\n"
        "// ignore_for_file: constant_identifier_names\n"
        "\n"
        f"const String kAppVersion = '{meta['semver']}';\n"
        f"const String kAppVersionTag = '{meta['tag']}';\n"
        f"const String kAppVersionLabel = '{meta['beta_label']}';\n"
        f"const String kAppVersionBetaShort = '{meta['label']}';\n"
        f"const int kAndroidVersionCode = {meta['androidVersionCode']};\n"
        f"const int kProtocolVersion = {meta['protocolVersion']};\n"
        f"const String kMinCompatibleClient = '{meta['minCompatibleClient']}';\n"
        f"const String kMinCompatibleAgent = '{meta['minCompatibleAgent']}';\n"
        f"const String kReleaseChannel = '{meta['channel']}';\n"
        f"const String RELEASE_MANIFEST_ED25519_PUBKEY_B64 = '{meta['pubkeyB64']}';\n"
    )
    return content, "\n"


def sync_all(*, check_only: bool = False) -> Tuple[bool, List[str]]:
    meta = _parse_version_manifest()

    targets: List[Tuple[Path, Tuple[str, str]]] = [
        (ROOT_DIR / "package.json", _render_package_json(ROOT_DIR / "package.json", meta)),
        (ROOT_DIR / "package-lock.json", _render_package_lock_json(ROOT_DIR / "package-lock.json", meta)),
        (ROOT_DIR / "apps" / "mobile" / "pubspec.yaml", _render_pubspec_yaml(ROOT_DIR / "apps" / "mobile" / "pubspec.yaml", meta)),
        (ROOT_DIR / "agent" / "version_info.txt", _render_version_info_txt(ROOT_DIR / "agent" / "version_info.txt", meta)),
        (ROOT_DIR / "agent" / "app_manifest.xml", _render_app_manifest_xml(ROOT_DIR / "agent" / "app_manifest.xml", meta)),
        (ROOT_DIR / "agent" / "AppxManifest.xml", _render_appx_manifest_xml(ROOT_DIR / "agent" / "AppxManifest.xml", meta)),
        (ROOT_DIR / "agent" / "_version.py", _render_agent_version_py(meta)),
        (ROOT_DIR / "apps" / "web" / "src" / "constants" / "version.ts", _render_web_version_ts(meta)),
        (ROOT_DIR / "apps" / "mobile" / "lib" / "constants" / "version.dart", _render_mobile_version_dart(meta)),
    ]

    changed_or_drifted: List[str] = []
    for path, (expected_text, eol) in targets:
        rel = path.relative_to(ROOT_DIR).as_posix()
        current_text = path.read_text(encoding="utf-8").replace("\r\n", "\n") if path.is_file() else None
        if current_text != expected_text:
            changed_or_drifted.append(rel)
            if not check_only:
                _write_preserving_eol(path, expected_text, eol)

    if check_only:
        if changed_or_drifted:
            print(f"[DRIFT] {len(changed_or_drifted)} file(s) out of sync with VERSION.json ({meta['semver']}):", file=sys.stderr)
            for rel in changed_or_drifted:
                print(f"  - {rel}", file=sys.stderr)
            print("Run: python scripts/sync_version.py", file=sys.stderr)
            return False, changed_or_drifted
        print(f"[OK] All {len(targets)} versioned files match VERSION.json ({meta['semver']}).")
        return True, []

    if changed_or_drifted:
        print(f"[OK] Synchronized {len(changed_or_drifted)} file(s) to VERSION.json ({meta['semver']}):")
        for rel in changed_or_drifted:
            print(f"  - {rel}")
    else:
        print(f"[OK] All {len(targets)} versioned files already in sync with VERSION.json ({meta['semver']}).")
    return True, changed_or_drifted


def main() -> int:
    parser = argparse.ArgumentParser(description="Synchronize repository versions from VERSION.json")
    parser.add_argument("--check", action="store_true", help="Verify zero version drift without modifying files")
    args = parser.parse_args()
    try:
        ok, _ = sync_all(check_only=args.check)
    except Exception as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 2
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
