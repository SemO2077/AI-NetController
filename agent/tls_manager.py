"""
AI NetController — Optional Zero-Config TLS (wss://) Certificate & Context Manager
================================================================================
Generates or loads SAN-bound ECDSA P-256 TLS 1.3/1.2 server certificates for
encrypted WebSocket (`wss://`) transport on LAN/loopback, protected by Win32 NTFS
DACLs / POSIX 0600 permissions, and exports SHA-256 cert pinning fingerprints.
================================================================================
"""

from __future__ import annotations

import datetime
import ipaddress
import logging
import os
import secrets
import socket
import ssl
import threading
import time
from typing import Any, Dict, Iterable, Optional, Tuple

try:
    import psutil
except ImportError:
    psutil = None

try:
    from daemon_config import _restrict_file_permissions, get_config_dir
except ImportError:
    from agent.daemon_config import _restrict_file_permissions, get_config_dir

logger = logging.getLogger("AI-NetController-TLS")
_TLS_LOCK = threading.RLock()


def _detect_local_san_ips() -> list[str]:
    ips = {"127.0.0.1", "::1"}
    if psutil is not None:
        try:
            stats = psutil.net_if_stats()
            addrs = psutil.net_if_addrs()
            for if_name, if_addrs in addrs.items():
                if if_name in stats and not stats[if_name].isup:
                    continue
                for addr in if_addrs:
                    if addr.family in (socket.AF_INET, socket.AF_INET6) and addr.address:
                        clean = addr.address.split("%", 1)[0].strip()
                        if not clean or clean == "0.0.0.0" or clean == "::":
                            continue
                        if clean.startswith("169.254.") or clean.lower().startswith("fe80:"):
                            continue
                        ips.add(clean)
        except Exception:
            pass
    try:
        hostname = socket.gethostname()
        for info in socket.getaddrinfo(hostname, None):
            addr = info[4][0]
            if isinstance(addr, str) and "%" not in addr:
                clean = addr.strip()
                if not clean or clean in ("0.0.0.0", "::"):
                    continue
                if clean.startswith("169.254.") or clean.lower().startswith("fe80:"):
                    continue
                ips.add(clean)
    except Exception:
        pass
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("10.255.255.255", 1))
            local_ip = s.getsockname()[0]
            if local_ip:
                ips.add(local_ip)
    except Exception:
        pass
    return sorted(ips)


def ensure_tls_certificate(
    cert_dir: Optional[str] = None,
    extra_ips: Optional[Iterable[str]] = None,
) -> Tuple[str, str, str]:
    """
    Ensures valid ECDSA P-256 cert/key PEM pair exists on disk.
    If AI_TLS_CERT and AI_TLS_KEY env vars exist, uses them directly.
    Thread-safe: serializes generation/replacement so cert and key never mismatch.
    Returns (cert_path, key_path, sha256_fingerprint_hex).
    """
    with _TLS_LOCK:
        return _ensure_tls_certificate_locked(cert_dir=cert_dir, extra_ips=extra_ips)


def _ensure_tls_certificate_locked(
    cert_dir: Optional[str] = None,
    extra_ips: Optional[Iterable[str]] = None,
) -> Tuple[str, str, str]:
    env_cert = os.environ.get("AI_TLS_CERT") or os.environ.get("CST_TLS_CERT")
    env_key = os.environ.get("AI_TLS_KEY") or os.environ.get("CST_TLS_KEY")
    if env_cert and env_key and os.path.isfile(env_cert) and os.path.isfile(env_key):
        fp = compute_cert_fingerprint(env_cert)
        return env_cert, env_key, fp

    target_dir = cert_dir or get_config_dir()
    os.makedirs(target_dir, exist_ok=True)
    _restrict_file_permissions(target_dir, is_dir=True)

    cert_path = os.path.join(target_dir, "tls_cert.pem")
    key_path = os.path.join(target_dir, "tls_key.pem")

    all_ips = set(_detect_local_san_ips())
    if extra_ips:
        for ip in extra_ips:
            if isinstance(ip, str) and ip.strip():
                all_ips.add(ip.strip())

    if os.path.isfile(cert_path) and os.path.isfile(key_path):
        if _is_cert_valid_and_fresh(cert_path, required_ips=all_ips, key_path=key_path):
            _restrict_file_permissions(key_path, is_dir=False)
            return cert_path, key_path, compute_cert_fingerprint(cert_path)

    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

    private_key = ec.generate_private_key(ec.SECP256R1())
    hostname = socket.gethostname() or "ai-netcontroller-host"
    subject = issuer = x509.Name(
        [
            x509.NameAttribute(NameOID.ORGANIZATION_NAME, "AI NetController"),
            x509.NameAttribute(NameOID.COMMON_NAME, hostname[:64]),
        ]
    )

    san_entries: list[x509.GeneralName] = [
        x509.DNSName("localhost"),
    ]
    if hostname.lower() != "localhost":
        try:
            san_entries.append(x509.DNSName(hostname))
        except ValueError:
            pass

    for ip_str in sorted(all_ips):
        try:
            san_entries.append(x509.IPAddress(ipaddress.ip_address(ip_str)))
        except ValueError:
            pass

    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(private_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=365))
        .add_extension(x509.SubjectAlternativeName(san_entries), critical=False)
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
        .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
        .sign(private_key, hashes.SHA256())
    )

    cert_pem = cert.public_bytes(serialization.Encoding.PEM)
    key_pem = private_key.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    )

    def _atomic_write_secret(dest_path: str, data: bytes) -> None:
        tmp_path = f"{dest_path}.tmp.{os.getpid()}.{secrets.token_hex(6)}"
        try:
            if os.name != "nt":
                fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                try:
                    fh = os.fdopen(fd, "wb")
                except Exception:
                    os.close(fd)
                    raise
                with fh:
                    fh.write(data)
                    fh.flush()
                    os.fsync(fh.fileno())
            else:
                with open(tmp_path, "wb") as fh:
                    fh.write(data)
                    fh.flush()
                    os.fsync(fh.fileno())
                _restrict_file_permissions(tmp_path, is_dir=False)
            last_err: Optional[OSError] = None
            for attempt in range(5):
                try:
                    os.replace(tmp_path, dest_path)
                    _restrict_file_permissions(dest_path, is_dir=False)
                    last_err = None
                    break
                except OSError as exc:
                    last_err = exc
                    time.sleep(0.02 * (attempt + 1))
            if last_err is not None:
                raise last_err
        except Exception:
            try:
                if os.path.exists(tmp_path):
                    os.remove(tmp_path)
            except OSError:
                pass
            raise

    _atomic_write_secret(key_path, key_pem)
    _atomic_write_secret(cert_path, cert_pem)

    fp = cert.fingerprint(hashes.SHA256()).hex()
    logger.info(f"Generated ECDSA P-256 SAN TLS certificate ({fp[:16]}...) in {target_dir}")
    return cert_path, key_path, fp


def _is_cert_valid_and_fresh(
    cert_path: str,
    required_ips: Optional[Iterable[str]] = None,
    key_path: Optional[str] = None,
) -> bool:
    try:
        from cryptography import x509
        from cryptography.hazmat.primitives import serialization

        with open(cert_path, "rb") as f:
            cert = x509.load_pem_x509_certificate(f.read())
        if key_path is not None:
            with open(key_path, "rb") as kf:
                priv_key = serialization.load_pem_private_key(kf.read(), password=None)
            cert_pub_bytes = cert.public_key().public_bytes(
                serialization.Encoding.DER,
                serialization.PublicFormat.SubjectPublicKeyInfo,
            )
            key_pub_bytes = priv_key.public_key().public_bytes(
                serialization.Encoding.DER,
                serialization.PublicFormat.SubjectPublicKeyInfo,
            )
            if cert_pub_bytes != key_pub_bytes:
                return False
        now = datetime.datetime.now(datetime.timezone.utc)
        not_before = getattr(cert, "not_valid_before_utc", None)
        if not_before is None:
            not_before = cert.not_valid_before.replace(tzinfo=datetime.timezone.utc)
        if not_before > (now + datetime.timedelta(minutes=5)):
            return False
        exp = getattr(cert, "not_valid_after_utc", None)
        if exp is None:
            exp = cert.not_valid_after.replace(tzinfo=datetime.timezone.utc)
        if (exp - now) <= datetime.timedelta(days=14):
            return False
        if required_ips:
            try:
                san_ext = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
                cert_ips = {str(ip) for ip in san_ext.get_values_for_type(x509.IPAddress)}
                for req_ip in required_ips:
                    try:
                        norm = str(ipaddress.ip_address(req_ip))
                        if norm not in cert_ips:
                            return False
                    except ValueError:
                        continue
            except Exception:
                return False
        return True
    except Exception:
        return False


def compute_cert_fingerprint(cert_path: str) -> str:
    """Computes SHA-256 hex digest of an X.509 PEM certificate."""
    try:
        from cryptography import x509
        from cryptography.hazmat.primitives import hashes

        with open(cert_path, "rb") as f:
            cert = x509.load_pem_x509_certificate(f.read())
        return cert.fingerprint(hashes.SHA256()).hex()
    except Exception:
        return ""


def get_certificate_info(cert_path: str) -> Dict[str, Any]:
    """Returns non-sensitive diagnostic metadata for an X.509 PEM certificate."""
    try:
        from cryptography import x509
        from cryptography.hazmat.primitives import hashes

        with open(cert_path, "rb") as f:
            cert = x509.load_pem_x509_certificate(f.read())
        now = datetime.datetime.now(datetime.timezone.utc)
        not_before = getattr(cert, "not_valid_before_utc", None)
        if not_before is None:
            not_before = cert.not_valid_before.replace(tzinfo=datetime.timezone.utc)
        not_after = getattr(cert, "not_valid_after_utc", None)
        if not_after is None:
            not_after = cert.not_valid_after.replace(tzinfo=datetime.timezone.utc)
        san_ips: list[str] = []
        try:
            san_ext = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
            san_ips = sorted(str(ip) for ip in san_ext.get_values_for_type(x509.IPAddress))
        except Exception:
            pass
        days_remaining = max(0, int((not_after - now).total_seconds() // 86400))
        return {
            "valid": True,
            "fingerprint": cert.fingerprint(hashes.SHA256()).hex(),
            "not_before": not_before.isoformat(),
            "not_after": not_after.isoformat(),
            "days_remaining": days_remaining,
            "san_ips": san_ips,
        }
    except Exception:
        return {"valid": False, "fingerprint": "", "days_remaining": 0, "san_ips": []}


def build_server_ssl_context(
    cert_dir: Optional[str] = None,
    extra_ips: Optional[Iterable[str]] = None,
) -> Tuple[ssl.SSLContext, str]:
    """Builds hardened TLS 1.2/1.3 server SSLContext + returns SHA-256 fingerprint."""
    cert_path, key_path, fp = ensure_tls_certificate(cert_dir=cert_dir, extra_ips=extra_ips)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.options |= getattr(ssl, "OP_NO_COMPRESSION", 0)
    ctx.options |= getattr(ssl, "OP_CIPHER_SERVER_PREFERENCE", 0)
    try:
        ctx.set_ciphers("ECDHE+AESGCM:ECDHE+CHACHA20:!aNULL:!eNULL:!MD5:!RC4:!DES:!3DES")
    except ssl.SSLError:
        pass
    ctx.load_cert_chain(certfile=cert_path, keyfile=key_path)
    return ctx, fp
