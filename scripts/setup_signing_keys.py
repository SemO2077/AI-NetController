#!/usr/bin/env python3
"""
AI NetController — Persistent Local Signing Key Initializer
===========================================================
Idempotently initializes persistent release/dev signing material outside git under:
  %LOCALAPPDATA%\\AI NetController\\keys\\  (or $XDG_DATA_HOME/AI NetController/keys on POSIX)

Generated files (never committed to git):
  - android_release.p12          (RSA-4096, 30-year validity, APK v2+v3 compatible PKCS#12)
  - windows_dev_codesign.pfx     (RSA-3072 Code Signing, CN=AI NetController)
  - release_manifest_ed25519.key (Ed25519 private key in PKCS#8 PEM)
  - release_manifest_ed25519.pub (Base64-encoded 32-byte raw Ed25519 public key)
  - keys.env                     (Environment variables with restricted NTFS/POSIX ACL)

Also exports ONLY the Ed25519 public key into root VERSION.json (`releaseManifestEd25519PubkeyB64`).
"""

from __future__ import annotations

import argparse
import base64
import datetime
import json
import os
import secrets
import sys
from pathlib import Path
from typing import Dict, Optional, Tuple

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import (
    VERSION_FILE,
    atomic_write_bytes,
    atomic_write_text,
    get_keys_dir,
    load_keys_env,
    load_version_manifest,
)

ANDROID_ALIAS = "ainet_release"
WINDOWS_SUBJECT_CN = "AI NetController"


def _harden_path(path: Path, is_dir: bool = False) -> None:
    """Restrict filesystem ACLs to the current user (+ SYSTEM on Windows)."""
    if os.name == "nt":
        try:
            agent_dir = ROOT_DIR / "agent"
            if str(agent_dir) not in sys.path:
                sys.path.insert(0, str(agent_dir))
            from windows_integration import harden_windows_acl

            if harden_windows_acl(str(path), is_dir=is_dir):
                return
        except Exception:
            pass
    else:
        try:
            os.chmod(path, 0o700 if is_dir else 0o600)
        except OSError:
            pass


def _build_self_signed_cert(
    private_key,
    *,
    common_name: str,
    validity_days: int,
    code_signing: bool = False,
):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes
    from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

    subject = issuer = x509.Name(
        [
            x509.NameAttribute(NameOID.COMMON_NAME, common_name),
            x509.NameAttribute(NameOID.ORGANIZATION_NAME, "AI_NetController"),
            x509.NameAttribute(NameOID.COUNTRY_NAME, "BG"),
        ]
    )
    now = datetime.datetime.now(datetime.timezone.utc)
    builder = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(private_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=validity_days))
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(
            x509.SubjectKeyIdentifier.from_public_key(private_key.public_key()),
            critical=False,
        )
        .add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=False,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=False,
                crl_sign=False,
                encipher_only=False,
                decipher_only=False,
            ),
            critical=True,
        )
    )
    if code_signing:
        builder = builder.add_extension(
            x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CODE_SIGNING]),
            critical=False,
        )
    return builder.sign(private_key, hashes.SHA256())


def _ensure_android_keystore(keys_dir: Path, existing_env: Dict[str, str], force: bool) -> Tuple[Path, str, str, str]:
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import rsa
    from cryptography.hazmat.primitives.serialization import pkcs12

    ks_path = keys_dir / "android_release.p12"
    alias = existing_env.get("AI_ANDROID_KEY_ALIAS") or ANDROID_ALIAS
    password = existing_env.get("AI_ANDROID_KEYSTORE_PASS") or ""

    if ks_path.is_file() and password and not force:
        _key, cert, _cas = pkcs12.load_key_and_certificates(ks_path.read_bytes(), password.encode("utf-8"))
        if cert is not None:
            sha256_hex = cert.fingerprint(hashes.SHA256()).hex()
            return ks_path, password, alias, sha256_hex

    password = secrets.token_urlsafe(24)
    private_key = rsa.generate_private_key(public_exponent=65537, key_size=4096)
    cert = _build_self_signed_cert(
        private_key,
        common_name=WINDOWS_SUBJECT_CN,
        validity_days=365 * 30,
        code_signing=False,
    )
    p12_bytes = pkcs12.serialize_key_and_certificates(
        name=alias.encode("utf-8"),
        key=private_key,
        cert=cert,
        cas=None,
        encryption_algorithm=serialization.BestAvailableEncryption(password.encode("utf-8")),
    )
    atomic_write_bytes(ks_path, p12_bytes)
    _harden_path(ks_path, is_dir=False)
    sha256_hex = cert.fingerprint(hashes.SHA256()).hex()
    return ks_path, password, alias, sha256_hex


def _ensure_windows_codesign_pfx(keys_dir: Path, existing_env: Dict[str, str], force: bool) -> Tuple[Path, str]:
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import rsa
    from cryptography.hazmat.primitives.serialization import pkcs12

    pfx_path = keys_dir / "windows_dev_codesign.pfx"
    password = existing_env.get("AI_CODESIGN_PFX_PASSWORD") or ""

    if pfx_path.is_file() and password and not force:
        _key, cert, _cas = pkcs12.load_key_and_certificates(pfx_path.read_bytes(), password.encode("utf-8"))
        if cert is not None:
            return pfx_path, password

    password = secrets.token_urlsafe(24)
    private_key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
    cert = _build_self_signed_cert(
        private_key,
        common_name=WINDOWS_SUBJECT_CN,
        validity_days=365 * 10,
        code_signing=True,
    )
    pfx_bytes = pkcs12.serialize_key_and_certificates(
        name=WINDOWS_SUBJECT_CN.encode("utf-8"),
        key=private_key,
        cert=cert,
        cas=None,
        encryption_algorithm=serialization.BestAvailableEncryption(password.encode("utf-8")),
    )
    atomic_write_bytes(pfx_path, pfx_bytes)
    _harden_path(pfx_path, is_dir=False)
    return pfx_path, password


def _ensure_ed25519_keypair(keys_dir: Path, force: bool) -> Tuple[Path, Path, str]:
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

    priv_path = keys_dir / "release_manifest_ed25519.key"
    pub_path = keys_dir / "release_manifest_ed25519.pub"

    if priv_path.is_file() and not force:
        loaded = serialization.load_pem_private_key(priv_path.read_bytes(), password=None)
        if not isinstance(loaded, Ed25519PrivateKey):
            raise TypeError(f"Expected Ed25519 private key in {priv_path}")
        priv_key = loaded
    else:
        priv_key = Ed25519PrivateKey.generate()
        pem_bytes = priv_key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.PKCS8,
            encryption_algorithm=serialization.NoEncryption(),
        )
        atomic_write_bytes(priv_path, pem_bytes)
        _harden_path(priv_path, is_dir=False)

    raw_pub = priv_key.public_key().public_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PublicFormat.Raw,
    )
    pub_b64 = base64.b64encode(raw_pub).decode("ascii")
    atomic_write_text(pub_path, pub_b64 + "\n")
    return priv_path, pub_path, pub_b64


def _write_keys_env(
    keys_dir: Path,
    *,
    android_ks: Path,
    android_pass: str,
    android_alias: str,
    android_cert_sha256: str,
    win_pfx: Path,
    win_pfx_pass: str,
    ed_priv: Path,
    ed_pub_b64: str,
) -> Path:
    env_path = keys_dir / "keys.env"
    lines = [
        "# AI NetController persistent local signing configuration (DO NOT COMMIT)",
        f"AI_ANDROID_KEYSTORE={android_ks}",
        f"AI_ANDROID_KEYSTORE_PASS={android_pass}",
        f"AI_ANDROID_KEY_ALIAS={android_alias}",
        f"AI_ANDROID_KEY_PASS={android_pass}",
        f"AI_ANDROID_CERT_SHA256={android_cert_sha256}",
        f"AI_CODESIGN_PFX={win_pfx}",
        f"AI_CODESIGN_PFX_PASSWORD={win_pfx_pass}",
        f"AI_MANIFEST_ED25519_KEY={ed_priv}",
        f"AI_MANIFEST_ED25519_PUBKEY_B64={ed_pub_b64}",
    ]
    atomic_write_text(env_path, "\n".join(lines) + "\n")
    _harden_path(env_path, is_dir=False)
    return env_path


def _update_version_json_pubkey(pub_b64: str) -> None:
    if not VERSION_FILE.is_file():
        return
    data = load_version_manifest()
    if data.get("releaseManifestEd25519PubkeyB64") == pub_b64:
        return
    data["releaseManifestEd25519PubkeyB64"] = pub_b64
    atomic_write_text(VERSION_FILE, json.dumps(data, indent=2) + "\n")


def setup_signing_keys(
    keys_dir: Optional[Path] = None,
    *,
    force: bool = False,
    update_version_json: bool = True,
) -> Dict[str, str]:
    target_dir = (keys_dir or get_keys_dir()).resolve()
    target_dir.mkdir(parents=True, exist_ok=True)
    _harden_path(target_dir, is_dir=True)

    existing_env = load_keys_env(target_dir)
    android_ks, android_pass, android_alias, android_cert_sha256 = _ensure_android_keystore(
        target_dir, existing_env, force=force
    )
    win_pfx, win_pfx_pass = _ensure_windows_codesign_pfx(target_dir, existing_env, force=force)
    ed_priv, ed_pub_path, ed_pub_b64 = _ensure_ed25519_keypair(target_dir, force=force)
    env_path = _write_keys_env(
        target_dir,
        android_ks=android_ks,
        android_pass=android_pass,
        android_alias=android_alias,
        android_cert_sha256=android_cert_sha256,
        win_pfx=win_pfx,
        win_pfx_pass=win_pfx_pass,
        ed_priv=ed_priv,
        ed_pub_b64=ed_pub_b64,
    )

    if update_version_json:
        _update_version_json_pubkey(ed_pub_b64)

    return {
        "keysDir": str(target_dir),
        "keysEnv": str(env_path),
        "androidKeystore": str(android_ks),
        "androidCertSha256": android_cert_sha256,
        "windowsPfx": str(win_pfx),
        "ed25519Key": str(ed_priv),
        "ed25519PubFile": str(ed_pub_path),
        "ed25519PubkeyB64": ed_pub_b64,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Initialize persistent local signing keys outside git.")
    parser.add_argument("--keys-dir", type=Path, default=None, help="Override target keys directory")
    parser.add_argument("--force", action="store_true", help="Regenerate keys even if they already exist")
    parser.add_argument("--no-update-version-json", action="store_true", help="Do not update VERSION.json public key")
    args = parser.parse_args()

    info = setup_signing_keys(
        keys_dir=args.keys_dir,
        force=args.force,
        update_version_json=not args.no_update_version_json,
    )
    print("[OK] Persistent signing keys initialized outside git:")
    print(f"  Keys Dir           : {info['keysDir']}")
    print(f"  keys.env           : {info['keysEnv']}")
    print(f"  Android Keystore   : {info['androidKeystore']}")
    print(f"  Android Cert SHA256: {info['androidCertSha256']}")
    print(f"  Windows Codesign   : {info['windowsPfx']}")
    print(f"  Ed25519 Private    : {info['ed25519Key']}")
    print(f"  Ed25519 Public B64 : {info['ed25519PubkeyB64']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
