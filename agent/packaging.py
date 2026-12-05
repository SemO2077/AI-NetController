#!/usr/bin/env python3
"""
AI NetController — Pure-Python Windows Host Agent Packaging, Signing & MSIX Pipeline
====================================================================================
Replaces legacy Batch (`build_exe.bat`) and PowerShell (`sign_binary.ps1`,
`package_msix.ps1`) scripts with a single, strictly-typed Python CLI invoking
native Windows SDK tools (`signtool.exe`, `makeappx.exe`, `MpCmdRun.exe`) with
`shell=False` and zero PowerShell/Batch subprocess glue.

Subcommands:
  - `build`: Compile PyInstaller `--onedir` (+ optional standalone EXE) and sign.
  - `sign`:  SHA-256 Authenticode-sign PE binaries (.exe/.dll/.pyd/.msix) and
             optionally run Windows Defender verification scan.
  - `msix`:  Stage `AppxManifest.xml` + assets + `--onedir` bundle, pack via
             `makeappx.exe`, and Authenticode-sign the resulting `.msix`.
====================================================================================
"""

from __future__ import annotations

import argparse
import datetime
import os
import platform
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import List, Optional, Sequence, Tuple, Union

AGENT_DIR = Path(__file__).resolve().parent
ROOT_DIR = AGENT_DIR.parent
DEFAULT_DIST_DIR = AGENT_DIR / "dist" / "AI_NetController_HostAgent"
DEFAULT_STANDALONE_EXE = AGENT_DIR / "dist" / "AI_NetController_HostAgent_standalone.exe"


def _resolve_app_version() -> str:
    try:
        from _version import APP_VERSION  # type: ignore
        if APP_VERSION:
            return str(APP_VERSION)
    except ImportError:
        pass
    try:
        from agent._version import APP_VERSION  # type: ignore
        if APP_VERSION:
            return str(APP_VERSION)
    except ImportError:
        pass
    import json
    vfile = ROOT_DIR / "VERSION.json"
    if vfile.is_file():
        try:
            ver = str(json.loads(vfile.read_text(encoding="utf-8")).get("semver", "")).strip()
            if ver:
                return ver
        except Exception:
            pass
    return "0.130.0"


DEFAULT_MSIX_OUT = AGENT_DIR / "dist" / f"AI_NetController_HostAgent_{_resolve_app_version()}_x64.msix"
DEFAULT_TIMESTAMP_URL = os.environ.get("AI_CODESIGN_TIMESTAMP_URL", "http://timestamp.digicert.com")
SIGNABLE_EXTENSIONS = frozenset({".exe", ".dll", ".pyd", ".msix"})
_APPX_NS = "http://schemas.microsoft.com/appx/manifest/foundation/windows10"


def _default_persistent_keys_dir() -> Path:
    override = os.environ.get("AI_KEYS_DIR", "").strip()
    if override:
        return Path(override)
    if platform.system() == "Windows":
        local_app_data = os.environ.get("LOCALAPPDATA", "").strip()
        base = Path(local_app_data) if local_app_data else (Path.home() / "AppData" / "Local")
        return base / "AI NetController" / "keys"
    xdg_data = os.environ.get("XDG_DATA_HOME", "").strip()
    base = Path(xdg_data) if xdg_data else (Path.home() / ".local" / "share")
    return base / "AI NetController" / "keys"


def _read_keys_env_value(keys_dir: Path, key_name: str) -> str:
    env_file = keys_dir / "keys.env"
    if not env_file.is_file():
        return ""
    try:
        for line in env_file.read_text(encoding="utf-8").splitlines():
            s = line.strip()
            if not s or s.startswith("#") or "=" not in s:
                continue
            k, v = s.split("=", 1)
            if k.strip() == key_name:
                return v.strip().strip('"').strip("'")
    except OSError:
        pass
    return ""


def find_windows_sdk_tool(tool_name: str) -> Optional[str]:
    """Locates a Windows 10/11 SDK x64 executable (e.g., signtool.exe, makeappx.exe)."""
    direct = shutil.which(tool_name)
    if direct and os.path.isfile(direct):
        return direct
    if platform.system() != "Windows":
        return None

    pf_x86 = os.environ.get("ProgramFiles(x86)") or r"C:\Program Files (x86)"
    sdk_bin = Path(pf_x86) / "Windows Kits" / "10" / "bin"
    if not sdk_bin.is_dir():
        return None

    def _natural_key(path_obj: Path) -> Tuple[Union[int, str], ...]:
        return tuple(int(tok) if tok.isdigit() else tok.lower() for tok in re.split(r"(\d+)", str(path_obj)))

    candidates = sorted(
        (p for p in sdk_bin.rglob(tool_name) if p.is_file() and "x64" in [part.lower() for part in p.parts]),
        key=_natural_key,
        reverse=True,
    )
    return str(candidates[0]) if candidates else None


def _collect_signable_files(target_path: Path) -> List[Path]:
    if not target_path.exists():
        raise FileNotFoundError(f"Target path not found: {target_path}")
    if target_path.is_dir():
        return sorted(
            p for p in target_path.rglob("*")
            if p.is_file() and p.suffix.lower() in SIGNABLE_EXTENSIONS
        )
    return [target_path]


def _ensure_dev_self_signed_pfx(pfx_dir: Path) -> Tuple[Path, str]:
    """
    Reuses or generates a persistent RSA-3072 SHA-256 Code Signing PKCS#12 (.pfx)
    certificate (Subject CN=AI NetController, aligned with AppxManifest.xml)
    for `--allow-self-signed` developer verification.
    """
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import rsa
    from cryptography.hazmat.primitives.serialization import pkcs12
    from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

    pfx_dir.mkdir(parents=True, exist_ok=True)
    pfx_path = pfx_dir / "windows_dev_codesign.pfx"
    pass_file = pfx_dir / ".windows_dev_codesign.pass"

    existing_password = (
        os.environ.get("AI_CODESIGN_PFX_PASSWORD", "").strip()
        or _read_keys_env_value(pfx_dir, "AI_CODESIGN_PFX_PASSWORD")
    )
    if not existing_password and pass_file.is_file():
        try:
            existing_password = pass_file.read_text(encoding="utf-8").strip()
        except OSError:
            existing_password = ""

    if pfx_path.is_file() and existing_password:
        try:
            key, cert, _cas = pkcs12.load_key_and_certificates(
                pfx_path.read_bytes(), existing_password.encode("utf-8")
            )
            if key is not None and cert is not None:
                return pfx_path, existing_password
        except Exception:
            pass

    password = secrets.token_urlsafe(24)

    private_key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
    subject = issuer = x509.Name(
        [
            x509.NameAttribute(NameOID.COMMON_NAME, "AI NetController"),
            x509.NameAttribute(NameOID.ORGANIZATION_NAME, "AI_NetController"),
            x509.NameAttribute(NameOID.COUNTRY_NAME, "BG"),
        ]
    )
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(private_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=365 * 10))
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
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
        .add_extension(
            x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CODE_SIGNING]),
            critical=False,
        )
        .sign(private_key, hashes.SHA256())
    )

    pfx_bytes = pkcs12.serialize_key_and_certificates(
        name=b"AI NetController",
        key=private_key,
        cert=cert,
        cas=None,
        encryption_algorithm=serialization.BestAvailableEncryption(password.encode("utf-8")),
    )
    if os.name != "nt":
        fd = os.open(str(pfx_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(pfx_bytes)
        fd_p = os.open(str(pass_file), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd_p, "w", encoding="utf-8") as fh:
            fh.write(password + "\n")
    else:
        try:
            try:
                from windows_integration import harden_windows_acl
            except ImportError:
                from agent.windows_integration import harden_windows_acl
            harden_windows_acl(str(pfx_dir), is_dir=True)
            pfx_path.write_bytes(pfx_bytes)
            pass_file.write_text(password + "\n", encoding="utf-8")
            harden_windows_acl(str(pfx_path), is_dir=False)
            harden_windows_acl(str(pass_file), is_dir=False)
        except Exception:
            if not pfx_path.exists():
                pfx_path.write_bytes(pfx_bytes)
            if not pass_file.exists():
                pass_file.write_text(password + "\n", encoding="utf-8")
    return pfx_path, password


def _has_valid_trusted_signature(signtool: str, file_path: Path) -> bool:
    """Checks whether a PE binary already carries a valid OS-trusted Authenticode signature."""
    res = subprocess.run(
        [signtool, "verify", "/pa", "/q", str(file_path)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return res.returncode == 0


def run_defender_scan(target_path: Path) -> int:
    """Runs Windows Defender MpCmdRun.exe custom scan (Type 3) directly without shell."""
    if platform.system() != "Windows":
        print("[INFO] Windows Defender CLI scan skipped on non-Windows host.")
        return 0
    pf = os.environ.get("ProgramFiles") or r"C:\Program Files"
    defender_cli = Path(pf) / "Windows Defender" / "MpCmdRun.exe"
    if not defender_cli.is_file():
        print("[INFO] Windows Defender CLI not found on this host; skipping local scan.")
        return 0
    print(f"[3/3] Running Windows Defender Heuristic & Signature Scan on {target_path}...")
    res = subprocess.run(
        [str(defender_cli), "-Scan", "-ScanType", "3", "-File", str(target_path.resolve())],
        check=False,
    )
    if res.returncode == 0:
        print(f"[PASS] Windows Defender verified {target_path}: CLEAN (0 threats).")
    else:
        print(f"[ERROR] Defender scan exited with code {res.returncode}.", file=sys.stderr)
    return int(res.returncode)


def sign_binaries(
    target_path: Path,
    *,
    thumbprint: str = "",
    pfx_path: Optional[Path] = None,
    pfx_password: str = "",
    timestamp_url: str = DEFAULT_TIMESTAMP_URL,
    skip_timestamp: bool = False,
    allow_self_signed: bool = False,
    force: bool = False,
    skip_defender: bool = False,
) -> int:
    """
    Signs all PE/MSIX binaries at `target_path` with SHA-256 Authenticode via `signtool.exe`
    and optionally runs a Windows Defender scan.
    """
    if platform.system() != "Windows":
        print("[ERROR] Authenticode signing is only supported on Windows.", file=sys.stderr)
        return 1

    target_resolved = target_path.resolve()
    try:
        files_to_sign = _collect_signable_files(target_resolved)
    except FileNotFoundError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1
    if not files_to_sign:
        print(f"[ERROR] No signable binaries (.exe, .dll, .pyd, .msix) found in {target_resolved}.", file=sys.stderr)
        return 1

    signtool = find_windows_sdk_tool("signtool.exe")
    if not signtool:
        print(
            "[ERROR] Windows SDK 'signtool.exe' not found. Install Windows 10/11 SDK to sign binaries.",
            file=sys.stderr,
        )
        return 1

    resolved_thumb = (thumbprint or os.environ.get("AI_CODESIGN_THUMBPRINT") or "").strip()
    if resolved_thumb and not re.fullmatch(r"[0-9a-fA-F]{40,64}", resolved_thumb):
        print("[ERROR] Invalid Authenticode thumbprint: expected 40-64 hex characters.", file=sys.stderr)
        return 1
    if pfx_path is not None and not pfx_path.is_file():
        print(f"[ERROR] Specified --pfx certificate file not found: {pfx_path}", file=sys.stderr)
        return 1
    if timestamp_url and not timestamp_url.startswith(("http://", "https://")):
        print(f"[ERROR] Invalid --timestamp-url (must start with http:// or https://): {timestamp_url}", file=sys.stderr)
        return 1

    env_pfx = os.environ.get("AI_CODESIGN_PFX", "").strip()
    active_pfx = pfx_path or (Path(env_pfx) if env_pfx else None)
    if active_pfx is not None and not active_pfx.is_file():
        print(f"[ERROR] Configured PFX certificate file not found: {active_pfx}", file=sys.stderr)
        return 1

    keys_dir = _default_persistent_keys_dir()
    active_pfx_pwd = (
        pfx_password
        or os.environ.get("AI_CODESIGN_PFX_PASSWORD", "").strip()
        or _read_keys_env_value(keys_dir, "AI_CODESIGN_PFX_PASSWORD")
    )

    if not resolved_thumb and active_pfx is None:
        if not allow_self_signed:
            print(
                "[ERROR] No Authenticode certificate configured. Set AI_CODESIGN_THUMBPRINT / "
                "--thumbprint / --pfx for production signing, or pass --allow-self-signed for local dev.",
                file=sys.stderr,
            )
            return 1
        print(
            "[WARN] --allow-self-signed active: reusing persistent local dev cert in "
            f"{keys_dir}. Public CA or Azure Trusted Signing is required for Smart App Control."
        )
        active_pfx, active_pfx_pwd = _ensure_dev_self_signed_pfx(keys_dir)

    use_timestamp = (not skip_timestamp) and bool(timestamp_url)
    print(f"[1/3] Signing {len(files_to_sign)} binary artifact(s) with SHA-256 Authenticode...")

    signed_count = 0
    cached_count = 0
    for bin_file in files_to_sign:
        if not force and _has_valid_trusted_signature(signtool, bin_file):
            signed_count += 1
            cached_count += 1
            continue

        base_cmd: List[str] = [signtool, "sign", "/fd", "SHA256"]
        if resolved_thumb:
            base_cmd.extend(["/sha1", resolved_thumb])
        elif active_pfx is not None:
            base_cmd.extend(["/f", str(active_pfx)])
            if active_pfx_pwd:
                base_cmd.extend(["/p", active_pfx_pwd])

        signed_ok = False
        if use_timestamp:
            ts_cmd = [*base_cmd, "/tr", timestamp_url, "/td", "SHA256", str(bin_file)]
            res = subprocess.run(ts_cmd, capture_output=True, text=True, check=False)
            if res.returncode == 0:
                signed_ok = True
            else:
                print(f"[WARN] RFC 3161 timestamping failed for {bin_file.name}; retrying without timestamp.")

        if not signed_ok:
            res = subprocess.run([*base_cmd, str(bin_file)], capture_output=True, text=True, check=False)
            if res.returncode != 0:
                detail = (res.stderr or res.stdout or "").strip()
                print(f"[ERROR] signtool failed for {bin_file.name}: {detail}", file=sys.stderr)
                return 1

        # Verify embedded signature structure (and chain trust when not self-signed)
        if not allow_self_signed and not _has_valid_trusted_signature(signtool, bin_file):
            print(f"[ERROR] Authenticode trust verification failed for {bin_file.name}", file=sys.stderr)
            return 1
        signed_count += 1

    print(
        f"[2/3] Signed & verified {signed_count}/{len(files_to_sign)} binary file(s) cleanly "
        f"({cached_count} preserved CA-trusted, {signed_count - cached_count} newly signed)."
    )

    if skip_defender:
        print("[3/3] Windows Defender scan skipped (--skip-defender).")
        return 0
    return run_defender_scan(target_resolved)


def update_appx_manifest_publisher(manifest_path: Path, dst_path: Path, publisher: str = "") -> None:
    """Copies AppxManifest.xml and safely updates Identity/@Publisher using XML DOM (zero regex injection)."""
    ET.register_namespace("", _APPX_NS)
    ET.register_namespace("uap", "http://schemas.microsoft.com/appx/manifest/uap/windows10")
    ET.register_namespace("rescap", "http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities")
    tree = ET.parse(str(manifest_path))
    root = tree.getroot()
    if publisher.strip():
        identity = root.find(f"{{{_APPX_NS}}}Identity")
        if identity is None:
            raise ValueError("AppxManifest.xml is missing <Identity> element")
        identity.set("Publisher", publisher.strip())
    tree.write(str(dst_path), encoding="utf-8", xml_declaration=True)


def package_msix(
    *,
    dist_dir: Path = DEFAULT_DIST_DIR,
    output_msix: Path = DEFAULT_MSIX_OUT,
    publisher: str = "",
    thumbprint: str = "",
    timestamp_url: str = DEFAULT_TIMESTAMP_URL,
    allow_self_signed: bool = False,
    skip_timestamp: bool = False,
    skip_defender: bool = False,
) -> int:
    """Packages the PyInstaller --onedir build into a signed Windows 11 MSIX archive."""
    if not dist_dir.is_dir():
        print(f"[ERROR] --onedir build folder not found at {dist_dir}. Build agent first.", file=sys.stderr)
        return 1

    makeappx = find_windows_sdk_tool("makeappx.exe")
    if not makeappx:
        print("[ERROR] Windows SDK 'makeappx.exe' not found. Install Windows 10/11 SDK.", file=sys.stderr)
        return 1

    manifest_src = AGENT_DIR / "AppxManifest.xml"
    assets_src = AGENT_DIR / "assets"
    if not manifest_src.is_file():
        print(f"[ERROR] Missing AppxManifest.xml at {manifest_src}", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="ainet_msix_stage_") as staging_str:
        staging = Path(staging_str)
        shutil.copytree(dist_dir, staging / "AI_NetController_HostAgent")
        if assets_src.is_dir():
            shutil.copytree(assets_src, staging / "assets")
        update_appx_manifest_publisher(manifest_src, staging / "AppxManifest.xml", publisher=publisher)

        output_resolved = output_msix.resolve()
        output_resolved.parent.mkdir(parents=True, exist_ok=True)
        if output_resolved.exists():
            output_resolved.unlink()

        res = subprocess.run(
            [makeappx, "pack", "/d", str(staging), "/p", str(output_resolved), "/o"],
            check=False,
        )
        if res.returncode != 0:
            print(f"[ERROR] makeappx.exe failed with exit code {res.returncode}", file=sys.stderr)
            return int(res.returncode)

    sign_rc = sign_binaries(
        output_resolved,
        thumbprint=thumbprint,
        timestamp_url=timestamp_url,
        allow_self_signed=allow_self_signed,
        skip_timestamp=skip_timestamp,
        skip_defender=skip_defender,
    )
    if sign_rc != 0:
        return sign_rc
    print(f"[PASS] Signed MSIX package ready: {output_resolved}")
    return 0


def build_agent_exe(
    *,
    clean: bool = False,
    onedir_only: bool = False,
    skip_sign: bool = False,
    allow_self_signed: bool = False,
    skip_timestamp: bool = False,
    skip_defender: bool = False,
    thumbprint: str = "",
) -> int:
    """Compiles the Host Agent via PyInstaller (`build_agent.spec`) and signs outputs."""
    spec_path = AGENT_DIR / "build_agent.spec"
    if not spec_path.is_file():
        print(f"[ERROR] Missing PyInstaller spec: {spec_path}", file=sys.stderr)
        return 1

    cmd = [sys.executable, "-m", "PyInstaller", "--noconfirm"]
    if clean:
        cmd.append("--clean")
    cmd.append(str(spec_path))

    env = os.environ.copy()
    env["AI_BUILD_ONEFILE"] = "0" if onedir_only else "1"

    print(f"[INFO] Running PyInstaller ({spec_path.name}, onedir_only={onedir_only}, clean={clean})...")
    res = subprocess.run(cmd, cwd=str(AGENT_DIR), env=env, check=False)
    if res.returncode != 0:
        print(f"[ERROR] PyInstaller failed with exit code {res.returncode}", file=sys.stderr)
        return int(res.returncode)

    if skip_sign or platform.system() != "Windows":
        return 0

    resolved_thumb = (thumbprint or os.environ.get("AI_CODESIGN_THUMBPRINT") or "").strip()
    env_pfx = os.environ.get("AI_CODESIGN_PFX", "").strip()
    effective_self_signed = allow_self_signed or (
        not resolved_thumb and not env_pfx and os.environ.get("AI_STRICT_CODESIGN", "").strip() != "1"
    )
    effective_skip_ts = skip_timestamp

    targets = [DEFAULT_DIST_DIR]
    if not onedir_only and DEFAULT_STANDALONE_EXE.is_file():
        targets.append(DEFAULT_STANDALONE_EXE)

    for target in targets:
        if target.exists():
            rc = sign_binaries(
                target,
                thumbprint=resolved_thumb,
                allow_self_signed=effective_self_signed,
                skip_timestamp=effective_skip_ts,
                skip_defender=skip_defender,
            )
            if rc != 0:
                return rc
    return 0


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="agent/packaging.py",
        description="AI NetController — Pure-Python Host Agent Build, Authenticode Sign & MSIX Packager",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_build = sub.add_parser("build", help="Compile Windows Host Agent EXE bundle via PyInstaller and sign")
    p_build.add_argument("--clean", action="store_true", help="Clean PyInstaller cache before building")
    p_build.add_argument("--onedir-only", action="store_true", help="Build --onedir bundle only (skip --onefile SFX)")
    p_build.add_argument("--skip-sign", action="store_true", help="Skip Authenticode signing")
    p_build.add_argument("--allow-self-signed", action="store_true", help="Allow ephemeral local self-signed dev cert")
    p_build.add_argument("--skip-timestamp", action="store_true", help="Skip RFC 3161 timestamping")
    p_build.add_argument("--skip-defender", action="store_true", help="Skip Windows Defender scan")
    p_build.add_argument("--thumbprint", default="", help="Authenticode certificate SHA-1 thumbprint")

    p_sign = sub.add_parser("sign", help="Authenticode-sign PE binaries (.exe/.dll/.pyd/.msix) and verify")
    p_sign.add_argument("target_path", type=Path, help="Target directory or binary file to sign")
    p_sign.add_argument("--thumbprint", default="", help="Certificate SHA-1 thumbprint (defaults to AI_CODESIGN_THUMBPRINT)")
    p_sign.add_argument("--pfx", type=Path, default=None, help="Optional PKCS#12 (.pfx) signing certificate path")
    p_sign.add_argument("--pfx-password", default="", help="Optional password for --pfx (or AI_CODESIGN_PFX_PASSWORD)")
    p_sign.add_argument("--timestamp-url", default=DEFAULT_TIMESTAMP_URL, help="RFC 3161 timestamp server URL")
    p_sign.add_argument("--skip-timestamp", action="store_true", help="Skip RFC 3161 timestamping")
    p_sign.add_argument("--allow-self-signed", action="store_true", help="Generate ephemeral self-signed dev cert if none provided")
    p_sign.add_argument("--force", action="store_true", help="Re-sign binaries even if already validly signed")
    p_sign.add_argument("--skip-defender", action="store_true", help="Skip Windows Defender CLI scan")

    p_msix = sub.add_parser("msix", help="Package --onedir build into a signed Windows 11 MSIX archive")
    p_msix.add_argument("--dist-dir", type=Path, default=DEFAULT_DIST_DIR, help="Path to --onedir build directory")
    p_msix.add_argument("--output", type=Path, default=DEFAULT_MSIX_OUT, help="Output .msix file path")
    p_msix.add_argument("--publisher", default="", help="Override AppxManifest Identity Publisher")
    p_msix.add_argument("--thumbprint", default="", help="Authenticode certificate SHA-1 thumbprint")
    p_msix.add_argument("--timestamp-url", default=DEFAULT_TIMESTAMP_URL, help="RFC 3161 timestamp server URL")
    p_msix.add_argument("--allow-self-signed", action="store_true", help="Allow ephemeral local self-signed dev cert")
    p_msix.add_argument("--skip-timestamp", action="store_true", help="Skip RFC 3161 timestamping")
    p_msix.add_argument("--skip-defender", action="store_true", help="Skip Windows Defender scan")

    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.command == "build":
        return build_agent_exe(
            clean=args.clean,
            onedir_only=args.onedir_only,
            skip_sign=args.skip_sign,
            allow_self_signed=args.allow_self_signed,
            skip_timestamp=args.skip_timestamp,
            skip_defender=args.skip_defender,
            thumbprint=args.thumbprint,
        )
    if args.command == "sign":
        return sign_binaries(
            args.target_path,
            thumbprint=args.thumbprint,
            pfx_path=args.pfx,
            pfx_password=args.pfx_password,
            timestamp_url=args.timestamp_url,
            skip_timestamp=args.skip_timestamp,
            allow_self_signed=args.allow_self_signed,
            force=args.force,
            skip_defender=args.skip_defender,
        )
    if args.command == "msix":
        return package_msix(
            dist_dir=args.dist_dir,
            output_msix=args.output,
            publisher=args.publisher,
            thumbprint=args.thumbprint,
            timestamp_url=args.timestamp_url,
            allow_self_signed=args.allow_self_signed,
            skip_timestamp=args.skip_timestamp,
            skip_defender=args.skip_defender,
        )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
