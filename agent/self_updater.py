"""
AI NetController — Verified Atomic A/B Host Agent Self-Updater
================================================================================
Implements cryptographic manifest verification and atomic side-by-side (A/B)
staging & promotion for the static C++20 Windows launcher shim:

  %LOCALAPPDATA%\\Programs\\AI NetController\\
    AI_NetController.exe      <- static launcher shim (never overwritten in-place)
    versions\\<ver>\\         <- immutable versioned runtime + payload.json
    staging\\<ver>\\          <- download, Ed25519 + SHA-256 verification sandbox
    current.json              <- {"version": "<ver>"}
    pending.json              <- {"version": "<ver>", "bootAttempts": 0}
    previous.json             <- {"version": "<ver>"}
    update_state.json         <- {"state": "...", ...}

Exit Code 42 (`EXIT_CODE_APPLY_UPDATE`) signals the static launcher shim to
immediately relaunch the promoted version from `pending.json`, which must bind
its WebSocket listener and write `--health-file <path>` within 15 seconds or
automatically roll back to `previous.json`.
================================================================================
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import logging
import os
from pathlib import Path
import platform
import re
import secrets
import shutil
import time
from typing import Any, Dict, Iterable, List, Optional, Tuple
from urllib.parse import urlparse
import urllib.request
import zipfile

logger = logging.getLogger("AI-NetController-Updater")

EXIT_CODE_APPLY_UPDATE = 42
FALLBACK_ED25519_PUBKEY_B64 = "4syU9xnzPSZecr7xEWZ1/xIGZWCa71S5PQKzRH8XtpI="
_SEMVER_RE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$")


def get_manifest_ed25519_pubkey_b64() -> str:
    """Reads the Ed25519 public key from generated agent/_version.py or VERSION.json with safe fallback."""
    for mod_name in ("_version", "agent._version"):
        try:
            mod = __import__(mod_name, fromlist=["RELEASE_MANIFEST_ED25519_PUBKEY_B64"])
            key = getattr(mod, "RELEASE_MANIFEST_ED25519_PUBKEY_B64", None)
            if isinstance(key, str) and key.strip():
                return key.strip()
        except ImportError:
            pass
    try:
        vjson = Path(__file__).resolve().parent.parent / "VERSION.json"
        if vjson.is_file():
            data = json.loads(vjson.read_text(encoding="utf-8"))
            key = data.get("releaseManifestEd25519PubkeyB64")
            if isinstance(key, str) and key.strip():
                return key.strip()
    except Exception:
        pass
    return FALLBACK_ED25519_PUBKEY_B64


def get_default_install_dir() -> Path:
    """Returns %LOCALAPPDATA%\\Programs\\AI NetController (or ~/.local/share/AI NetController)."""
    if platform.system() == "Windows":
        base = os.environ.get("LOCALAPPDATA") or os.path.join(
            os.environ.get("USERPROFILE", ""), "AppData", "Local"
        )
        if not base:
            base = os.path.expanduser("~")
        return Path(base).resolve() / "Programs" / "AI NetController"
    return Path.home().resolve() / ".local" / "share" / "AI NetController"


def _atomic_write_json(target: Path, data: Dict[str, Any]) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_name(f"{target.name}.tmp.{secrets.token_hex(4)}")
    payload = json.dumps(data, indent=2) + "\n"
    try:
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(payload)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, target)
    except Exception:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise


def write_health_file(health_path: str | Path, version: str, port: int = 0) -> bool:
    """Atomically writes the startup health JSON expected by the A/B launcher shim."""
    if not health_path:
        return False
    target = Path(health_path)
    _atomic_write_json(
        target,
        {
            "status": "healthy",
            "version": str(version).lstrip("v"),
            "port": int(port or 0),
            "pid": os.getpid(),
            "timestamp": int(time.time()),
        },
    )
    return True


def canonicalize_manifest_json(manifest: Dict[str, Any]) -> bytes:
    """Canonicalizes RELEASE_MANIFEST.json matching scripts/update_release_manifest.py."""
    return json.dumps(manifest, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("utf-8")


def verify_manifest_signature(
    manifest: Dict[str, Any],
    sig_b64: str,
    pubkey_b64: Optional[str] = None,
) -> bool:
    """Verifies the Ed25519 signature over canonical RELEASE_MANIFEST.json."""
    if not isinstance(manifest, dict) or not isinstance(sig_b64, str) or not sig_b64.strip():
        return False
    try:
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

        key_str = (pubkey_b64 or get_manifest_ed25519_pubkey_b64()).strip()
        pub_raw = base64.b64decode(key_str.encode("ascii"), validate=True)
        sig_raw = base64.b64decode(sig_b64.strip().encode("ascii"), validate=True)
        if len(pub_raw) != 32 or len(sig_raw) != 64:
            return False
        pub = Ed25519PublicKey.from_public_bytes(pub_raw)
        pub.verify(sig_raw, canonicalize_manifest_json(manifest))
        return True
    except Exception:
        return False


def verify_file_sha256(file_path: Path, expected_hex: str) -> bool:
    """Streams a file in 1 MiB chunks and verifies its SHA-256 digest in constant time."""
    if not file_path.is_file() or not isinstance(expected_hex, str):
        return False
    clean_expected = expected_hex.strip().lower()
    if not re.fullmatch(r"[0-9a-f]{64}", clean_expected):
        return False
    h = hashlib.sha256()
    with open(file_path, "rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return hmac.compare_digest(h.hexdigest().lower(), clean_expected)


def _parse_semver(ver: str) -> Tuple[int, int, int, Tuple[Tuple[int, Any], ...]]:
    m = _SEMVER_RE.match(str(ver or "").strip())
    if not m:
        raise ValueError(f"Invalid semver: {ver!r}")
    major, minor, patch = int(m.group(1)), int(m.group(2)), int(m.group(3))
    pre_raw = m.group(4)
    if not pre_raw:
        return major, minor, patch, ()
    parts: List[Tuple[int, Any]] = []
    for seg in pre_raw.split("."):
        if seg.isdigit():
            parts.append((0, int(seg)))
        else:
            parts.append((1, seg))
    return major, minor, patch, tuple(parts)


def compare_semver(a: str, b: str) -> int:
    """Prerelease-aware semver comparator: returns -1, 0, or 1."""
    ma, mia, pa, prea = _parse_semver(a)
    mb, mib, pb, preb = _parse_semver(b)
    if (ma, mia, pa) != (mb, mib, pb):
        return -1 if (ma, mia, pa) < (mb, mib, pb) else 1
    if not prea and not preb:
        return 0
    if not prea:
        return 1
    if not preb:
        return -1
    if prea == preb:
        return 0
    return -1 if prea < preb else 1


def _is_safe_download_url(url: str) -> bool:
    parsed = urlparse(url.strip())
    scheme = (parsed.scheme or "").lower()
    hn = (parsed.hostname or "").lower()
    if scheme == "https":
        return bool(hn)
    if scheme == "http" and hn in ("127.0.0.1", "localhost", "::1"):
        return True
    return False


def _download_bytes(url: str, timeout_sec: float = 15.0, max_bytes: int = 8 * 1024 * 1024) -> bytes:
    if not _is_safe_download_url(url):
        raise ValueError(f"Refusing insecure update URL: {url!r}")
    req = urllib.request.Request(url, headers={"User-Agent": "AINetController-HostAgent-Updater/1.0"})
    with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
        data = resp.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise ValueError(f"Manifest download exceeded {max_bytes} byte limit")
    return data


def _download_to_file(url: str, dest: Path, timeout_sec: float = 60.0, max_bytes: int = 512 * 1024 * 1024) -> None:
    if not _is_safe_download_url(url):
        raise ValueError(f"Refusing insecure artifact URL: {url!r}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    req = urllib.request.Request(url, headers={"User-Agent": "AINetController-HostAgent-Updater/1.0"})
    total = 0
    with urllib.request.urlopen(req, timeout=timeout_sec) as resp, open(dest, "wb") as out:
        while True:
            chunk = resp.read(256 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise ValueError(f"Artifact download exceeded {max_bytes} byte limit")
            out.write(chunk)
        out.flush()
        os.fsync(out.fileno())


def fetch_and_verify_manifest(
    manifest_url: str,
    sig_url: Optional[str] = None,
    pubkey_b64: Optional[str] = None,
    timeout_sec: float = 15.0,
) -> Tuple[Dict[str, Any], str]:
    """Fetches RELEASE_MANIFEST.json + .sig and fails closed unless Ed25519 verifies."""
    raw_manifest = _download_bytes(manifest_url, timeout_sec=timeout_sec)
    manifest = json.loads(raw_manifest.decode("utf-8"))
    if not isinstance(manifest, dict):
        raise ValueError("Manifest JSON must be an object")
    resolved_sig_url = sig_url or f"{manifest_url}.sig"
    sig_b64 = _download_bytes(resolved_sig_url, timeout_sec=timeout_sec, max_bytes=4096).decode("utf-8").strip()
    if not verify_manifest_signature(manifest, sig_b64, pubkey_b64=pubkey_b64):
        raise ValueError("Ed25519 signature verification failed for remote release manifest")
    return manifest, sig_b64


def select_windows_artifact(manifest: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    """Selects the preferred Windows Host Agent artifact (portable --onedir ZIP first, then EXE)."""
    artifacts = manifest.get("artifacts")
    if not isinstance(artifacts, list):
        return None
    zips: List[Dict[str, Any]] = []
    exes: List[Dict[str, Any]] = []
    for item in artifacts:
        if not isinstance(item, dict):
            continue
        fname = str(item.get("filename") or "").lower()
        kind = str(item.get("kind") or "").lower()
        if fname.endswith("_win64_portable.zip") or (kind == "zip" and "win" in fname):
            zips.append(item)
        elif fname.endswith("_win64.exe") or (kind == "exe" and "win" in fname):
            exes.append(item)
    return zips[0] if zips else (exes[0] if exes else None)


def _safe_extract_zip(zip_path: Path, dest_dir: Path) -> None:
    dest_root = os.path.abspath(str(dest_dir))
    with zipfile.ZipFile(zip_path, "r") as zf:
        for member in zf.infolist():
            member_name = member.filename.replace("\\", "/")
            if not member_name or member_name.startswith("/") or ":" in member_name.split("/")[0]:
                raise ValueError(f"Unsafe zip entry path: {member.filename!r}")
            target_path = os.path.abspath(os.path.join(dest_root, member_name))
            if os.path.commonpath([dest_root, target_path]) != dest_root:
                raise ValueError(f"ZipSlip traversal blocked: {member.filename!r}")
            if member.is_dir():
                os.makedirs(target_path, exist_ok=True)
            else:
                os.makedirs(os.path.dirname(target_path), exist_ok=True)
                with zf.open(member, "r") as src, open(target_path, "wb") as dst:
                    shutil.copyfileobj(src, dst)


def _locate_staged_entrypoint(stage_dir: Path) -> Tuple[str, List[str]]:
    """Finds the relative entrypoint inside a staged version directory for payload.json."""
    for candidate in (
        stage_dir / "AI_NetController_HostAgent.exe",
        stage_dir / "AI_NetController_HostAgent" / "AI_NetController_HostAgent.exe",
    ):
        if candidate.is_file():
            return os.path.relpath(candidate, stage_dir).replace("\\", "/"), []
    for exe in sorted(stage_dir.rglob("*.exe")):
        return os.path.relpath(exe, stage_dir).replace("\\", "/"), []
    for py_entry in (
        stage_dir / "agent" / "agent_daemon.py",
        stage_dir / "agent_daemon.py",
        stage_dir / "launch_agent.pyw",
    ):
        if py_entry.is_file():
            return os.path.relpath(py_entry, stage_dir).replace("\\", "/"), []
    raise FileNotFoundError(f"No runnable Host Agent entrypoint found in staged payload {stage_dir}")


def _collect_artifact_urls(manifest: Dict[str, Any], artifact: Dict[str, Any], extra_urls: Optional[Iterable[str]]) -> List[str]:
    urls: List[str] = []
    for u in extra_urls or ():
        if isinstance(u, str) and u.strip() and u.strip() not in urls:
            urls.append(u.strip())
    art_mirrors = artifact.get("mirrors")
    if isinstance(art_mirrors, dict):
        for k in ("github", "gitlab", "local"):
            u = art_mirrors.get(k)
            if isinstance(u, str) and u.strip() and u.strip() not in urls:
                urls.append(u.strip())
    elif isinstance(art_mirrors, list):
        for u in art_mirrors:
            if isinstance(u, str) and u.strip() and u.strip() not in urls:
                urls.append(u.strip())
    dl_url = artifact.get("downloadUrl")
    if isinstance(dl_url, str) and _is_safe_download_url(dl_url) and dl_url not in urls:
        urls.append(dl_url)
    man_mirrors = manifest.get("mirrors")
    fname = str(artifact.get("filename") or "")
    if isinstance(man_mirrors, dict) and fname:
        for k in ("github", "gitlab", "local"):
            base = man_mirrors.get(k)
            if isinstance(base, str) and _is_safe_download_url(base):
                cand = f"{base.rstrip('/')}/{fname}"
                if cand not in urls:
                    urls.append(cand)
    return urls


def stage_and_promote_update(
    manifest: Dict[str, Any],
    sig_b64: str,
    *,
    install_dir: Optional[Path] = None,
    download_urls: Optional[List[str]] = None,
    local_artifact_path: Optional[Path] = None,
    pubkey_b64: Optional[str] = None,
    timeout_sec: float = 60.0,
) -> Dict[str, Any]:
    """
    Verifies manifest Ed25519 + artifact SHA-256, extracts into staging/<ver>/,
    promotes atomically to versions/<ver>/, and writes pending.json for shim relaunch.
    """
    if not verify_manifest_signature(manifest, sig_b64, pubkey_b64=pubkey_b64):
        raise ValueError("Ed25519 manifest signature verification failed")

    raw_ver = str(manifest.get("version") or manifest.get("tag") or "").strip().lstrip("v")
    if not raw_ver or not _SEMVER_RE.match(raw_ver):
        raise ValueError(f"Invalid manifest version: {raw_ver!r}")

    artifact = select_windows_artifact(manifest)
    if artifact is None:
        raise ValueError("No Windows Host Agent artifact present in manifest")

    expected_sha = str(artifact.get("sha256") or "").strip().lower()
    fname = os.path.basename(str(artifact.get("filename") or "payload.zip"))
    if not expected_sha:
        raise ValueError("Manifest artifact missing sha256")

    root = Path(install_dir) if install_dir is not None else get_default_install_dir()
    staging_root = root / "staging"
    versions_root = root / "versions"
    stage_dir = staging_root / raw_ver
    version_dir = versions_root / raw_ver

    if stage_dir.exists():
        shutil.rmtree(stage_dir, ignore_errors=True)
    stage_dir.mkdir(parents=True, exist_ok=True)
    versions_root.mkdir(parents=True, exist_ok=True)

    staged_archive = stage_dir / fname
    try:
        if local_artifact_path is not None:
            src_local = Path(local_artifact_path)
            if not src_local.is_file():
                raise FileNotFoundError(f"Local artifact not found: {src_local}")
            shutil.copy2(src_local, staged_archive)
        else:
            candidate_urls = _collect_artifact_urls(manifest, artifact, download_urls)
            if not candidate_urls:
                raise ValueError("No valid HTTPS or loopback download URLs available for artifact")
            last_err: Optional[Exception] = None
            for url in candidate_urls:
                try:
                    _download_to_file(url, staged_archive, timeout_sec=timeout_sec)
                    last_err = None
                    break
                except Exception as exc:
                    last_err = exc
            if last_err is not None:
                raise RuntimeError(f"All artifact mirrors failed: {last_err}") from last_err

        if not verify_file_sha256(staged_archive, expected_sha):
            raise ValueError(f"SHA-256 verification failed for {fname}")

        if fname.lower().endswith(".zip"):
            _safe_extract_zip(staged_archive, stage_dir)
            try:
                staged_archive.unlink()
            except OSError:
                pass
        elif fname.lower().endswith(".exe"):
            target_exe = stage_dir / "AI_NetController_HostAgent.exe"
            if staged_archive.resolve() != target_exe.resolve():
                os.replace(staged_archive, target_exe)

        entrypoint_rel, entry_args = _locate_staged_entrypoint(stage_dir)
        _atomic_write_json(
            stage_dir / "payload.json",
            {
                "version": raw_ver,
                "entrypoint": entrypoint_rel,
                "args": entry_args,
                "sha256": expected_sha,
            },
        )

        # Promote staging/<ver> -> versions/<ver>
        if version_dir.exists():
            backup_old = versions_root / f".prev.{raw_ver}.{secrets.token_hex(3)}"
            os.replace(version_dir, backup_old)
            shutil.rmtree(backup_old, ignore_errors=True)
        os.replace(stage_dir, version_dir)

        pending_path = root / "pending.json"
        _atomic_write_json(
            pending_path,
            {
                "version": raw_ver,
                "bootAttempts": 0,
                "stagedAt": int(time.time()),
            },
        )
        _atomic_write_json(
            root / "update_state.json",
            {
                "state": "PENDING_VERIFY",
                "targetVersion": raw_ver,
                "updatedAt": int(time.time()),
            },
        )
        return {
            "ok": True,
            "version": raw_ver,
            "version_dir": str(version_dir),
            "pending_path": str(pending_path),
            "exit_code": EXIT_CODE_APPLY_UPDATE,
        }
    except Exception:
        shutil.rmtree(stage_dir, ignore_errors=True)
        raise


def get_update_status(install_dir: Optional[Path] = None) -> Dict[str, Any]:
    """Reads A/B shim state files (current.json, pending.json, previous.json, update_state.json)."""
    root = Path(install_dir) if install_dir is not None else get_default_install_dir()

    def _read_json(name: str) -> Optional[Dict[str, Any]]:
        p = root / name
        if not p.is_file():
            return None
        try:
            obj = json.loads(p.read_text(encoding="utf-8"))
            return obj if isinstance(obj, dict) else None
        except Exception:
            return None

    cur = _read_json("current.json")
    pend = _read_json("pending.json")
    prev = _read_json("previous.json")
    state = _read_json("update_state.json")
    return {
        "install_dir": str(root),
        "state": (state or {}).get("state", "IDLE"),
        "current_version": (cur or {}).get("version"),
        "pending_version": (pend or {}).get("version"),
        "previous_version": (prev or {}).get("version"),
        "boot_attempts": (pend or {}).get("bootAttempts", 0),
        "update_state": state or {},
    }


def find_local_release_manifest(pubkey_b64: Optional[str] = None) -> Optional[Tuple[Dict[str, Any], str]]:
    """Finds the newest locally cached/bundled RELEASE_MANIFEST.json + .sig that verifies under Ed25519."""
    candidates: List[Tuple[str, Dict[str, Any], str]] = []
    search_roots: List[Path] = [
        Path(__file__).resolve().parent.parent / "public" / "releases",
        get_default_install_dir() / "updates",
    ]
    for sroot in search_roots:
        if not sroot.is_dir():
            continue
        for man_path in sroot.glob("**/RELEASE_MANIFEST.json"):
            sig_path = man_path.with_name("RELEASE_MANIFEST.json.sig")
            if not sig_path.is_file():
                continue
            try:
                man = json.loads(man_path.read_text(encoding="utf-8"))
                sig = sig_path.read_text(encoding="utf-8").strip()
                if verify_manifest_signature(man, sig, pubkey_b64=pubkey_b64):
                    ver = str(man.get("version") or man.get("tag") or "0.0.0").lstrip("v")
                    candidates.append((ver, man, sig))
            except Exception:
                continue
    if not candidates:
        return None
    candidates.sort(key=lambda item: _parse_semver(item[0]), reverse=True)
    _, best_man, best_sig = candidates[0]
    return best_man, best_sig
