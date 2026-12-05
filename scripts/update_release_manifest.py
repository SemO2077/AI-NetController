#!/usr/bin/env python3
"""
AI NetController - Release Manifest (Schema v2) & Ed25519 Signature Generator
Regenerates public/releases/<tag>/SHA256SUMS.txt, RELEASE_MANIFEST.json,
and RELEASE_MANIFEST.json.sig atomically.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.parse
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Optional, Tuple

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import (
    atomic_write_text,
    format_beta_label,
    format_size,
    get_keys_dir,
    get_release_tag,
    load_keys_env,
    load_version_manifest,
    parse_version_tuple,
    resolve_release_dir,
    sha256_file,
    version_name_and_code,
)

DEFAULT_GITHUB_REPO = "SemO2077/AI-NetController"
DEFAULT_GITLAB_HOST = "https://gitlab.com"
DEFAULT_GITLAB_PROJECT = "88645417"


def artifact_specs_for_tag(rel_tag: str) -> List[Tuple[str, str, str, str]]:
    """Return (filename, platform_label, kind, abi) tuples for a release tag."""
    return [
        (
            f"AI_NetController_HostAgent_{rel_tag}_win64.exe",
            "Windows 10/11 x64 (Standalone Host Agent .EXE)",
            "exe",
            "x86_64",
        ),
        (
            f"AI_NetController_HostAgent_{rel_tag}_win64_portable.zip",
            "Windows Signed --onedir Bundle + Source & MSIX Manifest (.ZIP)",
            "zip",
            "x86_64",
        ),
        (
            f"AI_NetController_{rel_tag}_arm64-v8a.apk",
            "Android 7-16 arm64-v8a (Mobile Companion .APK)",
            "apk",
            "arm64-v8a",
        ),
        (
            f"AI_NetController_{rel_tag}.apk",
            "Android Universal (Mobile Companion .APK)",
            "apk",
            "universal",
        ),
    ]


def canonical_manifest_bytes(manifest_data: Dict) -> bytes:
    """Serialize manifest deterministically for Ed25519 signing/verification across Python, Node, and Dart."""
    return json.dumps(manifest_data, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("utf-8")


def _find_apksigner() -> Optional[str]:
    direct = shutil.which("apksigner.bat" if os.name == "nt" else "apksigner")
    if direct:
        return direct
    sdk_candidates = [
        os.environ.get("ANDROID_HOME", ""),
        os.environ.get("ANDROID_SDK_ROOT", ""),
        os.path.join(os.environ.get("LOCALAPPDATA", ""), "Android", "Sdk") if os.name == "nt" else "",
        os.path.expanduser("~/Android/Sdk"),
    ]
    exe_name = "apksigner.bat" if os.name == "nt" else "apksigner"
    for sdk in sdk_candidates:
        if not sdk:
            continue
        bt_root = Path(sdk) / "build-tools"
        if not bt_root.is_dir():
            continue
        for ver_dir in sorted(bt_root.iterdir(), key=lambda p: parse_version_tuple(p.name), reverse=True):
            cand = ver_dir / exe_name
            if cand.is_file():
                return str(cand)
    return None


def _extract_apk_cert_sha256(apk_path: Path) -> str:
    apksigner = _find_apksigner()
    if apksigner and apk_path.is_file():
        try:
            res = subprocess.run(
                [apksigner, "verify", "--print-certs", str(apk_path)],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            if res.returncode == 0:
                m = re.search(r"certificate SHA-256 digest:\s*([0-9a-fA-F]{64})", res.stdout or "")
                if m:
                    return m.group(1).lower()
        except (OSError, subprocess.SubprocessError):
            pass
    return ""


def _resolve_android_cert_sha256(rel_dir: Path, rel_tag: str, explicit_sha256: str = "") -> str:
    if explicit_sha256.strip():
        return explicit_sha256.strip().lower()
    env_sha = os.environ.get("AI_ANDROID_CERT_SHA256", "").strip()
    if env_sha:
        return env_sha.lower()

    for cand_name in (f"AI_NetController_{rel_tag}_arm64-v8a.apk", f"AI_NetController_{rel_tag}.apk"):
        cand = rel_dir / cand_name
        if cand.is_file():
            extracted = _extract_apk_cert_sha256(cand)
            if extracted:
                return extracted

    keys_env = load_keys_env()
    if keys_env.get("AI_ANDROID_CERT_SHA256"):
        return keys_env["AI_ANDROID_CERT_SHA256"].strip().lower()
    return ""


def _load_ed25519_private_key(explicit_key_path: Optional[Path] = None):
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

    def _parse_key_bytes(raw: bytes) -> Ed25519PrivateKey:
        stripped = raw.strip()
        if stripped.startswith(b"-----BEGIN"):
            loaded = serialization.load_pem_private_key(stripped, password=None)
            if not isinstance(loaded, Ed25519PrivateKey):
                raise TypeError("PEM key is not an Ed25519 private key")
            return loaded
        if len(raw) == 32:
            return Ed25519PrivateKey.from_private_bytes(raw)
        if len(raw) == 64:
            return Ed25519PrivateKey.from_private_bytes(raw[:32])
        raise ValueError(f"Unsupported Ed25519 private key format (length={len(raw)})")

    if explicit_key_path is not None:
        return _parse_key_bytes(explicit_key_path.read_bytes())

    key_b64 = os.environ.get("AI_MANIFEST_ED25519_KEY_B64", "").strip()
    if key_b64:
        decoded = base64.b64decode(key_b64)
        return _parse_key_bytes(decoded)

    env_path = os.environ.get("AI_MANIFEST_ED25519_KEY", "").strip()
    if env_path and Path(env_path).is_file():
        return _parse_key_bytes(Path(env_path).read_bytes())

    keys_dir = get_keys_dir()
    keys_env = load_keys_env(keys_dir)
    for cand_str in (keys_env.get("AI_MANIFEST_ED25519_KEY", ""), str(keys_dir / "release_manifest_ed25519.key")):
        if cand_str and Path(cand_str).is_file():
            return _parse_key_bytes(Path(cand_str).read_bytes())

    return None


def sign_manifest(
    manifest_data: Dict,
    sig_path: Path,
    *,
    ed25519_key_path: Optional[Path] = None,
    require_signature: bool = False,
) -> Optional[str]:
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

    priv_key = _load_ed25519_private_key(ed25519_key_path)
    if priv_key is None:
        msg = "Ed25519 manifest signing key not found; RELEASE_MANIFEST.json.sig was not written."
        if require_signature:
            raise RuntimeError(msg)
        print(f"[WARN] {msg}")
        return None

    payload = canonical_manifest_bytes(manifest_data)
    sig_bytes = priv_key.sign(payload)
    sig_b64 = base64.b64encode(sig_bytes).decode("ascii")

    version_meta = load_version_manifest()
    expected_pub_b64 = str(version_meta.get("releaseManifestEd25519PubkeyB64", "")).strip()
    if expected_pub_b64:
        pub = Ed25519PublicKey.from_public_bytes(base64.b64decode(expected_pub_b64))
        pub.verify(sig_bytes, payload)
    else:
        raw_pub = priv_key.public_key().public_bytes(
            encoding=serialization.Encoding.Raw,
            format=serialization.PublicFormat.Raw,
        )
        expected_pub_b64 = base64.b64encode(raw_pub).decode("ascii")

    atomic_write_text(sig_path, sig_b64 + "\n")
    print(f"[OK] Signed {sig_path.name} with Ed25519 (pubkey={expected_pub_b64[:12]}...)")
    return sig_b64


def update_manifest(
    rel_tag: str,
    *,
    android_cert_sha256: str = "",
    ed25519_key_path: Optional[Path] = None,
    require_signature: bool = False,
    published_at: str = "",
) -> Dict:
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

    version_meta = load_version_manifest()
    semver = rel_tag.lstrip("v")
    _ver_name, ver_code = version_name_and_code(rel_tag)
    if str(version_meta.get("semver", "")).strip() == semver and version_meta.get("androidVersionCode"):
        ver_code = int(version_meta["androidVersionCode"])

    github_repo = os.environ.get("GITHUB_REPOSITORY", DEFAULT_GITHUB_REPO).strip() or DEFAULT_GITHUB_REPO
    gitlab_host = (os.environ.get("CI_SERVER_URL", DEFAULT_GITLAB_HOST).strip() or DEFAULT_GITLAB_HOST).rstrip("/")
    gitlab_project = str(os.environ.get("CI_PROJECT_ID", DEFAULT_GITLAB_PROJECT).strip() or DEFAULT_GITLAB_PROJECT)
    encoded_project = urllib.parse.quote(gitlab_project, safe="")
    encoded_tag = urllib.parse.quote(rel_tag, safe="")

    github_base = f"https://github.com/{github_repo}/releases/download/{encoded_tag}"
    gitlab_base = f"{gitlab_host}/api/v4/projects/{encoded_project}/packages/generic/ainetcontroller/{encoded_tag}"
    local_base = f"/releases/{rel_tag}"

    artifacts = []
    sums_lines = []

    for fname, plat, kind, abi in artifact_specs_for_tag(rel_tag):
        fpath = rel_dir / fname
        if not fpath.is_file():
            continue
        size_bytes = fpath.stat().st_size
        digest = sha256_file(fpath)
        sums_lines.append(f"{digest}  {fname}")
        encoded_fname = urllib.parse.quote(fname, safe="")
        artifacts.append(
            {
                "filename": fname,
                "kind": kind,
                "abi": abi,
                "platform": plat,
                "sizeBytes": size_bytes,
                "sizeFormatted": format_size(size_bytes),
                "sha256": digest,
                "downloadUrl": f"{local_base}/{fname}",
                "mirrors": {
                    "github": f"{github_base}/{encoded_fname}",
                    "gitlab": f"{gitlab_base}/{encoded_fname}",
                    "local": f"{local_base}/{fname}",
                },
            }
        )

    sums_path = rel_dir / "SHA256SUMS.txt"
    atomic_write_text(sums_path, "\n".join(sums_lines) + ("\n" if sums_lines else ""))

    cert_sha256 = _resolve_android_cert_sha256(rel_dir, rel_tag, android_cert_sha256)
    manifest_data = {
        "schemaVersion": 2,
        "version": semver,
        "tag": rel_tag,
        "releaseName": f"AI NetController {rel_tag} ({format_beta_label(rel_tag)})",
        "channel": str(version_meta.get("channel") or ("beta" if "beta" in semver or semver.startswith("0.") else "stable")),
        "protocolVersion": int(version_meta.get("protocolVersion", 3)),
        "minCompatibleClient": str(version_meta.get("minCompatibleClient", semver)),
        "minCompatibleAgent": str(version_meta.get("minCompatibleAgent", semver)),
        "androidVersionCode": ver_code,
        "androidCertSha256": cert_sha256,
        "publishedAt": published_at or datetime.now(timezone.utc).isoformat(),
        "mirrors": {
            "github": github_base,
            "gitlab": gitlab_base,
            "local": local_base,
        },
        "artifacts": artifacts,
    }

    manifest_path = rel_dir / "RELEASE_MANIFEST.json"
    atomic_write_text(manifest_path, json.dumps(manifest_data, indent=2, sort_keys=True) + "\n")
    sign_manifest(
        manifest_data,
        rel_dir / "RELEASE_MANIFEST.json.sig",
        ed25519_key_path=ed25519_key_path,
        require_signature=require_signature,
    )

    print("[SUCCESS] Checksums and schema-v2 manifest regenerated:")
    for a in artifacts:
        print(f"  {a['filename']}: {a['sizeFormatted']} [{a['abi']}] (SHA-256: {a['sha256'][:16]}...)")
    return manifest_data


def main() -> None:
    parser = argparse.ArgumentParser(description="Regenerate SHA256SUMS.txt, schema-v2 RELEASE_MANIFEST.json, and .sig")
    parser.add_argument("--tag", default=None, help="Target release tag (defaults to VERSION.json)")
    parser.add_argument("--android-cert-sha256", default="", help="Override Android signing certificate SHA-256")
    parser.add_argument("--ed25519-key", type=Path, default=None, help="Path to Ed25519 private key")
    parser.add_argument(
        "--require-signature",
        action="store_true",
        help="Fail closed if Ed25519 signing key is missing",
    )
    args = parser.parse_args()
    rel_tag = args.tag or get_release_tag()
    try:
        update_manifest(
            rel_tag,
            android_cert_sha256=args.android_cert_sha256,
            ed25519_key_path=args.ed25519_key,
            require_signature=args.require_signature,
        )
    except Exception as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
