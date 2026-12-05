"""
Autonomous AI NetController Host Agent & OS Bridge
Ultra-Low Latency Binary Daemon (Windows & Linux)
---------------------------------------------------------------------
Security & Architecture Hardening:
- Constant-Time HMAC-SHA256 Auth (hmac.compare_digest) & Nonce Replay Guards
- Strict Pre-Authentication Firewall (Unauthenticated frames dropped instantly)
- Windows Kernel Job Object Isolation (256MB Hard RAM Ceiling & KILL_ON_JOB_CLOSE)
- Process Handle Leak Prevention (CloseHandle called immediately on injection)
- Command Subprocess Execution Timeouts (15s auto-kill preventing hung processes)
- Thread-Safe Screen Frame Grabber with Reusable Preallocated Buffers
- Graceful Shutdown & Zero-Resource Leak Cleanup (mDNS, WebSockets, Executor, Tray)
"""

import asyncio
import ctypes
from ctypes import wintypes
import functools
import hashlib
import hmac
import io
import json
import logging
import math
import os
import platform
import re
import secrets
import shlex
import socket
import struct
import sys
import threading
import time
import types
import zlib
import base64
from collections import OrderedDict
from dataclasses import dataclass
from pathlib import Path
import ipaddress
from concurrent.futures import ThreadPoolExecutor
from typing import Dict, List, Optional, Set, Tuple, Any

try:
    import numpy as np
except ImportError:
    np = None

def is_local_or_private_ip(ip_str: str) -> bool:
    """Returns True if IP is localhost, link-local, or private RFC1918 LAN address."""
    if not isinstance(ip_str, str):
        return False
    clean = ip_str.strip()
    if "%" in clean:
        clean = clean.split("%", 1)[0]
    try:
        ip = ipaddress.ip_address(clean)
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
            ip = ip.ipv4_mapped
        return ip.is_loopback or ip.is_private or ip.is_link_local
    except ValueError:
        return False

# Ensure sibling modules in agent/ directory are always importable
_AGENT_DIR = os.path.dirname(os.path.abspath(__file__))
if _AGENT_DIR not in sys.path:
    sys.path.insert(0, _AGENT_DIR)

# Third-party dependencies (with graceful stdlib fallbacks)
try:
    import websockets
except ImportError:
    websockets = None

WebSocketServerProtocol = Any

try:
    import psutil
except ImportError:
    psutil = None

try:
    import mss
except ImportError:
    mss = None

try:
    from PIL import Image, features as pil_features
except ImportError:
    Image = None
    pil_features = None

try:
    from turbojpeg import TurboJPEG, TJPF_RGB, TJPF_BGRX, TJSAMP_420, TJSAMP_444, TJFLAG_FASTDCT
except ImportError:
    try:
        from turbojpeg import TurboJPEG, TJPF_RGB, TJPF_BGRX, TJSAMP_420, TJFLAG_FASTDCT
        TJSAMP_444 = 0
    except ImportError:
        TurboJPEG = None
        TJPF_RGB = 0
        TJPF_BGRX = 3
        TJSAMP_420 = 2
        TJSAMP_444 = 0
        TJFLAG_FASTDCT = 2048

dxcam = None
bettercam = None
if platform.system() == "Windows" and os.environ.get("AI_HEADLESS") != "1":
    try:
        import dxcam  # type: ignore[no-redef]
    except Exception:
        dxcam = None
    if dxcam is None:
        try:
            import bettercam  # type: ignore[no-redef]
        except Exception:
            bettercam = None

try:
    from zeroconf import IPVersion, ServiceInfo
    from zeroconf.asyncio import AsyncZeroconf
except ImportError:
    AsyncZeroconf = None
    ServiceInfo = None
    IPVersion = None

def _has_desktop_display() -> bool:
    """Returns True if an interactive GUI display is available (avoids X11 errors on headless Linux)."""
    if os.environ.get("AI_HEADLESS") == "1":
        return False
    if platform.system() in ("Windows", "Darwin"):
        return True
    return bool(os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))


try:
    if _has_desktop_display():
        import pystray
    else:
        pystray = None
except Exception:
    pystray = None

try:
    if _has_desktop_display():
        import pyautogui
        pyautogui.FAILSAFE = False  # Avoid exceptions when trackpad coordinates reach edge
    else:
        pyautogui = None
except Exception:
    pyautogui = None

try:
    from host_file_writer import HostFileWriter
except ImportError:
    try:
        from agent.host_file_writer import HostFileWriter
    except ImportError:
        HostFileWriter = None

try:
    from command_ast_firewall import CommandASTFirewall
except ImportError:
    try:
        from agent.command_ast_firewall import CommandASTFirewall
    except ImportError:
        CommandASTFirewall = None

try:
    from network_fuzzer_shield import NetworkFuzzerShield, ChaosProfile, ConnectionState
except ImportError:
    try:
        from agent.network_fuzzer_shield import NetworkFuzzerShield, ChaosProfile, ConnectionState
    except ImportError:
        NetworkFuzzerShield = None
        ChaosProfile = None
        ConnectionState = None

try:
    from multi_monitor_streamer import MultiMonitorStreamer
except ImportError:
    try:
        from agent.multi_monitor_streamer import MultiMonitorStreamer
    except ImportError:
        MultiMonitorStreamer = None

try:
    from protocol_v2 import (
        CODEC_H264_ANNEXB,
        CODEC_JPEG,
        CODEC_WEBP,
        DirtyRectTile,
        FLAG_FRAME_META,
        FRAME_FLAG_CHROMA_444,
        FRAME_FLAG_DIRTY_RECTS,
        FRAME_FLAG_KEYFRAME,
        FRAME_FLAG_SETTLING,
        MAX_DIRTY_RECT_TILES,
        NormalizedClientCaps,
        normalize_client_caps,
        pack_dirty_rect_tiles,
        pack_frame_envelope,
        parse_frame_ack,
    )
except ImportError:
    try:
        from agent.protocol_v2 import (
            CODEC_H264_ANNEXB,
            CODEC_JPEG,
            CODEC_WEBP,
            DirtyRectTile,
            FLAG_FRAME_META,
            FRAME_FLAG_CHROMA_444,
            FRAME_FLAG_DIRTY_RECTS,
            FRAME_FLAG_KEYFRAME,
            FRAME_FLAG_SETTLING,
            MAX_DIRTY_RECT_TILES,
            NormalizedClientCaps,
            normalize_client_caps,
            pack_dirty_rect_tiles,
            pack_frame_envelope,
            parse_frame_ack,
        )
    except ImportError:
        CODEC_H264_ANNEXB = 2
        CODEC_JPEG = 0
        CODEC_WEBP = 1
        DirtyRectTile = None  # type: ignore[assignment,misc]
        FLAG_FRAME_META = 0x10
        FRAME_FLAG_CHROMA_444 = 0x04
        FRAME_FLAG_DIRTY_RECTS = 0x02
        FRAME_FLAG_KEYFRAME = 0x01
        FRAME_FLAG_SETTLING = 0x08
        MAX_DIRTY_RECT_TILES = 64
        NormalizedClientCaps = None  # type: ignore[assignment,misc]
        normalize_client_caps = None  # type: ignore[assignment]
        pack_dirty_rect_tiles = None  # type: ignore[assignment]
        pack_frame_envelope = None  # type: ignore[assignment]
        parse_frame_ack = None  # type: ignore[assignment]

PROTOCOL_V2_VERSION = 2

try:
    from stream_abr import EffectiveStreamTarget, StreamAbrManager
except ImportError:
    try:
        from agent.stream_abr import EffectiveStreamTarget, StreamAbrManager
    except ImportError:
        EffectiveStreamTarget = None  # type: ignore[assignment,misc]
        StreamAbrManager = None  # type: ignore[assignment,misc]

try:
    from dxgi_capture import (
        DxgiDesktopDuplicator,
        WinTimerPeriodGuard,
        coalesce_dirty_rects,
        compute_numpy_dirty_rects,
    )
except ImportError:
    try:
        from agent.dxgi_capture import (
            DxgiDesktopDuplicator,
            WinTimerPeriodGuard,
            coalesce_dirty_rects,
            compute_numpy_dirty_rects,
        )
    except ImportError:
        DxgiDesktopDuplicator = None  # type: ignore[assignment,misc]
        WinTimerPeriodGuard = None  # type: ignore[assignment,misc]
        coalesce_dirty_rects = None  # type: ignore[assignment]
        compute_numpy_dirty_rects = None  # type: ignore[assignment]

try:
    from hw_video_encoder import MediaFoundationH264Encoder
except ImportError:
    try:
        from agent.hw_video_encoder import MediaFoundationH264Encoder
    except ImportError:
        MediaFoundationH264Encoder = None  # type: ignore[assignment,misc]

try:
    from ai_host_companion import (
        collect_host_health_snapshot,
        discover_installed_apps,
        launch_verified_app,
        load_host_memory,
        update_host_memory,
    )
except ImportError:
    try:
        from agent.ai_host_companion import (
            collect_host_health_snapshot,
            discover_installed_apps,
            launch_verified_app,
            load_host_memory,
            update_host_memory,
        )
    except ImportError:
        collect_host_health_snapshot = None
        discover_installed_apps = None
        launch_verified_app = None
        load_host_memory = None
        update_host_memory = None

try:
    from crypto_vault import (
        HostCryptoVault,
        SlidingWindowReplayProtector,
        FallbackCurve25519,
        FallbackChaCha20Poly1305,
        fast_x25519_generate_keypair,
        fast_x25519_shared_secret,
        fast_chacha20_encrypt,
        fast_chacha20_decrypt,
        hkdf_extract_and_expand,
        scrub_memory,
    )
except ImportError:
    try:
        from agent.crypto_vault import (
            HostCryptoVault,
            SlidingWindowReplayProtector,
            FallbackCurve25519,
            FallbackChaCha20Poly1305,
            fast_x25519_generate_keypair,
            fast_x25519_shared_secret,
            fast_chacha20_encrypt,
            fast_chacha20_decrypt,
            hkdf_extract_and_expand,
            scrub_memory,
        )
    except ImportError:
        HostCryptoVault = None
        SlidingWindowReplayProtector = None
        FallbackCurve25519 = None
        FallbackChaCha20Poly1305 = None
        fast_x25519_generate_keypair = None
        fast_x25519_shared_secret = None
        fast_chacha20_encrypt = None
        fast_chacha20_decrypt = None
        hkdf_extract_and_expand = None
        scrub_memory = None

try:
    import pyperclip
except Exception:
    pyperclip = None

try:
    from windows_integration import (
        SingleInstanceGuard,
        check_port_available,
        create_desktop_shortcut,
        create_start_menu_shortcut,
        get_windows_autostart_enabled,
        set_windows_autostart,
        show_uninstall_dialog,
        show_install_dialog,
        perform_full_uninstall,
    )
except ImportError:
    try:
        from agent.windows_integration import (
            SingleInstanceGuard,
            check_port_available,
            create_desktop_shortcut,
            create_start_menu_shortcut,
            get_windows_autostart_enabled,
            set_windows_autostart,
            show_uninstall_dialog,
            show_install_dialog,
            perform_full_uninstall,
        )
    except ImportError:
        SingleInstanceGuard = None
        check_port_available = None
        create_desktop_shortcut = None
        create_start_menu_shortcut = None
        get_windows_autostart_enabled = None
        set_windows_autostart = None
        show_uninstall_dialog = None
        show_install_dialog = None
        perform_full_uninstall = None

try:
    from icon_assets import get_icon_image
except ImportError:
    try:
        from agent.icon_assets import get_icon_image
    except ImportError:
        get_icon_image = lambda size=64: None

try:
    from daemon_config import (
        get_app_version,
        get_config_path,
        get_config_revision,
        load_config,
        save_config,
    )
except ImportError:
    try:
        from agent.daemon_config import (
            get_app_version,
            get_config_path,
            get_config_revision,
            load_config,
            save_config,
        )
    except ImportError:
        def _ephemeral_config():
            return {
                "pairing_pin": f"{secrets.randbelow(900000) + 100000}",
                "pairing_token": f"ainet_{secrets.token_hex(24)}",
                "pin_issued_at": int(time.time()),
            }
        load_config = _ephemeral_config
        save_config = lambda cfg: False
        get_config_path = lambda: ""
        get_config_revision = lambda: 0
        get_app_version = lambda: "0.130.0"

try:
    import _version as _ver_mod  # type: ignore
except ImportError:
    try:
        from agent import _version as _ver_mod  # type: ignore
    except ImportError:
        _ver_mod = None

APP_PROTOCOL_VERSION = int(getattr(_ver_mod, "PROTOCOL_VERSION", 3) or 3)
MIN_COMPATIBLE_PROTOCOL_VERSION = 2
MIN_COMPATIBLE_CLIENT_VERSION = str(getattr(_ver_mod, "MIN_COMPATIBLE_CLIENT", "0.120.0") or "0.120.0")

try:
    from tls_manager import build_server_ssl_context, compute_cert_fingerprint
except ImportError:
    try:
        from agent.tls_manager import build_server_ssl_context, compute_cert_fingerprint
    except ImportError:
        build_server_ssl_context = None  # type: ignore[assignment]
        compute_cert_fingerprint = None  # type: ignore[assignment]

# Guard sys.stdout / sys.stderr in PyInstaller console=False (windowed) builds
if sys.stdout is None:
    sys.stdout = open(os.devnull, "w", encoding="utf-8")
if sys.stderr is None:
    sys.stderr = open(os.devnull, "w", encoding="utf-8")

# Configure logging with high-performance minimal formatter
logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s [%(levelname)s] [%(name)s] %(message)s',
    datefmt='%H:%M:%S'
)
logger = logging.getLogger("AI-NetController-Agent")

# =====================================================================
# PROTOCOL DEFINITION & CONSTANTS
# =====================================================================
MAGIC = b'\xC5\x71'  # 2-byte magic identifier
_HEADER_STRUCT = struct.Struct('!2sBBII')  # Total: 12 bytes
HEADER_SIZE = _HEADER_STRUCT.size
MAX_PAYLOAD_SIZE = 10 * 1024 * 1024  # 10 MB maximum allowed payload
MAX_WIRE_FRAME_SIZE = MAX_PAYLOAD_SIZE + HEADER_SIZE + 64
MAX_NONCE_AGE_SECONDS = 10.0  # Nonce expiry time for auth handshake
PIN_TTL_SECONDS = 900.0  # Pairing PIN expires after 15 minutes unless regenerated
MAX_CONCURRENT_CLIENTS = 32
MAX_CONNECTIONS_PER_IP = 8

# Canonical Binary Opcodes
OP_PING = 0x01            # 1: Ping / Heartbeat
OP_TELEMETRY = 0x02       # 2: Telemetry Frame (CPU, RAM, Disks, GPU, Active Process)
OP_FRAME = 0x03           # 3: Screen Frame (Compressed JPEG Payload)
OP_SHELL = 0x04           # 4: Shell Output Stream Chunk (stdout/stderr)
OP_HITL = 0x05            # 5: Human-in-the-Loop Security Interrupt
OP_AUTH = 0x06            # 6: Auth Handshake & Nonce Challenge
OP_CLIP = 0x07            # 7: Bidirectional Clipboard Sync
OP_INPUT = 0x08           # 8: Remote Virtual Input (Trackpad & Keystrokes)
OP_AUDIO = 0x09           # 9: Remote Audio & Media Session Control
OP_VIEWPORT_RESIZE = 0x0A # 10: Viewport Bounds Negotiation
OP_LLM_STREAM = 0x0B      # 11: Local LLM Chunk Stream
OP_FILE_TRANSFER = 0x0C   # 12: Chunked Zero-Trust File Transfer
OP_DISPLAY_ENUM = 0x0D    # 13: Multi-Monitor Display Enumeration & Switching
OP_FRAME_ACK = 0x0E       # 14: Client Frame Decode ACK (Backpressure Credit)
OP_AI_CONTROL = 0x0F      # 15: Structured AI Companion Control, App Discovery & Per-PC Memory Sync
OP_HELLO = 0x10           # 16: Version & Capability Negotiation Handshake
OP_UPDATE_TRIGGER = 0x11  # 17: Signed Self-Update Check, Manifest Relay & Apply Trigger
OP_FRAME_SYNC = 0xED      # 237: Keyframe / Stream Resynchronization Request
OP_ERR = 0xEE             # 238: Structured Error Packet

# LAN UDP Discovery protocol constants (never advertises secrets, PINs, or tokens)
DEFAULT_DISCOVERY_UDP_PORT = 8766
DISCOVERY_PROTOCOL_TOKEN = "CST_DISCOVER_V1"
DISCOVERY_PROBE_BYTES = b"CST_DISCOVER_V1"
AGENT_DISCOVERY_VERSION = get_app_version()

# Explicit environment secret override (optional, never hardcoded)
_env_secret_raw = os.environ.get("AI_AGENT_SECRET") or os.environ.get("CST_AGENT_SECRET") or ""
SHARED_SECRET = _env_secret_raw.strip().encode("utf-8")

# High-risk command keywords requiring Human-In-The-Loop confirmation
CRITICAL_COMMAND_PATTERNS = {
    "rmdir", "del /f", "format", "diskpart", "shutdown", "reboot",
    "stop-service", "drop table", "mkfs", "dd if=", "chmod 777",
    "rm -rf", "taskkill", "stop-process", "remove-item"
}

# Windows SendInput, Cursor & Desktop Lock ctypes bindings (defined once at module level)
_WIN_USER32_LOCK_BOUND = False
_WIN_CURSOR_APIS_BOUND = False
if platform.system() == "Windows":
    class _WIN_KEYBDINPUT(ctypes.Structure):
        _fields_ = [
            ("wVk", wintypes.WORD),
            ("wScan", wintypes.WORD),
            ("dwFlags", wintypes.DWORD),
            ("time", wintypes.DWORD),
            ("dwExtraInfo", ctypes.c_size_t),
        ]

    class _WIN_MOUSEINPUT(ctypes.Structure):
        _fields_ = [
            ("dx", wintypes.LONG),
            ("dy", wintypes.LONG),
            ("mouseData", wintypes.DWORD),
            ("dwFlags", wintypes.DWORD),
            ("time", wintypes.DWORD),
            ("dwExtraInfo", ctypes.c_size_t),
        ]

    class _WIN_INPUT_UNION(ctypes.Union):
        _fields_ = [("ki", _WIN_KEYBDINPUT), ("mi", _WIN_MOUSEINPUT)]

    class _WIN_INPUT(ctypes.Structure):
        _fields_ = [("type", wintypes.DWORD), ("u", _WIN_INPUT_UNION)]

    class _WIN_POINT(ctypes.Structure):
        _fields_ = [("x", wintypes.LONG), ("y", wintypes.LONG)]

    class _WIN_CURSORINFO(ctypes.Structure):
        _fields_ = [
            ("cbSize", wintypes.DWORD),
            ("flags", wintypes.DWORD),
            ("hCursor", wintypes.HANDLE),
            ("ptScreenPos", _WIN_POINT),
        ]

    class _WIN_ICONINFO(ctypes.Structure):
        _fields_ = [
            ("fIcon", wintypes.BOOL),
            ("xHotspot", wintypes.DWORD),
            ("yHotspot", wintypes.DWORD),
            ("hbmMask", wintypes.HBITMAP),
            ("hbmColor", wintypes.HBITMAP),
        ]

    class _WIN_BITMAPINFOHEADER(ctypes.Structure):
        _fields_ = [
            ("biSize", wintypes.DWORD),
            ("biWidth", wintypes.LONG),
            ("biHeight", wintypes.LONG),
            ("biPlanes", wintypes.WORD),
            ("biBitCount", wintypes.WORD),
            ("biCompression", wintypes.DWORD),
            ("biSizeImage", wintypes.DWORD),
            ("biXPelsPerMeter", wintypes.LONG),
            ("biYPelsPerMeter", wintypes.LONG),
            ("biClrUsed", wintypes.DWORD),
            ("biClrImportant", wintypes.DWORD),
        ]

_WIN_USER32_INPUT_BOUND = False
_WIN_CLIPBOARD_BOUND = False
_CF_UNICODETEXT = 13
_GMEM_MOVEABLE = 0x0002


def _ensure_win32_clipboard():
    global _WIN_CLIPBOARD_BOUND
    u32 = ctypes.windll.user32
    k32 = ctypes.windll.kernel32
    if not _WIN_CLIPBOARD_BOUND:
        u32.OpenClipboard.argtypes = [wintypes.HWND]
        u32.OpenClipboard.restype = wintypes.BOOL
        u32.CloseClipboard.argtypes = []
        u32.CloseClipboard.restype = wintypes.BOOL
        u32.EmptyClipboard.argtypes = []
        u32.EmptyClipboard.restype = wintypes.BOOL
        u32.IsClipboardFormatAvailable.argtypes = [wintypes.UINT]
        u32.IsClipboardFormatAvailable.restype = wintypes.BOOL
        u32.GetClipboardData.argtypes = [wintypes.UINT]
        u32.GetClipboardData.restype = wintypes.HANDLE
        u32.SetClipboardData.argtypes = [wintypes.UINT, wintypes.HANDLE]
        u32.SetClipboardData.restype = wintypes.HANDLE
        k32.GlobalAlloc.argtypes = [wintypes.UINT, ctypes.c_size_t]
        k32.GlobalAlloc.restype = wintypes.HGLOBAL
        k32.GlobalLock.argtypes = [wintypes.HGLOBAL]
        k32.GlobalLock.restype = ctypes.c_void_p
        k32.GlobalUnlock.argtypes = [wintypes.HGLOBAL]
        k32.GlobalUnlock.restype = wintypes.BOOL
        k32.GlobalFree.argtypes = [wintypes.HGLOBAL]
        k32.GlobalFree.restype = wintypes.HGLOBAL
        k32.GlobalSize.argtypes = [wintypes.HGLOBAL]
        k32.GlobalSize.restype = ctypes.c_size_t
        _WIN_CLIPBOARD_BOUND = True
    return u32, k32


def _win32_clipboard_set(text: str) -> bool:
    """Writes UTF-16 text to the Windows clipboard natively without spawning clip.exe."""
    if platform.system() != "Windows":
        return False
    try:
        u32, k32 = _ensure_win32_clipboard()
        encoded = (str(text) + "\x00").encode("utf-16-le")
        opened = False
        for _ in range(6):
            if u32.OpenClipboard(None):
                opened = True
                break
            time.sleep(0.015)
        if not opened:
            return False
        try:
            if not u32.EmptyClipboard():
                return False
            h_mem = k32.GlobalAlloc(_GMEM_MOVEABLE, len(encoded))
            if not h_mem:
                return False
            ptr = k32.GlobalLock(h_mem)
            if not ptr:
                k32.GlobalFree(h_mem)
                return False
            try:
                ctypes.memmove(ptr, encoded, len(encoded))
            finally:
                k32.GlobalUnlock(h_mem)
            if not u32.SetClipboardData(_CF_UNICODETEXT, h_mem):
                k32.GlobalFree(h_mem)
                return False
            return True
        finally:
            u32.CloseClipboard()
    except Exception:
        return False


def _win32_clipboard_get(max_chars: int = 524_288) -> Optional[str]:
    """Reads UTF-16 text from the Windows clipboard natively with GlobalSize bounds and lock-contention retry."""
    if platform.system() != "Windows":
        return None
    try:
        u32, k32 = _ensure_win32_clipboard()
        if not u32.IsClipboardFormatAvailable(_CF_UNICODETEXT):
            return ""
        opened = False
        for _ in range(6):
            if u32.OpenClipboard(None):
                opened = True
                break
            time.sleep(0.015)
        if not opened:
            return None
        try:
            h_data = u32.GetClipboardData(_CF_UNICODETEXT)
            if not h_data:
                return ""
            byte_size = int(k32.GlobalSize(h_data) or 0)
            if byte_size < 2:
                return ""
            ptr = k32.GlobalLock(h_data)
            if not ptr:
                return ""
            try:
                max_wchars = min(max_chars, byte_size // 2)
                raw_text = ctypes.wstring_at(ptr, max_wchars)
                nul_idx = raw_text.find("\x00")
                return raw_text[:nul_idx] if nul_idx >= 0 else raw_text
            finally:
                k32.GlobalUnlock(h_data)
        finally:
            u32.CloseClipboard()
    except Exception:
        return None


_SM_XVIRTUALSCREEN = 76
_SM_YVIRTUALSCREEN = 77
_SM_CXVIRTUALSCREEN = 78
_SM_CYVIRTUALSCREEN = 79
_MOUSEEVENTF_MOVE = 0x0001
_MOUSEEVENTF_LEFTDOWN = 0x0002
_MOUSEEVENTF_LEFTUP = 0x0004
_MOUSEEVENTF_RIGHTDOWN = 0x0008
_MOUSEEVENTF_RIGHTUP = 0x0010
_MOUSEEVENTF_MIDDLEDOWN = 0x0020
_MOUSEEVENTF_MIDDLEUP = 0x0040
_MOUSEEVENTF_WHEEL = 0x0800
_MOUSEEVENTF_HWHEEL = 0x1000
_MOUSEEVENTF_VIRTUALDESK = 0x4000
_MOUSEEVENTF_ABSOLUTE = 0x8000
_WIN_MOUSE_BUTTON_FLAGS = {
    "left": (_MOUSEEVENTF_LEFTDOWN, _MOUSEEVENTF_LEFTUP),
    "right": (_MOUSEEVENTF_RIGHTDOWN, _MOUSEEVENTF_RIGHTUP),
    "middle": (_MOUSEEVENTF_MIDDLEDOWN, _MOUSEEVENTF_MIDDLEUP),
}


def _should_use_win32_sendinput() -> bool:
    """Uses Win32 SendInput only on real Windows sessions when pyautogui/ctypes are not mocked."""
    if platform.system() != "Windows":
        return False
    if os.environ.get("AI_HEADLESS") == "1":
        return False
    if pyautogui is None or not isinstance(pyautogui, types.ModuleType) or type(pyautogui) is not types.ModuleType:
        return False
    if getattr(pyautogui, "__name__", "") != "pyautogui":
        return False
    if type(getattr(pyautogui, "moveTo", None)) is not types.FunctionType:
        return False
    if type(ctypes) is not types.ModuleType:
        return False
    return True


def _ensure_win32_sendinput():
    global _WIN_USER32_INPUT_BOUND
    u32 = ctypes.windll.user32
    if not _WIN_USER32_INPUT_BOUND:
        u32.SendInput.argtypes = [wintypes.UINT, ctypes.c_void_p, ctypes.c_int]
        u32.SendInput.restype = wintypes.UINT
        u32.GetSystemMetrics.argtypes = [ctypes.c_int]
        u32.GetSystemMetrics.restype = ctypes.c_int
        _WIN_USER32_INPUT_BOUND = True
    return u32


def _win32_virtual_desktop_coords(x: int, y: int) -> Tuple[int, int]:
    u32 = _ensure_win32_sendinput()
    vx = int(u32.GetSystemMetrics(_SM_XVIRTUALSCREEN))
    vy = int(u32.GetSystemMetrics(_SM_YVIRTUALSCREEN))
    vw = int(u32.GetSystemMetrics(_SM_CXVIRTUALSCREEN))
    vh = int(u32.GetSystemMetrics(_SM_CYVIRTUALSCREEN))
    if vw <= 0:
        vw = max(1, int(u32.GetSystemMetrics(0)))
    if vh <= 0:
        vh = max(1, int(u32.GetSystemMetrics(1)))
    nx = max(0, min(65535, ((int(x) - vx) * 65536 + vw - 1) // max(1, vw)))
    ny = max(0, min(65535, ((int(y) - vy) * 65536 + vh - 1) // max(1, vh)))
    return nx, ny


def _win32_send_mouse_events(events: List[Tuple[int, int, int, int]]) -> bool:
    if platform.system() != "Windows" or not events:
        return False
    try:
        u32 = _ensure_win32_sendinput()
        arr = (_WIN_INPUT * len(events))(
            *(
                _WIN_INPUT(
                    type=0,
                    u=_WIN_INPUT_UNION(
                        mi=_WIN_MOUSEINPUT(
                            dx=int(dx),
                            dy=int(dy),
                            mouseData=int(data) & 0xFFFFFFFF,
                            dwFlags=int(flags),
                            time=0,
                            dwExtraInfo=0,
                        )
                    ),
                )
                for dx, dy, data, flags in events
            )
        )
        sent = int(u32.SendInput(len(events), ctypes.byref(arr), ctypes.sizeof(_WIN_INPUT)))
        return sent == len(events)
    except Exception:
        return False


def _win32_mouse_move_abs(x: int, y: int) -> bool:
    try:
        nx, ny = _win32_virtual_desktop_coords(x, y)
        return _win32_send_mouse_events([
            (nx, ny, 0, _MOUSEEVENTF_MOVE | _MOUSEEVENTF_ABSOLUTE | _MOUSEEVENTF_VIRTUALDESK)
        ])
    except Exception:
        return False


def _win32_mouse_button_abs(x: int, y: int, button: str = "left", down: bool = True) -> bool:
    try:
        down_flag, up_flag = _WIN_MOUSE_BUTTON_FLAGS.get(button, _WIN_MOUSE_BUTTON_FLAGS["left"])
        nx, ny = _win32_virtual_desktop_coords(x, y)
        btn_flag = down_flag if down else up_flag
        return _win32_send_mouse_events([
            (nx, ny, 0, _MOUSEEVENTF_MOVE | _MOUSEEVENTF_ABSOLUTE | _MOUSEEVENTF_VIRTUALDESK | btn_flag)
        ])
    except Exception:
        return False


def _win32_mouse_click_abs(x: int, y: int, button: str = "left", double: bool = False) -> bool:
    try:
        is_double = bool(double or button == "double")
        btn_name = "left" if is_double else button
        down_flag, up_flag = _WIN_MOUSE_BUTTON_FLAGS.get(btn_name, _WIN_MOUSE_BUTTON_FLAGS["left"])
        nx, ny = _win32_virtual_desktop_coords(x, y)
        abs_move = _MOUSEEVENTF_MOVE | _MOUSEEVENTF_ABSOLUTE | _MOUSEEVENTF_VIRTUALDESK
        events = [
            (nx, ny, 0, abs_move | down_flag),
            (nx, ny, 0, up_flag),
        ]
        if is_double:
            events.extend([
                (nx, ny, 0, down_flag),
                (nx, ny, 0, up_flag),
            ])
        return _win32_send_mouse_events(events)
    except Exception:
        return False


def _win32_mouse_click_current(button: str = "left", double: bool = False) -> bool:
    try:
        is_double = bool(double or button == "double")
        btn_name = "left" if is_double else button
        down_flag, up_flag = _WIN_MOUSE_BUTTON_FLAGS.get(btn_name, _WIN_MOUSE_BUTTON_FLAGS["left"])
        events = [(0, 0, 0, down_flag), (0, 0, 0, up_flag)]
        if is_double:
            events.extend([(0, 0, 0, down_flag), (0, 0, 0, up_flag)])
        return _win32_send_mouse_events(events)
    except Exception:
        return False


def _win32_mouse_button_current(button: str = "left", down: bool = True) -> bool:
    try:
        down_flag, up_flag = _WIN_MOUSE_BUTTON_FLAGS.get(button, _WIN_MOUSE_BUTTON_FLAGS["left"])
        return _win32_send_mouse_events([(0, 0, 0, down_flag if down else up_flag)])
    except Exception:
        return False


def _win32_mouse_move_rel(dx: int, dy: int) -> bool:
    try:
        return _win32_send_mouse_events([(int(dx), int(dy), 0, _MOUSEEVENTF_MOVE)])
    except Exception:
        return False


def _win32_mouse_scroll(dy: int, dx: int = 0, x: Optional[int] = None, y: Optional[int] = None) -> bool:
    try:
        events: List[Tuple[int, int, int, int]] = []
        if x is not None and y is not None:
            nx, ny = _win32_virtual_desktop_coords(x, y)
            events.append((nx, ny, 0, _MOUSEEVENTF_MOVE | _MOUSEEVENTF_ABSOLUTE | _MOUSEEVENTF_VIRTUALDESK))
        if int(dy) != 0:
            events.append((0, 0, int(dy) & 0xFFFFFFFF, _MOUSEEVENTF_WHEEL))
        if int(dx) != 0:
            events.append((0, 0, int(dx) & 0xFFFFFFFF, _MOUSEEVENTF_HWHEEL))
        if not events:
            return True
        return _win32_send_mouse_events(events)
    except Exception:
        return False


def _discover_turbojpeg() -> Any:
    """Probes bundled and standard Windows libjpeg-turbo paths before default discovery."""
    if TurboJPEG is None:
        return None
    candidates: List[str] = []
    env_dll = os.environ.get("TURBOJPEG_DLL", "").strip()
    if env_dll:
        candidates.append(env_dll)
    meipass = getattr(sys, "_MEIPASS", None)
    if meipass:
        candidates.append(os.path.join(meipass, "turbojpeg.dll"))
    if getattr(sys, "executable", None):
        candidates.append(os.path.join(os.path.dirname(os.path.abspath(sys.executable)), "turbojpeg.dll"))
    candidates.append(os.path.join(_AGENT_DIR, "turbojpeg.dll"))
    if platform.system() == "Windows":
        candidates.extend([
            r"C:\libjpeg-turbo64\bin\turbojpeg.dll",
            r"C:\libjpeg-turbo\bin\turbojpeg.dll",
        ])
    for cand in candidates:
        if cand and os.path.isfile(cand):
            try:
                return TurboJPEG(cand)
            except Exception:
                pass
    return TurboJPEG()


# =====================================================================
# WINDOWS KERNEL JOB OBJECT SUPERVISOR (RESOURCE CONTAINMENT)
# =====================================================================
class WindowsJobSupervisor:
    """
    Manages a single Windows Kernel Job Object for the entire agent process tree.
    Enforces a strict 256MB hard RAM limit and KILL_ON_JOB_CLOSE behavior.
    Guarantees kernel handles are closed immediately to prevent handle leaks.
    """
    def __init__(self, memory_limit_mb: int = 256):
        self._lock = threading.RLock()
        self.memory_limit_mb = int(memory_limit_mb)
        self.is_windows = platform.system() == "Windows"
        self.job_handle = None
        self.kernel32 = None
        self._init_job_object()

    def _init_job_object(self) -> None:
        if not self.is_windows:
            return
        memory_limit_mb = self.memory_limit_mb
        try:
            self.kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)
            self.kernel32.CreateJobObjectW.restype = wintypes.HANDLE
            self.kernel32.CreateJobObjectW.argtypes = [wintypes.LPVOID, wintypes.LPCWSTR]
            self.kernel32.OpenProcess.restype = wintypes.HANDLE
            self.kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
            self.kernel32.AssignProcessToJobObject.restype = wintypes.BOOL
            self.kernel32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
            self.kernel32.CloseHandle.restype = wintypes.BOOL
            self.kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
            self.kernel32.SetInformationJobObject.restype = wintypes.BOOL
            self.kernel32.SetInformationJobObject.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.LPVOID, wintypes.DWORD]
            self.kernel32.TerminateJobObject.restype = wintypes.BOOL
            self.kernel32.TerminateJobObject.argtypes = [wintypes.HANDLE, wintypes.UINT]

            # Create a single persistent job object for this agent
            self.job_handle = self.kernel32.CreateJobObjectW(None, f"AI_Sandbox_Job_{os.getpid()}")
            if not self.job_handle:
                logger.warning("Failed to create Windows Job Object")
                return

            # JOBOBJECT_EXTENDED_LIMIT_INFORMATION setup
            # 0x2000 = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            # 0x0200 = JOB_OBJECT_LIMIT_JOB_MEMORY
            # 0x0100 = JOB_OBJECT_LIMIT_PROCESS_MEMORY
            job_object_limit_kill_on_job_close = 0x2000
            job_object_limit_job_memory = 0x0200
            job_object_limit_process_memory = 0x0100

            class IoCounters(ctypes.Structure):
                _fields_ = [
                    ('ReadOperationCount', ctypes.c_uint64),
                    ('WriteOperationCount', ctypes.c_uint64),
                    ('OtherOperationCount', ctypes.c_uint64),
                    ('ReadTransferCount', ctypes.c_uint64),
                    ('WriteTransferCount', ctypes.c_uint64),
                    ('OtherTransferCount', ctypes.c_uint64),
                ]

            class JobObjectBasicLimitInformation(ctypes.Structure):
                _fields_ = [
                    ('PerProcessUserTimeLimit', ctypes.c_int64),
                    ('PerJobUserTimeLimit', ctypes.c_int64),
                    ('LimitFlags', wintypes.DWORD),
                    ('MinimumWorkingSetSize', ctypes.c_size_t),
                    ('MaximumWorkingSetSize', ctypes.c_size_t),
                    ('ActiveProcessLimit', wintypes.DWORD),
                    ('Affinity', ctypes.c_size_t),
                    ('PriorityClass', wintypes.DWORD),
                    ('SchedulingClass', wintypes.DWORD),
                ]

            class JobObjectExtendedLimitInformation(ctypes.Structure):
                _fields_ = [
                    ('BasicLimitInformation', JobObjectBasicLimitInformation),
                    ('IoInfo', IoCounters),
                    ('ProcessMemoryLimit', ctypes.c_size_t),
                    ('JobMemoryLimit', ctypes.c_size_t),
                    ('PeakProcessMemoryLimit', ctypes.c_size_t),
                    ('PeakJobMemoryLimit', ctypes.c_size_t),
                ]

            info = JobObjectExtendedLimitInformation()
            info.BasicLimitInformation.LimitFlags = (
                job_object_limit_kill_on_job_close | job_object_limit_job_memory | job_object_limit_process_memory
            )
            info.JobMemoryLimit = memory_limit_mb * 1024 * 1024  # Enforce hard job memory limit
            info.ProcessMemoryLimit = memory_limit_mb * 1024 * 1024  # Enforce hard process memory limit

            res = self.kernel32.SetInformationJobObject(
                self.job_handle,
                9,  # JobObjectExtendedLimitInformation
                ctypes.byref(info),
                ctypes.sizeof(info)
            )
            if res:
                logger.info(f"Windows Job Object initialized with {memory_limit_mb}MB RAM limit & KILL_ON_JOB_CLOSE")
            else:
                logger.warning("Could not set extended limit info on Job Object")
        except Exception as e:
            logger.warning(f"Windows Job Object configuration warning: {e}")

    def assign_process(self, pid: int) -> bool:
        """Assigns child process to sandbox Job Object and immediately closes process handle."""
        with self._lock:
            if not self.is_windows or not self.job_handle or not self.kernel32:
                return False

            proc_handle = None
            try:
                # PROCESS_SET_QUOTA (0x0100) | PROCESS_TERMINATE (0x0001)
                proc_handle = self.kernel32.OpenProcess(0x0101, False, pid)
                if proc_handle:
                    success = bool(self.kernel32.AssignProcessToJobObject(self.job_handle, proc_handle))
                    return success
            except Exception as e:
                logger.debug(f"Assign process {pid} error: {e}")
                return False
            finally:
                if proc_handle:
                    # Crucial: Close process handle immediately to prevent handle leaks
                    self.kernel32.CloseHandle(proc_handle)
            return False

    def reset(self):
        """Terminates active child processes inside Job Object and opens a fresh supervisor handle."""
        with self._lock:
            if not self.is_windows or not self.kernel32:
                return
            if self.job_handle:
                try:
                    self.kernel32.TerminateJobObject(self.job_handle, 1)
                except Exception as e:
                    logger.error("Error terminating job object: %s", e)
                self.close()
            self._init_job_object()

    def close(self):
        """Clean up the job object handle upon agent termination."""
        with self._lock:
            if self.job_handle and self.kernel32:
                try:
                    self.kernel32.CloseHandle(self.job_handle)
                    self.job_handle = None
                    logger.info("Windows Job Object handle closed cleanly.")
                except Exception as e:
                    logger.debug(f"Job Object close error: {e}")

# Global Job Object Supervisor instance
JOB_SUPERVISOR = WindowsJobSupervisor(memory_limit_mb=256)

# =====================================================================
# PROTOCOL SERIALIZATION UTILITIES
# =====================================================================
def pack_packet(opcode: int, payload: bytes, seq: int = 0, flags: int = 0) -> bytes:
    """Encapsulates payload in a rigid 12-byte header."""
    header = _HEADER_STRUCT.pack(MAGIC, opcode, flags, seq, len(payload))
    return header + payload

def unpack_packet(raw: bytes) -> Optional[Tuple[bytes, int, int, int, int, bytes]]:
    """Unpacks a raw 12-byte framed binary packet into (magic, opcode, flags, seq, length, payload)."""
    if len(raw) < HEADER_SIZE:
        return None
    magic, opcode, flags, seq, length = _HEADER_STRUCT.unpack_from(raw, 0)
    if magic != MAGIC or length > MAX_PAYLOAD_SIZE or len(raw) != HEADER_SIZE + length:
        return None
    payload = raw[HEADER_SIZE:HEADER_SIZE + length]
    return magic, opcode, flags, seq, length, payload

def parse_header(raw: bytes) -> Optional[Tuple[int, int, int, int]]:
    """Validates magic bytes and extracts opcode, flags, seq, and payload length."""
    if len(raw) < HEADER_SIZE:
        return None
    magic, opcode, flags, seq, length = _HEADER_STRUCT.unpack_from(raw, 0)
    if magic != MAGIC or length > MAX_PAYLOAD_SIZE:
        return None
    return opcode, flags, seq, length

# =====================================================================
# LIGHTWEIGHT HARDWARE CURSOR OVERLAY COMPOSITOR (WINDOWS + FALLBACK)
# =====================================================================
class CursorOverlayCompositor:
    """
    Safe, low-overhead mouse cursor compositor for screen capture pipelines.
    - On Windows, MSS omits the hardware mouse cursor; this helper queries
      GetCursorInfo/GetCursorPos and composites either the real Win32 cursor
      icon (via DrawIconEx cached by hCursor, with exact alpha + XOR recovery)
      or a crisp built-in high-contrast arrow overlay.
    - Strictly guarded so headless/CI/Linux/non-interactive sessions never fail
      and never mutate read-only or shared capture buffers in-place.
    """
    _FALLBACK_ARROW_TEMPLATE = (
        "B...........",
        "BB..........",
        "BWB.........",
        "BWWB........",
        "BWWWB.......",
        "BWWWWB......",
        "BWWWWWB.....",
        "BWWWWWWB....",
        "BWWWWWWWB...",
        "BWWWWWWWWB..",
        "BWWWWWWWWWB.",
        "BWWWWWWBBBB.",
        "BWWWBWWB....",
        "BWWB.BWWB...",
        "BWB..BWWB...",
        "BB....BWWB..",
        "B.....BWWB..",
        ".......BB...",
    )
    _MAX_SPRITE_CACHE = 32

    def __init__(self) -> None:
        self._cache_lock = threading.RLock()
        self._sprite_cache: "OrderedDict[int, Tuple[Any, Any, int, int]]" = OrderedDict()
        self._scaled_np_cache: "OrderedDict[Tuple[int, int, int], Tuple[Any, Any, int, int]]" = OrderedDict()
        self._fallback_np: Optional[Tuple[Any, Any, int, int]] = None
        self._fallback_pil: Optional[Tuple[Any, int, int]] = None
        self._pil_cache: "OrderedDict[int, Tuple[Any, Any, int, int]]" = OrderedDict()
        self._scaled_pil_cache: "OrderedDict[Tuple[int, int, int], Tuple[Any, Any, int, int]]" = OrderedDict()

    def clear_caches(self) -> None:
        with self._cache_lock:
            self._sprite_cache.clear()
            self._scaled_np_cache.clear()
            self._pil_cache.clear()
            self._scaled_pil_cache.clear()

    @staticmethod
    def _ensure_win32_bindings() -> Tuple[Any, Any]:
        global _WIN_CURSOR_APIS_BOUND
        u32 = ctypes.windll.user32
        g32 = ctypes.windll.gdi32
        if not _WIN_CURSOR_APIS_BOUND:
            try:
                u32.GetCursorInfo.argtypes = [ctypes.c_void_p]
                u32.GetCursorInfo.restype = wintypes.BOOL
                u32.GetCursorPos.argtypes = [ctypes.c_void_p]
                u32.GetCursorPos.restype = wintypes.BOOL
                u32.GetIconInfo.argtypes = [wintypes.HANDLE, ctypes.c_void_p]
                u32.GetIconInfo.restype = wintypes.BOOL
                u32.GetSystemMetrics.argtypes = [ctypes.c_int]
                u32.GetSystemMetrics.restype = ctypes.c_int
                u32.DrawIconEx.argtypes = [
                    wintypes.HDC,
                    ctypes.c_int,
                    ctypes.c_int,
                    wintypes.HANDLE,
                    ctypes.c_int,
                    ctypes.c_int,
                    wintypes.UINT,
                    wintypes.HBRUSH,
                    wintypes.UINT,
                ]
                u32.DrawIconEx.restype = wintypes.BOOL
                g32.CreateCompatibleDC.argtypes = [wintypes.HDC]
                g32.CreateCompatibleDC.restype = wintypes.HDC
                g32.DeleteDC.argtypes = [wintypes.HDC]
                g32.DeleteDC.restype = wintypes.BOOL
                g32.CreateDIBSection.argtypes = [
                    wintypes.HDC,
                    ctypes.c_void_p,
                    wintypes.UINT,
                    ctypes.POINTER(ctypes.c_void_p),
                    wintypes.HANDLE,
                    wintypes.DWORD,
                ]
                g32.CreateDIBSection.restype = wintypes.HBITMAP
                g32.SelectObject.argtypes = [wintypes.HDC, wintypes.HGDIOBJ]
                g32.SelectObject.restype = wintypes.HGDIOBJ
                g32.DeleteObject.argtypes = [wintypes.HGDIOBJ]
                g32.DeleteObject.restype = wintypes.BOOL
                _WIN_CURSOR_APIS_BOUND = True
            except Exception:
                pass
        return u32, g32

    def get_cursor_screen_state(self) -> Optional[Tuple[int, int, int]]:
        """
        Returns (screen_x, screen_y, hcursor) if cursor is visible on an interactive
        Windows desktop, or None on headless/CI/non-Windows/hidden cursor.
        """
        if platform.system() != "Windows" or os.environ.get("AI_HEADLESS") == "1":
            return None
        try:
            u32, _ = self._ensure_win32_bindings()
            ci = _WIN_CURSORINFO()
            ci.cbSize = ctypes.sizeof(_WIN_CURSORINFO)
            ok = u32.GetCursorInfo(ctypes.byref(ci))
            if isinstance(ok, (int, bool)) and ok:
                # CURSOR_SHOWING = 0x00000001
                if not (int(ci.flags) & 0x00000001):
                    return None
                return (
                    int(ci.ptScreenPos.x),
                    int(ci.ptScreenPos.y),
                    int(ci.hCursor or 0),
                )
            pt = _WIN_POINT()
            ok_pos = u32.GetCursorPos(ctypes.byref(pt))
            if isinstance(ok_pos, (int, bool)) and ok_pos:
                return (int(pt.x), int(pt.y), 0)
        except Exception:
            return None
        return None

    def get_monitor_cursor(
        self,
        mon_left: int,
        mon_top: int,
        mon_width: int,
        mon_height: int,
    ) -> Optional[Tuple[int, int, int]]:
        """Maps desktop cursor into local monitor coordinates if inside bounds."""
        state = self.get_cursor_screen_state()
        if state is None:
            return None
        sx, sy, hcursor = state
        rel_x = sx - mon_left
        rel_y = sy - mon_top
        if 0 <= rel_x < mon_width and 0 <= rel_y < mon_height:
            return (rel_x, rel_y, hcursor)
        return None

    def _get_fallback_arrow_np(self) -> Optional[Tuple[Any, Any, int, int]]:
        if np is None:
            return None
        with self._cache_lock:
            if self._fallback_np is not None:
                return self._fallback_np
            h = len(self._FALLBACK_ARROW_TEMPLATE)
            w = len(self._FALLBACK_ARROW_TEMPLATE[0])
            rgba = np.zeros((h, w, 4), dtype=np.uint8)
            for y, row in enumerate(self._FALLBACK_ARROW_TEMPLATE):
                for x, ch in enumerate(row):
                    if ch == "B":
                        rgba[y, x] = (12, 12, 16, 255)
                    elif ch == "W":
                        rgba[y, x] = (255, 255, 255, 255)
            self._fallback_np = (rgba, None, 0, 0)
            return self._fallback_np

    def _get_fallback_arrow_pil(self) -> Optional[Tuple[Any, int, int]]:
        if Image is None:
            return None
        with self._cache_lock:
            if self._fallback_pil is not None:
                return self._fallback_pil
            h = len(self._FALLBACK_ARROW_TEMPLATE)
            w = len(self._FALLBACK_ARROW_TEMPLATE[0])
            im = Image.new("RGBA", (w, h), (0, 0, 0, 0))
            px = im.load()
            for y, row in enumerate(self._FALLBACK_ARROW_TEMPLATE):
                for x, ch in enumerate(row):
                    if ch == "B":
                        px[x, y] = (12, 12, 16, 255)
                    elif ch == "W":
                        px[x, y] = (255, 255, 255, 255)
            self._fallback_pil = (im, 0, 0)
            return self._fallback_pil

    def _capture_win32_cursor_np(self, hcursor: int) -> Optional[Tuple[Any, Any, int, int]]:
        """Captures an HCURSOR into a trimmed (RGBA, xor_mask, hx, hy) sprite via DrawIconEx."""
        if (
            platform.system() != "Windows"
            or os.environ.get("AI_HEADLESS") == "1"
            or not hcursor
            or np is None
        ):
            return None
        with self._cache_lock:
            if hcursor in self._sprite_cache:
                self._sprite_cache.move_to_end(hcursor)
                return self._sprite_cache[hcursor]

        hdc = None
        hbmp = None
        old_obj = None
        try:
            u32, g32 = self._ensure_win32_bindings()
            size = 32
            try:
                # SM_CXCURSOR = 13: matches system HiDPI cursor size (32/48/64) so hotspot stays aligned
                sys_cx = int(u32.GetSystemMetrics(13))
                if 32 <= sys_cx <= 64:
                    size = sys_cx
            except Exception:
                size = 32

            ii = _WIN_ICONINFO()
            ok_info = u32.GetIconInfo(wintypes.HANDLE(hcursor), ctypes.byref(ii))
            hx, hy = 0, 0
            if isinstance(ok_info, (int, bool)) and ok_info:
                hx = max(0, min(size - 1, int(ii.xHotspot)))
                hy = max(0, min(size - 1, int(ii.yHotspot)))
                if ii.hbmMask:
                    g32.DeleteObject(ii.hbmMask)
                if ii.hbmColor:
                    g32.DeleteObject(ii.hbmColor)

            hdc = g32.CreateCompatibleDC(0)
            if not hdc:
                return None

            bmi = _WIN_BITMAPINFOHEADER()
            bmi.biSize = ctypes.sizeof(_WIN_BITMAPINFOHEADER)
            bmi.biWidth = size
            bmi.biHeight = -size  # top-down DIB
            bmi.biPlanes = 1
            bmi.biBitCount = 32
            bmi.biCompression = 0  # BI_RGB

            bits_ptr = ctypes.c_void_p()
            hbmp = g32.CreateDIBSection(hdc, ctypes.byref(bmi), 0, ctypes.byref(bits_ptr), None, 0)
            if not hbmp or not bits_ptr.value:
                return None

            old_obj = g32.SelectObject(hdc, hbmp)
            buf_size = size * size * 4

            # Pass 1: Draw onto pure black background
            ctypes.memset(bits_ptr.value, 0, buf_size)
            ok1 = u32.DrawIconEx(hdc, 0, 0, wintypes.HANDLE(hcursor), size, size, 0, 0, 0x0003)
            if not (isinstance(ok1, (int, bool)) and ok1):
                return None
            black_bgra = np.frombuffer(ctypes.string_at(bits_ptr.value, buf_size), dtype=np.uint8).reshape((size, size, 4)).copy()

            # Pass 2: Draw onto pure white background to recover true alpha + XOR pixels (e.g. I-Beam)
            ctypes.memset(bits_ptr.value, 255, buf_size)
            ok2 = u32.DrawIconEx(hdc, 0, 0, wintypes.HANDLE(hcursor), size, size, 0, 0, 0x0003)
            if not (isinstance(ok2, (int, bool)) and ok2):
                return None
            white_bgra = np.frombuffer(ctypes.string_at(bits_ptr.value, buf_size), dtype=np.uint8).reshape((size, size, 4)).copy()

            black_rgb = black_bgra[:, :, 2::-1]
            white_rgb = white_bgra[:, :, 2::-1]
            diff = white_rgb.astype(np.int16) - black_rgb.astype(np.int16)
            xor_mask = np.any(diff < 0, axis=2)

            alpha = np.clip(255 - np.max(np.maximum(diff, 0), axis=2), 0, 255).astype(np.uint8)
            alpha[xor_mask] = 0

            visible_mask = (alpha > 8) | xor_mask
            if int(np.count_nonzero(visible_mask)) < 4:
                return None

            ys, xs = np.nonzero(visible_mask)
            y0, y1 = int(ys.min()), int(ys.max()) + 1
            x0, x1 = int(xs.min()), int(xs.max()) + 1

            # Un-premultiply straight RGB for uniform alpha compositing
            safe_a = np.maximum(alpha.astype(np.uint16), 1)[:, :, None]
            straight_rgb = np.clip((black_rgb.astype(np.uint16) * 255) // safe_a, 0, 255).astype(np.uint8)
            straight_rgb[alpha == 0] = 0

            rgba = np.empty((y1 - y0, x1 - x0, 4), dtype=np.uint8)
            rgba[:, :, :3] = straight_rgb[y0:y1, x0:x1]
            rgba[:, :, 3] = alpha[y0:y1, x0:x1]
            xor_crop = xor_mask[y0:y1, x0:x1].copy() if bool(np.any(xor_mask)) else None

            sprite = (rgba, xor_crop, hx - x0, hy - y0)
            with self._cache_lock:
                if len(self._sprite_cache) >= self._MAX_SPRITE_CACHE:
                    self._sprite_cache.popitem(last=False)
                self._sprite_cache[hcursor] = sprite
            return sprite
        except Exception:
            return None
        finally:
            try:
                _, g32 = self._ensure_win32_bindings()
                if hdc and old_obj:
                    g32.SelectObject(hdc, old_obj)
                if hbmp:
                    g32.DeleteObject(hbmp)
                if hdc:
                    g32.DeleteDC(hdc)
            except Exception:
                pass

    def _resolve_np_sprite(self, hcursor: int = 0) -> Optional[Tuple[Any, Any, int, int]]:
        if hcursor:
            native = self._capture_win32_cursor_np(hcursor)
            if native is not None:
                return native
        return self._get_fallback_arrow_np()

    def _scale_np_sprite(
        self,
        hcursor: int,
        sprite: Tuple[Any, Any, int, int],
        scale: float,
    ) -> Tuple[Any, Any, int, int]:
        if scale >= 0.96 or scale <= 0.05 or Image is None or np is None:
            return sprite
        rgba, xor_mask, hx, hy = sprite
        sh, sw = int(rgba.shape[0]), int(rgba.shape[1])
        new_sw = max(6, int(round(sw * scale)))
        new_sh = max(6, int(round(sh * scale)))
        if new_sw >= sw and new_sh >= sh:
            return sprite
        cache_key = (int(hcursor or 0), new_sw, new_sh)
        with self._cache_lock:
            cached = self._scaled_np_cache.get(cache_key)
            if cached is not None:
                self._scaled_np_cache.move_to_end(cache_key)
                return cached
        pil_sp = Image.fromarray(rgba, mode="RGBA").resize((new_sw, new_sh), Image.Resampling.BILINEAR)
        scaled_rgba = np.ascontiguousarray(np.asarray(pil_sp, dtype=np.uint8))
        scaled_xor = None
        if xor_mask is not None:
            xor_u8 = xor_mask.astype(np.uint8) * 255
            xor_im = Image.fromarray(xor_u8, mode="L").resize((new_sw, new_sh), Image.Resampling.NEAREST)
            scaled_xor = np.asarray(xor_im, dtype=np.uint8) > 127
        nhx = max(0, min(new_sw - 1, int(round(hx * new_sw / max(1, sw)))))
        nhy = max(0, min(new_sh - 1, int(round(hy * new_sh / max(1, sh)))))
        out = (scaled_rgba, scaled_xor, nhx, nhy)
        with self._cache_lock:
            if len(self._scaled_np_cache) >= self._MAX_SPRITE_CACHE * 2:
                self._scaled_np_cache.popitem(last=False)
            self._scaled_np_cache[cache_key] = out
        return out

    def composite_on_numpy(
        self,
        frame_arr: Any,
        cursor_x: int,
        cursor_y: int,
        hcursor: int = 0,
        is_bgr: bool = False,
        scale: float = 1.0,
    ) -> bool:
        """
        Alpha-blends cursor sprite onto a writable numpy frame (H, W, 3) RGB or (H, W, 4) BGRA/BGRX.
        Returns True if any cursor pixels were drawn.
        """
        if np is None or frame_arr is None:
            return False
        try:
            if not getattr(frame_arr.flags, "writeable", False):
                return False
            fh, fw = int(frame_arr.shape[0]), int(frame_arr.shape[1])
            if fh <= 0 or fw <= 0 or cursor_x < 0 or cursor_y < 0 or cursor_x >= fw or cursor_y >= fh:
                return False
            sprite = self._resolve_np_sprite(hcursor)
            if sprite is None:
                return False
            if scale < 0.96:
                sprite = self._scale_np_sprite(hcursor, sprite, scale)
            rgba, xor_mask, hx, hy = sprite
            sh, sw = int(rgba.shape[0]), int(rgba.shape[1])

            dx0 = int(cursor_x) - int(hx)
            dy0 = int(cursor_y) - int(hy)
            fx0 = max(0, dx0)
            fy0 = max(0, dy0)
            fx1 = min(fw, dx0 + sw)
            fy1 = min(fh, dy0 + sh)
            if fx0 >= fx1 or fy0 >= fy1:
                return False

            sx0 = fx0 - dx0
            sy0 = fy0 - dy0
            sx1 = sx0 + (fx1 - fx0)
            sy1 = sy0 + (fy1 - fy0)

            roi = frame_arr[fy0:fy1, fx0:fx1, :3]
            sp_rgb = rgba[sy0:sy1, sx0:sx1, :3]
            if is_bgr:
                sp_rgb = sp_rgb[:, :, ::-1]
            sp_a = rgba[sy0:sy1, sx0:sx1, 3:4]

            alpha16 = sp_a.astype(np.uint16)
            inv_alpha16 = 255 - alpha16
            blended = ((sp_rgb.astype(np.uint16) * alpha16 + roi.astype(np.uint16) * inv_alpha16 + 127) // 255).astype(np.uint8)
            if xor_mask is not None:
                xor_sub = xor_mask[sy0:sy1, sx0:sx1]
                if bool(np.any(xor_sub)):
                    blended[xor_sub] = 255 - roi[xor_sub]
            roi[:] = blended
            return True
        except Exception:
            return False

    def composite_on_pil(
        self,
        img: Any,
        cursor_x: int,
        cursor_y: int,
        hcursor: int = 0,
        scale: float = 1.0,
    ) -> bool:
        """Composites cursor sprite onto a Pillow RGB image cleanly without crashing on edges."""
        if Image is None or img is None:
            return False
        try:
            fw, fh = img.size
            if fw <= 0 or fh <= 0 or cursor_x < 0 or cursor_y < 0 or cursor_x >= fw or cursor_y >= fh:
                return False

            pil_im = None
            xor_mask = None
            hx, hy = 0, 0
            if hcursor and np is not None:
                with self._cache_lock:
                    cached = self._pil_cache.get(hcursor)
                    if cached is not None:
                        self._pil_cache.move_to_end(hcursor)
                if cached is not None:
                    pil_im, xor_mask, hx, hy = cached
                else:
                    native = self._capture_win32_cursor_np(hcursor)
                    if native is not None:
                        rgba, xor_mask, hx, hy = native
                        pil_im = Image.fromarray(rgba, mode="RGBA")
                        with self._cache_lock:
                            if len(self._pil_cache) >= self._MAX_SPRITE_CACHE:
                                self._pil_cache.popitem(last=False)
                            self._pil_cache[hcursor] = (pil_im, xor_mask, hx, hy)

            if pil_im is None:
                fb = self._get_fallback_arrow_pil()
                if fb is None:
                    return False
                pil_im, hx, hy = fb

            if 0.05 < scale < 0.96:
                sw, sh = pil_im.size
                new_sw = max(6, int(round(sw * scale)))
                new_sh = max(6, int(round(sh * scale)))
                if new_sw < sw or new_sh < sh:
                    ckey = (int(hcursor or 0), new_sw, new_sh)
                    with self._cache_lock:
                        scached = self._scaled_pil_cache.get(ckey)
                        if scached is not None:
                            self._scaled_pil_cache.move_to_end(ckey)
                    if scached is not None:
                        pil_im, xor_mask, hx, hy = scached
                    else:
                        pil_im = pil_im.resize((new_sw, new_sh), Image.Resampling.BILINEAR)
                        if xor_mask is not None and np is not None:
                            xor_u8 = xor_mask.astype(np.uint8) * 255
                            xor_im = Image.fromarray(xor_u8, mode="L").resize((new_sw, new_sh), Image.Resampling.NEAREST)
                            xor_mask = np.asarray(xor_im, dtype=np.uint8) > 127
                        hx = max(0, min(new_sw - 1, int(round(hx * new_sw / max(1, sw)))))
                        hy = max(0, min(new_sh - 1, int(round(hy * new_sh / max(1, sh)))))
                        with self._cache_lock:
                            if len(self._scaled_pil_cache) >= self._MAX_SPRITE_CACHE * 2:
                                self._scaled_pil_cache.popitem(last=False)
                            self._scaled_pil_cache[ckey] = (pil_im, xor_mask, hx, hy)

            dx0 = int(cursor_x) - int(hx)
            dy0 = int(cursor_y) - int(hy)
            img.paste(pil_im, (dx0, dy0), pil_im)

            if xor_mask is not None and np is not None:
                ys, xs = np.nonzero(xor_mask)
                px = img.load()
                for sy, sx in zip(ys.tolist(), xs.tolist()):
                    tx = dx0 + sx
                    ty = dy0 + sy
                    if 0 <= tx < fw and 0 <= ty < fh:
                        r, g, b = px[tx, ty][:3]
                        px[tx, ty] = (255 - r, 255 - g, 255 - b)
            return True
        except Exception:
            return False


@dataclass
class _CapturedFrame:
    """Snapshot metadata for one slot in the 3-buffer decoupled capture pipeline."""
    slot_idx: int
    seq: int
    ts_us: int
    width: int
    height: int
    left: int
    top: int
    dirty_rects: Optional[List[Tuple[int, int, int, int]]]
    unchanged: bool
    pointer_visible: Optional[bool]
    pointer_x: int
    pointer_y: int
    from_dxgi: bool


# =====================================================================
# HIGH-EFFICIENCY SCREEN CAPTURE PIPELINE (DXGI + H.264 + TURBOJPEG + DIRTY-RECTS)
# =====================================================================
class AdaptiveScreenPipeline:
    """
    Zero-Jank desktop capture & heterogeneous encode pipeline:
    - Decoupled capture thread -> 3-slot triple buffer -> encode worker overlap.
    - Native DXGI Desktop Duplication (multi-adapter) with automatic MSS fallback & cooldown self-healing.
    - Pillow BOX / BILINEAR / LANCZOS downscaling (zero nearest-neighbor aliasing), adaptive 4:4:4/4:2:0 chroma,
      upgraded crisp settling frames, dirty-rect tile batching, and Windows Media Foundation H.264.
    """
    def __init__(self, target_resolution: Tuple[int, int] = (1920, 1080)):
        if platform.system() == "Windows":
            try:
                u32 = ctypes.windll.user32
                fn = getattr(u32, "SetProcessDpiAwarenessContext", None)
                if fn is not None:
                    fn.argtypes = [ctypes.c_void_p]
                    fn.restype = ctypes.c_bool
                    fn(ctypes.c_void_p(-4))
                else:
                    u32.SetProcessDPIAware()
            except Exception:
                try:
                    ctypes.windll.user32.SetProcessDPIAware()
                except Exception:
                    pass
        self.target_res = (
            max(320, min(5120, int(target_resolution[0]))),
            max(240, min(2160, int(target_resolution[1]))),
        )
        self.target_fps: int = 60
        self.last_frame_hash: Optional[int] = 0
        self._last_diff_sample: Optional[bytes] = None
        self._last_encoded_frame: Optional[bytes] = None
        self.grid_hashes: List[int] = []
        self.consecutive_static = 0
        self.jpeg_quality = 80
        self.chroma_444: bool = False
        self.monitor_index = 1
        self.force_keyframe = False
        self.last_capture_rect: Optional[Tuple[int, int, int, int]] = None
        self.last_stream_size: Optional[Tuple[int, int]] = None
        self._last_capture_err_log: float = 0.0
        self._consecutive_grab_errors: int = 0
        self.show_cursor: bool = os.environ.get("AI_HIDE_CURSOR") != "1"
        self.cursor_compositor = CursorOverlayCompositor()
        self._last_cursor_state: Optional[Tuple[int, int, int]] = None
        self._last_cursor_box: Optional[Tuple[int, int, int, int]] = None
        self.executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="ScreenEncoder")
        self._snapshot_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="SnapshotEncoder")
        self.is_running = True

        # Initialize TurboJPEG
        self.turbo = None
        if TurboJPEG:
            try:
                self.turbo = _discover_turbojpeg()
                logger.info("Hardware TurboJPEG acceleration loaded successfully")
            except Exception as e:
                logger.info(f"TurboJPEG fallback to Pillow: {e}")

        # Thread-local storage for mss instances (mss is not thread-safe across threads)
        self._local = threading.local()
        self._worker_scts = []
        self._sct_lock = threading.Lock()
        self._resize_cache: Optional[Tuple[Tuple[int, int, int, int], Any]] = None
        self._snapshot_resize_cache: Optional[Tuple[Tuple[int, int, int, int], Any]] = None
        self._work_bgra: Optional[Any] = None
        self._scaled_bgrx: Optional[Any] = None
        self._snapshot_bgrx: Optional[Any] = None
        self._dxgi_cam: Any = None
        self._dxgi_mon_idx: Optional[int] = None
        self._dxgi_disabled: bool = False
        self._dxgi_retry_after: float = 0.0
        self._last_dxgi_arr: Optional[Any] = None

        # Native DXGI Desktop Duplication + Media Foundation H.264
        self._dxgi_duplicator = DxgiDesktopDuplicator() if DxgiDesktopDuplicator is not None else None
        self._last_dxgi_full_bgra: Optional[Any] = None
        self._last_dxgi_dims: Tuple[int, int, int, int] = (0, 0, 0, 0)
        self._prev_capture_bgra: Optional[Any] = None
        self._v2_last_frame_dims: Optional[Tuple[int, int]] = None
        self._h264_encoder: Optional[Any] = None
        self._h264_lock = threading.Lock()
        self._h264_probed: Optional[bool] = None
        self._h264_probe_started: bool = False
        self._h264_backend_name: str = ""
        self._h264_needs_idr: bool = True
        self._webp_supported: Optional[bool] = None

        # 2-stage decoupled capture thread -> 3-slot triple buffer
        self._cap_slots: List[Optional[Any]] = [None, None, None]
        self._cap_ready_idx: int = -1
        self._cap_read_idx: int = -1
        self._cap_lock = threading.Lock()
        self._cap_latest_meta: Optional[_CapturedFrame] = None
        self._cap_seq: int = 0
        self._cap_consumed_seq: int = 0
        self._cap_active_event = threading.Event()
        self._cap_stop_event = threading.Event()
        self._cap_wake_event = threading.Event()
        self._cap_thread: Optional[threading.Thread] = None
        self._force_async_capture: bool = False

    def is_webp_supported(self) -> bool:
        if self._webp_supported is None:
            if Image is None:
                self._webp_supported = False
            elif pil_features is not None:
                try:
                    self._webp_supported = bool(pil_features.check("webp"))
                except Exception:
                    self._webp_supported = False
            else:
                self._webp_supported = True
        return bool(self._webp_supported)

    def start_h264_probe_async(self) -> None:
        """Schedules a one-time non-blocking H.264 MFT probe on a background daemon thread."""
        if (
            self._h264_probed is not None
            or self._h264_encoder is not None
            or self._h264_probe_started
        ):
            return
        if (
            MediaFoundationH264Encoder is None
            or platform.system() != "Windows"
            or os.environ.get("AI_HEADLESS") == "1"
            or os.environ.get("AI_DISABLE_MF_H264") == "1"
        ):
            self._h264_probed = False
            return
        self._h264_probe_started = True
        threading.Thread(
            target=self.is_h264_available,
            daemon=True,
            name="H264Probe",
        ).start()

    def is_h264_available_nonblocking(self) -> bool:
        """Returns cached H.264 MFT availability without blocking the event loop."""
        enc = self._h264_encoder
        if enc is not None:
            return bool(enc.available)
        probed = self._h264_probed
        if probed is not None:
            return bool(probed)
        self.start_h264_probe_async()
        return False

    def is_h264_available(self) -> bool:
        if (
            MediaFoundationH264Encoder is None
            or platform.system() != "Windows"
            or os.environ.get("AI_HEADLESS") == "1"
            or os.environ.get("AI_DISABLE_MF_H264") == "1"
        ):
            return False
        with self._h264_lock:
            if self._h264_encoder is not None:
                return bool(self._h264_encoder.available)
            if self._h264_probed is not None:
                return self._h264_probed
            try:
                probe = MediaFoundationH264Encoder(
                    width=1280, height=720, fps=60, bitrate_bps=6_000_000, prefer_hardware=True
                )
                ok = bool(probe.available)
                self._h264_backend_name = probe.backend_name if ok else ""
                probe.close()
                self._h264_probed = ok
            except Exception:
                self._h264_probed = False
            return bool(self._h264_probed)

    def _get_or_init_h264_encoder(
        self, width: int, height: int, fps: int, bitrate_bps: int
    ) -> Optional[Any]:
        if not self.is_h264_available() or MediaFoundationH264Encoder is None:
            return None
        w = max(160, min(4096, int(width) & ~1))
        h = max(90, min(2160, int(height) & ~1))
        f = max(5, min(120, int(fps)))
        bps = max(500_000, min(50_000_000, int(bitrate_bps)))
        with self._h264_lock:
            if self._h264_encoder is None:
                enc = MediaFoundationH264Encoder(
                    width=w, height=h, fps=f, bitrate_bps=bps, prefer_hardware=True
                )
                if not enc.available:
                    self._h264_probed = False
                    enc.close()
                    return None
                self._h264_encoder = enc
                self._h264_backend_name = enc.backend_name
                self._h264_needs_idr = True
                return enc
            if (self._h264_encoder.width, self._h264_encoder.height, self._h264_encoder.fps) != (w, h, f):
                if not self._h264_encoder.reconfigure(w, h, fps=f, bitrate_bps=bps):
                    return None
                self._h264_needs_idr = True
            elif abs(self._h264_encoder.bitrate_bps - bps) > max(250_000, int(self._h264_encoder.bitrate_bps * 0.12)):
                self._h264_encoder.set_bitrate(bps)
            return self._h264_encoder

    def _release_h264_encoder(self) -> None:
        with self._h264_lock:
            enc = self._h264_encoder
            self._h264_encoder = None
            self._h264_needs_idr = True
        if enc is not None:
            try:
                enc.close()
            except Exception:
                pass

    def _is_real_mss(self) -> bool:
        if mss is None or type(mss) is not types.ModuleType:
            return False
        local_sct = getattr(self._local, "sct", None)
        if local_sct is not None and type(local_sct).__module__.split(".")[0] != "mss":
            return False
        get_mss_fn = getattr(self, "_get_mss", None)
        if getattr(get_mss_fn, "__func__", None) is not AdaptiveScreenPipeline._get_mss:
            return False
        return True

    def _can_use_native_dxgi(self) -> bool:
        if platform.system() != "Windows" or os.environ.get("AI_HEADLESS") == "1":
            return False
        if np is None or dxcam is not None or bettercam is not None:
            return False
        if self._dxgi_duplicator is None or not self._dxgi_duplicator.is_available:
            return False
        return self._is_real_mss()

    def _can_use_dxgi(self) -> bool:
        if platform.system() != "Windows" or os.environ.get("AI_HEADLESS") == "1":
            return False
        if self._dxgi_disabled and time.monotonic() < self._dxgi_retry_after:
            return False
        if np is None or (dxcam is None and bettercam is None):
            return False
        self._dxgi_disabled = False
        return self._is_real_mss()

    def _can_use_async_capture(self) -> bool:
        if not self.is_running or np is None:
            return False
        if getattr(type(self), "_grab_and_compress", None) is not None:
            if "_grab_and_compress" in self.__dict__:
                return False
        if self._force_async_capture:
            return True
        return self._is_real_mss() and os.environ.get("AI_HEADLESS") != "1"

    def _release_dxgi_cam(self) -> None:
        cam = self._dxgi_cam
        self._dxgi_cam = None
        self._dxgi_mon_idx = None
        self._last_dxgi_arr = None
        if cam is not None:
            for m_name in ("stop", "release", "close"):
                fn = getattr(cam, m_name, None)
                if callable(fn):
                    try:
                        fn()
                    except Exception:
                        pass

    def _grab_dxgi_frame(self, monitor_idx: int, expected_w: int, expected_h: int) -> Optional[Any]:
        if not self._can_use_dxgi():
            return None
        dxgi_mod = dxcam if dxcam is not None else bettercam
        if dxgi_mod is None:
            return None
        try:
            if self._dxgi_cam is None or self._dxgi_mon_idx != monitor_idx:
                self._release_dxgi_cam()
                out_idx = max(0, int(monitor_idx) - 1)
                self._dxgi_cam = dxgi_mod.create(output_idx=out_idx, output_color="BGRA")
                self._dxgi_mon_idx = monitor_idx
            arr = self._dxgi_cam.grab() if self._dxgi_cam is not None else None
            if arr is None:
                if (
                    self._last_dxgi_arr is not None
                    and (expected_w <= 0 or expected_h <= 0 or self._last_dxgi_arr.shape[:2] == (expected_h, expected_w))
                ):
                    return self._last_dxgi_arr
                return None
            if not isinstance(arr, np.ndarray) or arr.ndim != 3 or arr.shape[2] != 4:
                return None
            if expected_w > 0 and expected_h > 0 and arr.shape[:2] != (expected_h, expected_w):
                self._release_dxgi_cam()
                self._dxgi_disabled = True
                self._dxgi_retry_after = time.monotonic() + 2.0
                return None
            if not arr.flags.c_contiguous:
                arr = np.ascontiguousarray(arr)
            self._last_dxgi_arr = arr
            return arr
        except Exception as exc:
            logger.debug("DXGI capture fallback to MSS: %s", exc)
            self._release_dxgi_cam()
            self._dxgi_disabled = True
            self._dxgi_retry_after = time.monotonic() + 2.0
            return None

    def _get_active_monitor_info(self) -> Tuple[Any, Optional[List[Any]], int, Optional[Dict[str, Any]], int, int, int, int]:
        sct = self._get_mss()
        monitors = getattr(sct, "monitors", None) if sct is not None else None
        idx = self.monitor_index
        monitor = None
        mon_left, mon_top, exp_w, exp_h = 0, 0, 0, 0
        if monitors:
            idx = self.monitor_index if 1 <= self.monitor_index < len(monitors) else (1 if len(monitors) > 1 else 0)
            monitor = monitors[idx]
            mon_left = int(monitor.get("left", 0))
            mon_top = int(monitor.get("top", 0))
            exp_w = int(monitor.get("width", 0))
            exp_h = int(monitor.get("height", 0))
        return sct, monitors, idx, monitor, mon_left, mon_top, exp_w, exp_h

    def _grab_native_dxgi(
        self,
        idx: int,
        mon_left: int,
        mon_top: int,
        exp_w: int,
        exp_h: int,
        timeout_ms: int = 8,
    ) -> Optional[Any]:
        if not self._can_use_native_dxgi() or self._dxgi_duplicator is None:
            return None
        mon_rect = (mon_left, mon_top, mon_left + exp_w, mon_top + exp_h) if (exp_w > 0 and exp_h > 0) else None
        res = self._dxgi_duplicator.grab(timeout_ms=timeout_ms, monitor_rect=mon_rect, monitor_index=idx)
        if res is None:
            return None
        if not res.unchanged and res.frame_bgra is not None:
            if (
                self._last_dxgi_full_bgra is None
                or self._last_dxgi_full_bgra.shape != res.frame_bgra.shape
            ):
                self._last_dxgi_full_bgra = np.empty_like(res.frame_bgra)
            np.copyto(self._last_dxgi_full_bgra, res.frame_bgra)
            self._last_dxgi_dims = (res.left, res.top, res.width, res.height)
        elif res.unchanged and self._last_dxgi_full_bgra is None:
            return None
        return res

    def _grab_raw_monitor_frame(self) -> Optional[Tuple[Optional[Any], Optional[Any], int, int, int, int]]:
        """Captures active monitor via DXGI Desktop Duplication when available, else thread-local MSS."""
        sct, monitors, idx, monitor, mon_left, mon_top, exp_w, exp_h = self._get_active_monitor_info()

        dxgi_arr = self._grab_dxgi_frame(idx, exp_w, exp_h)
        if dxgi_arr is not None:
            h_shot, w_shot = int(dxgi_arr.shape[0]), int(dxgi_arr.shape[1])
            return dxgi_arr, None, mon_left, mon_top, w_shot, h_shot

        if not sct or not monitors or monitor is None:
            return None
        raw_shot = sct.grab(monitor)
        return (
            None,
            raw_shot,
            int(monitor.get("left", 0)),
            int(monitor.get("top", 0)),
            int(raw_shot.width),
            int(raw_shot.height),
        )

    def invalidate_mss_monitors(self) -> None:
        """Clears cached monitor bounds on real MSS instances after display hot-plug or DPI change."""
        with self._sct_lock:
            scts = list(self._worker_scts)
        local_sct = getattr(self._local, "sct", None)
        if local_sct is not None and local_sct not in scts:
            scts.append(local_sct)
        for sct in scts:
            if type(sct).__module__.split(".")[0] == "mss" and hasattr(sct, "_monitors"):
                try:
                    sct._monitors = None
                except Exception:
                    pass

    def _get_mss(self):
        """Returns thread-local mss instance."""
        if not hasattr(self._local, 'sct') or self._local.sct is None:
            if mss:
                try:
                    self._local.sct = mss.MSS()
                    with self._sct_lock:
                        self._worker_scts.append(self._local.sct)
                except Exception as exc:
                    logger.debug("MSS initialization failed in worker: %s", exc)
                    self._local.sct = None
            else:
                self._local.sct = None
        return self._local.sct

    def _reset_local_mss(self) -> None:
        """Closes and clears the thread-local mss instance so the next grab self-heals."""
        sct = getattr(self._local, 'sct', None)
        self._local.sct = None
        if sct is not None:
            with self._sct_lock:
                self._worker_scts = [s for s in self._worker_scts if s is not sct]
            try:
                sct.close()
            except Exception:
                pass

    def start_capture_thread(self) -> None:
        if not self._can_use_async_capture():
            return
        self._cap_stop_event.clear()
        self._cap_active_event.set()
        if self._cap_thread is None or not self._cap_thread.is_alive():
            self._cap_thread = threading.Thread(
                target=self._capture_producer_loop,
                daemon=True,
                name="ScreenCapture",
            )
            self._cap_thread.start()

    def pause_capture_thread(self) -> None:
        self._cap_active_event.clear()

    def stop_capture_thread(self) -> None:
        self._cap_stop_event.set()
        self._cap_active_event.set()
        self._cap_wake_event.set()
        t = self._cap_thread
        self._cap_thread = None
        if t is not None and t.is_alive() and threading.current_thread() is not t:
            t.join(timeout=1.5)
        self._cap_active_event.clear()

    def _pick_write_slot_locked(self) -> int:
        for idx in range(3):
            if idx != self._cap_ready_idx and idx != self._cap_read_idx:
                return idx
        return 0

    def _capture_once_to_slot(self) -> bool:
        """Captures one frame into the triple buffer and publishes metadata."""
        if np is None:
            return False
        sct, monitors, idx, monitor, mon_left, mon_top, exp_w, exp_h = self._get_active_monitor_info()
        ts_us = int(time.monotonic() * 1_000_000)

        # 1. Native DXGI Desktop Duplication path
        if self._can_use_native_dxgi():
            timeout_ms = min(16, max(4, int(1000 // max(5, self.target_fps))))
            dx_res = self._grab_native_dxgi(idx, mon_left, mon_top, exp_w, exp_h, timeout_ms=timeout_ms)
            if dx_res is not None:
                self._consecutive_grab_errors = 0
                if dx_res.unchanged and self._cap_latest_meta is not None:
                    with self._cap_lock:
                        self._cap_seq += 1
                        self._cap_latest_meta = _CapturedFrame(
                            slot_idx=self._cap_ready_idx,
                            seq=self._cap_seq,
                            ts_us=ts_us,
                            width=dx_res.width or self._cap_latest_meta.width,
                            height=dx_res.height or self._cap_latest_meta.height,
                            left=dx_res.left,
                            top=dx_res.top,
                            dirty_rects=[],
                            unchanged=True,
                            pointer_visible=dx_res.pointer_visible,
                            pointer_x=dx_res.pointer_x,
                            pointer_y=dx_res.pointer_y,
                            from_dxgi=True,
                        )
                    return True
                if dx_res.frame_bgra is not None:
                    h_s, w_s = int(dx_res.frame_bgra.shape[0]), int(dx_res.frame_bgra.shape[1])
                    with self._cap_lock:
                        w_idx = self._pick_write_slot_locked()
                    slot = self._cap_slots[w_idx]
                    if slot is None or slot.shape != (h_s, w_s, 4):
                        slot = np.empty((h_s, w_s, 4), dtype=np.uint8)
                        self._cap_slots[w_idx] = slot
                    np.copyto(slot, dx_res.frame_bgra)
                    with self._cap_lock:
                        self._cap_seq += 1
                        self._cap_ready_idx = w_idx
                        self._cap_latest_meta = _CapturedFrame(
                            slot_idx=w_idx,
                            seq=self._cap_seq,
                            ts_us=ts_us,
                            width=w_s,
                            height=h_s,
                            left=dx_res.left,
                            top=dx_res.top,
                            dirty_rects=dx_res.dirty_rects,
                            unchanged=False,
                            pointer_visible=dx_res.pointer_visible,
                            pointer_x=dx_res.pointer_x,
                            pointer_y=dx_res.pointer_y,
                            from_dxgi=True,
                        )
                    return True

        # 2. MSS / legacy DXCam fallback path
        grabbed = self._grab_raw_monitor_frame()
        if grabbed is None:
            return False
        dxgi_arr, raw_shot, g_left, g_top, w_s, h_s = grabbed
        self._consecutive_grab_errors = 0
        if dxgi_arr is not None:
            src_arr = dxgi_arr
        else:
            raw_buf = getattr(raw_shot, "raw", None)
            if raw_buf is None:
                raw_buf = raw_shot.bgra
            src_arr = np.frombuffer(raw_buf, dtype=np.uint8).reshape((h_s, w_s, 4))

        with self._cap_lock:
            w_idx = self._pick_write_slot_locked()
            prev_ready_idx = self._cap_ready_idx
        slot = self._cap_slots[w_idx]
        if slot is None or slot.shape != (h_s, w_s, 4):
            slot = np.empty((h_s, w_s, 4), dtype=np.uint8)
            self._cap_slots[w_idx] = slot
        np.copyto(slot, src_arr)

        prev_slot = self._cap_slots[prev_ready_idx] if prev_ready_idx >= 0 else None
        dirty_rects: Optional[List[Tuple[int, int, int, int]]] = None
        unchanged = False
        if prev_slot is not None and prev_slot.shape == slot.shape and compute_numpy_dirty_rects is not None:
            dirty_rects = compute_numpy_dirty_rects(prev_slot, slot, tile_size=64, max_tiles=32, max_area_ratio=0.55)
            if dirty_rects is not None and len(dirty_rects) == 0:
                unchanged = True

        with self._cap_lock:
            self._cap_seq += 1
            self._cap_ready_idx = w_idx
            self._cap_latest_meta = _CapturedFrame(
                slot_idx=w_idx,
                seq=self._cap_seq,
                ts_us=ts_us,
                width=w_s,
                height=h_s,
                left=g_left,
                top=g_top,
                dirty_rects=dirty_rects,
                unchanged=unchanged,
                pointer_visible=None,
                pointer_x=0,
                pointer_y=0,
                from_dxgi=(dxgi_arr is not None),
            )
        return True

    def _capture_producer_loop(self) -> None:
        com_inited = False
        ole32 = None
        if platform.system() == "Windows":
            try:
                import ctypes
                ole32 = ctypes.windll.ole32
                hr = ole32.CoInitializeEx(None, 0)  # COINIT_MULTITHREADED
                com_inited = hr in (0, 1)
            except Exception:
                com_inited = False
        try:
            while not self._cap_stop_event.is_set():
                if not self._cap_active_event.is_set():
                    self._cap_active_event.wait(timeout=0.25)
                    continue
                t0 = time.perf_counter()
                try:
                    self._capture_once_to_slot()
                except Exception as exc:
                    self._consecutive_grab_errors += 1
                    self._reset_local_mss()
                    now_mono = time.monotonic()
                    if (now_mono - self._last_capture_err_log) >= 15.0:
                        self._last_capture_err_log = now_mono
                        logger.warning("Capture producer error (self-healing): %s", exc)
                period = 1.0 / float(max(5, min(120, self.target_fps)))
                if self.consecutive_static > 10:
                    period = max(period, 0.04)
                rem = period - (time.perf_counter() - t0)
                if rem > 0.0005:
                    self._cap_wake_event.wait(timeout=rem)
                self._cap_wake_event.clear()
        finally:
            if com_inited and ole32 is not None:
                try:
                    ole32.CoUninitialize()
                except Exception:
                    pass

    def set_target_resolution(self, width: int, height: int):
        """Dynamically adjusts target capture resolution matching client viewport (VIEWPORT_RESIZE)."""
        w = max(320, min(5120, int(width)))
        h = max(240, min(2160, int(height)))
        self.target_res = (w, h)
        self.last_stream_size = None
        self._last_encoded_frame = None
        self._v2_last_frame_dims = None
        self.force_keyframe = True
        self._h264_needs_idr = True
        logger.info(f"Screen grabber resolution dynamically matched to {w}x{h}")

    def set_quality(self, quality: int):
        """Clamps and updates JPEG stream compression quality (15..95)."""
        self.jpeg_quality = max(15, min(95, int(quality)))
        self._last_encoded_frame = None
        self.force_keyframe = True

    def set_target_fps(self, fps: int) -> None:
        """Clamps and updates target stream capture rate (5..120 FPS)."""
        try:
            clamped = max(5, min(120, int(fps)))
        except (TypeError, ValueError):
            return
        self.target_fps = clamped

    def _encode_pil_image(
        self,
        img: Any,
        quality: Optional[int] = None,
        *,
        chroma_444: bool = False,
        codec_id: int = CODEC_JPEG,
        is_settling: bool = False,
    ) -> bytes:
        q = self.jpeg_quality if quality is None else max(15, min(95, int(quality)))
        if codec_id == CODEC_JPEG and self.turbo is not None and np is not None:
            try:
                rgb_arr = np.ascontiguousarray(np.asarray(img, dtype=np.uint8))
                return self.turbo.encode(
                    rgb_arr,
                    quality=q,
                    pixel_format=TJPF_RGB,
                    jpeg_subsample=TJSAMP_444 if chroma_444 else TJSAMP_420,
                    flags=0 if (chroma_444 or is_settling) else TJFLAG_FASTDCT,
                )
            except Exception as tj_err:
                logger.debug(f"TurboJPEG RGB encode fallback to Pillow: {tj_err}")
        buf = getattr(self._local, 'bio_buf', None)
        if buf is None:
            buf = io.BytesIO()
            self._local.bio_buf = buf
        else:
            buf.seek(0)
            buf.truncate(0)
        if codec_id == CODEC_WEBP and self.is_webp_supported():
            img.save(buf, format="WEBP", quality=q, method=1 if is_settling else 0)
        else:
            img.save(buf, format="JPEG", quality=q, optimize=False, subsampling=0 if chroma_444 else 2)
        return buf.getvalue()

    def _encode_jpeg_pillow(
        self,
        img: Any,
        quality: Optional[int] = None,
        chroma_444: bool = False,
    ) -> bytes:
        buf = getattr(self._local, 'bio_buf', None)
        if buf is None:
            buf = io.BytesIO()
            self._local.bio_buf = buf
        else:
            buf.seek(0)
            buf.truncate(0)
        q = self.jpeg_quality if quality is None else max(15, min(95, int(quality)))
        img.save(buf, format="JPEG", quality=q, optimize=False, subsampling=0 if chroma_444 else 2)
        return buf.getvalue()

    @staticmethod
    def _choose_resample(scale: float, is_settling: bool = False) -> Any:
        if Image is None:
            return None
        if is_settling:
            return Image.Resampling.LANCZOS
        if scale <= 0.75:
            return Image.Resampling.BOX
        return Image.Resampling.BILINEAR

    def _compute_scaled_dims(
        self,
        w_shot: int,
        h_shot: int,
        target_w: int,
        target_h: int,
        *,
        align_16: bool = False,
    ) -> Tuple[int, int]:
        if w_shot <= target_w and h_shot <= target_h:
            return max(2, w_shot & ~1), max(2, h_shot & ~1)
        scale = min(1.0, target_w / max(1, w_shot), target_h / max(1, h_shot))
        align = 16 if align_16 else 2
        out_w = max(align, (int(round(w_shot * scale)) // align) * align)
        out_h = max(align, (int(round(h_shot * scale)) // align) * align)
        out_w = min(w_shot & ~1, out_w)
        out_h = min(h_shot & ~1, out_h)
        return max(2, out_w), max(2, out_h)

    def _downscale_and_encode_bgrx(
        self,
        buf_attr: str,
        cache_attr: str,
        img32: Optional[Any],
        raw_shot: Optional[Any],
        w_shot: int,
        h_shot: int,
        out_w: int,
        out_h: int,
        scaled_cursor: Optional[Tuple[int, int, int]],
        quality: int,
        prefer_bilinear_pil: bool = False,
        chroma_444: bool = False,
        is_settling: bool = False,
        codec_id: int = CODEC_JPEG,
        bgra_arr: Optional[Any] = None,
    ) -> Optional[bytes]:
        """Downsamples via Pillow BOX/BILINEAR/LANCZOS (zero nearest-neighbor aliasing) and encodes."""
        if Image is not None:
            raw_src = None
            if bgra_arr is not None:
                raw_src = bgra_arr
            elif img32 is not None:
                raw_src = img32
            elif raw_shot is not None:
                raw_src = getattr(raw_shot, "raw", None)
                if raw_src is None:
                    raw_src = raw_shot.bgra
            if raw_src is not None:
                img = Image.frombuffer("RGB", (w_shot, h_shot), raw_src, "raw", "BGRX", 0, 1)
                scale = min(out_w / max(1, w_shot), out_h / max(1, h_shot))
                resample = self._choose_resample(scale, is_settling=bool(is_settling or prefer_bilinear_pil))
                img = img.resize((out_w, out_h), resample)
                if scaled_cursor is not None:
                    self.cursor_compositor.composite_on_pil(
                        img,
                        scaled_cursor[0],
                        scaled_cursor[1],
                        hcursor=scaled_cursor[2],
                        scale=scale,
                    )
                if codec_id == CODEC_WEBP and self.is_webp_supported():
                    return self._encode_pil_image(
                        img, quality=quality, chroma_444=chroma_444, codec_id=CODEC_WEBP, is_settling=is_settling
                    )
                if self.turbo is not None and np is not None:
                    try:
                        rgb_arr = np.ascontiguousarray(np.asarray(img, dtype=np.uint8))
                        return self.turbo.encode(
                            rgb_arr,
                            quality=quality,
                            pixel_format=TJPF_RGB,
                            jpeg_subsample=TJSAMP_444 if chroma_444 else TJSAMP_420,
                            flags=0 if (chroma_444 or is_settling) else TJFLAG_FASTDCT,
                        )
                    except Exception as tj_err:
                        logger.debug(f"TurboJPEG resized encode fallback to Pillow: {tj_err}")
                return self._encode_jpeg_pillow(img, quality=quality, chroma_444=chroma_444)

        return None

    def _encode_full_res_frame(
        self,
        buf_attr: str,
        dxgi_arr: Optional[Any],
        raw_shot: Optional[Any],
        bgra_arr: Optional[Any],
        w_shot: int,
        h_shot: int,
        cursor_local: Optional[Tuple[int, int, int]],
        quality: int,
        chroma_444: bool = False,
        is_settling: bool = False,
        codec_id: int = CODEC_JPEG,
    ) -> Optional[bytes]:
        """Encodes a 1:1 native frame using zero-copy / preallocated buffer with TurboJPEG or Pillow."""
        cursor_composited_in_work = False
        work_buf = None
        if codec_id == CODEC_JPEG and self.turbo is not None and bgra_arr is not None:
            try:
                encode_arr = bgra_arr
                if cursor_local is not None:
                    work_buf = getattr(self, buf_attr, None)
                    if work_buf is None or work_buf.shape != (h_shot, w_shot, 4):
                        work_buf = np.empty((h_shot, w_shot, 4), dtype=np.uint8)
                        setattr(self, buf_attr, work_buf)
                    np.copyto(work_buf, bgra_arr)
                    self.cursor_compositor.composite_on_numpy(
                        work_buf,
                        cursor_local[0],
                        cursor_local[1],
                        hcursor=cursor_local[2],
                        is_bgr=True,
                    )
                    encode_arr = work_buf
                    cursor_composited_in_work = True
                return self.turbo.encode(
                    encode_arr,
                    quality=quality,
                    pixel_format=TJPF_BGRX,
                    jpeg_subsample=TJSAMP_444 if chroma_444 else TJSAMP_420,
                    flags=0 if (chroma_444 or is_settling) else TJFLAG_FASTDCT,
                )
            except Exception as tj_err:
                logger.debug(f"TurboJPEG encode fallback to Pillow: {tj_err}")
        if Image is not None:
            if cursor_composited_in_work and work_buf is not None:
                img = Image.frombuffer("RGB", (w_shot, h_shot), work_buf, "raw", "BGRX", 0, 1)
            else:
                if dxgi_arr is not None or bgra_arr is not None:
                    raw_src = bgra_arr if bgra_arr is not None else dxgi_arr
                else:
                    raw_src = getattr(raw_shot, "raw", None)
                    if raw_src is None:
                        raw_src = raw_shot.bgra
                img = Image.frombuffer("RGB", (w_shot, h_shot), raw_src, "raw", "BGRX", 0, 1)
                if cursor_local is not None:
                    self.cursor_compositor.composite_on_pil(
                        img,
                        cursor_local[0],
                        cursor_local[1],
                        hcursor=cursor_local[2],
                    )
            if codec_id == CODEC_WEBP and self.is_webp_supported():
                return self._encode_pil_image(
                    img, quality=quality, chroma_444=chroma_444, codec_id=CODEC_WEBP, is_settling=is_settling
                )
            return self._encode_jpeg_pillow(img, quality=quality, chroma_444=chroma_444)
        return None

    def capture_snapshot(self, max_width: int = 640, max_height: int = 360, quality: int = 55) -> Optional[bytes]:
        """
        Grabs and downscales a lightweight preview JPEG cleanly without mutating
        active stream target_res, jpeg_quality, or delta hash state.
        """
        max_w = max(160, min(2560, int(max_width)))
        max_h = max(90, min(1440, int(max_height)))
        snap_quality = max(15, min(95, int(quality)))
        try:
            grabbed = self._grab_raw_monitor_frame()
            if grabbed is None:
                return None
            dxgi_arr, raw_shot, mon_left, mon_top, w_shot, h_shot = grabbed

            cursor_local: Optional[Tuple[int, int, int]] = None
            if self.show_cursor:
                cursor_local = self.cursor_compositor.get_monitor_cursor(mon_left, mon_top, w_shot, h_shot)

            img32 = None
            bgra_arr = None
            if dxgi_arr is not None and np is not None:
                bgra_arr = dxgi_arr
                img32 = dxgi_arr.view(np.uint32).reshape((h_shot, w_shot))
            elif raw_shot is not None and np is not None:
                raw_buf = getattr(raw_shot, "raw", None)
                if raw_buf is None:
                    raw_buf = raw_shot.bgra
                bgra_arr = np.frombuffer(raw_buf, dtype=np.uint8).reshape((h_shot, w_shot, 4))
                img32 = bgra_arr.view(np.uint32).reshape((h_shot, w_shot))

            scale = min(1.0, max_w / max(1, w_shot), max_h / max(1, h_shot))
            out_w = max(2, int(round(w_shot * scale)) & ~1)
            out_h = max(2, int(round(h_shot * scale)) & ~1)
            if out_w < w_shot or out_h < h_shot:
                scaled_cursor: Optional[Tuple[int, int, int]] = None
                if cursor_local is not None:
                    cx = max(0, min(out_w - 1, int(round(cursor_local[0] * out_w / max(1, w_shot)))))
                    cy = max(0, min(out_h - 1, int(round(cursor_local[1] * out_h / max(1, h_shot)))))
                    scaled_cursor = (cx, cy, cursor_local[2])
                return self._downscale_and_encode_bgrx(
                    "_snapshot_bgrx",
                    "_snapshot_resize_cache",
                    img32,
                    raw_shot,
                    w_shot,
                    h_shot,
                    out_w,
                    out_h,
                    scaled_cursor,
                    snap_quality,
                    prefer_bilinear_pil=True,
                    chroma_444=False,
                    bgra_arr=bgra_arr,
                )

            return self._encode_full_res_frame(
                "_snapshot_bgrx",
                dxgi_arr,
                raw_shot,
                bgra_arr,
                w_shot,
                h_shot,
                cursor_local,
                snap_quality,
            )
        except Exception as e:
            logger.debug(f"Snapshot capture error: {e}")
            self._reset_local_mss()
            return None

    def _resolve_cursor_for_frame(
        self,
        mon_left: int,
        mon_top: int,
        w_shot: int,
        h_shot: int,
        from_dxgi: bool = False,
        pointer_visible: Optional[bool] = None,
        pointer_x: int = 0,
        pointer_y: int = 0,
    ) -> Optional[Tuple[int, int, int]]:
        if not self.show_cursor:
            return None
        if from_dxgi and pointer_visible is False:
            # Either hidden or already software-composited by DWM -> avoid double cursor
            return None
        if from_dxgi and pointer_visible is True:
            state = self.cursor_compositor.get_cursor_screen_state()
            hcursor = state[2] if state is not None else 0
            if 0 <= pointer_x < w_shot and 0 <= pointer_y < h_shot:
                return (int(pointer_x), int(pointer_y), hcursor)
        return self.cursor_compositor.get_monitor_cursor(mon_left, mon_top, w_shot, h_shot)

    def _grab_and_compress(self) -> Tuple[Optional[bytes], bool]:
        """Worker function running inside ThreadPoolExecutor (legacy single-JPEG path)."""
        force_send = self.force_keyframe
        try:
            sct, monitors, idx, monitor, mon_left, mon_top, exp_w, exp_h = self._get_active_monitor_info()
            dx_res = self._grab_native_dxgi(idx, mon_left, mon_top, exp_w, exp_h, timeout_ms=8)
            dxgi_arr = None
            raw_shot = None
            from_dxgi = False
            pointer_visible: Optional[bool] = None
            pointer_x = 0
            pointer_y = 0
            dx_unchanged = False
            if dx_res is not None:
                from_dxgi = True
                pointer_visible = dx_res.pointer_visible
                pointer_x = dx_res.pointer_x
                pointer_y = dx_res.pointer_y
                dx_unchanged = bool(dx_res.unchanged)
                dxgi_arr = self._last_dxgi_full_bgra if dx_unchanged else dx_res.frame_bgra
                mon_left = dx_res.left
                mon_top = dx_res.top
                w_shot = dx_res.width or (int(dxgi_arr.shape[1]) if dxgi_arr is not None else exp_w)
                h_shot = dx_res.height or (int(dxgi_arr.shape[0]) if dxgi_arr is not None else exp_h)
            else:
                grabbed = self._grab_raw_monitor_frame()
                if grabbed is None:
                    return None, False
                dxgi_arr, raw_shot, mon_left, mon_top, w_shot, h_shot = grabbed
                from_dxgi = dxgi_arr is not None
            self._consecutive_grab_errors = 0

            self.last_capture_rect = (mon_left, mon_top, w_shot, h_shot)

            cursor_local = self._resolve_cursor_for_frame(
                mon_left, mon_top, w_shot, h_shot,
                from_dxgi=from_dxgi,
                pointer_visible=pointer_visible,
                pointer_x=pointer_x,
                pointer_y=pointer_y,
            )
            cursor_moved = cursor_local != self._last_cursor_state
            self._last_cursor_state = cursor_local

            if self.last_frame_hash is None:
                self._last_diff_sample = None

            if force_send:
                self.force_keyframe = False
                self.consecutive_static = 0

            img32 = None
            bgra_arr = None
            if np is not None:
                if dxgi_arr is not None:
                    bgra_arr = dxgi_arr
                    img32 = dxgi_arr.view(np.uint32).reshape((h_shot, w_shot))
                else:
                    raw_buf = getattr(raw_shot, "raw", None)
                    if raw_buf is None:
                        raw_buf = raw_shot.bgra
                    bgra_arr = np.frombuffer(raw_buf, dtype=np.uint8).reshape((h_shot, w_shot, 4))
                    img32 = bgra_arr.view(np.uint32).reshape((h_shot, w_shot))
                if dx_unchanged:
                    frame_unchanged = (not force_send) and (not cursor_moved)
                else:
                    sample_bytes = img32[::8, ::16].tobytes()
                    current_hash = zlib.adler32(sample_bytes)
                    frame_unchanged = (
                        (not force_send)
                        and (not cursor_moved)
                        and (self._last_diff_sample is not None)
                        and (sample_bytes == self._last_diff_sample)
                    )
                    self._last_diff_sample = sample_bytes
                    self.last_frame_hash = current_hash
            else:
                raw_mv = memoryview(raw_shot.raw)
                current_hash = zlib.adler32(raw_mv[::257].tobytes())
                is_static = (not force_send) and (self.last_frame_hash is not None) and (current_hash == self.last_frame_hash)
                self.last_frame_hash = current_hash

                grid_rows, grid_cols = 8, 8
                block_h, block_w = max(1, h_shot // grid_rows), max(1, w_shot // grid_cols)
                new_grid = []
                row_fractions = (block_h // 4, block_h // 2, (block_h * 3) // 4)
                for r in range(grid_rows):
                    span = block_w * 4
                    for c in range(grid_cols):
                        cell_crc = 0
                        for r_off in row_fractions:
                            sample_offset = ((r * block_h + r_off) * w_shot + c * block_w) * 4
                            cell_crc = zlib.crc32(raw_mv[sample_offset:sample_offset + span], cell_crc)
                        new_grid.append(cell_crc)

                grid_changed_count = sum(1 for o, n in zip(self.grid_hashes, new_grid) if o != n) if self.grid_hashes else 64
                self.grid_hashes = new_grid
                frame_unchanged = (not force_send) and (not cursor_moved) and is_static and (grid_changed_count == 0)

            # Encode one crisp settling frame on consecutive_static == 0, then short-circuit idle frames
            if frame_unchanged and self.consecutive_static >= 1:
                return None, True

            is_settling = bool(frame_unchanged and self.consecutive_static == 0)
            eff_q = min(95, self.jpeg_quality + 10) if is_settling else self.jpeg_quality
            use_444 = bool(is_settling or self.chroma_444)

            if w_shot > self.target_res[0] or h_shot > self.target_res[1]:
                out_w, out_h = self._compute_scaled_dims(w_shot, h_shot, self.target_res[0], self.target_res[1])
                if out_w < w_shot or out_h < h_shot:
                    self.last_stream_size = (out_w, out_h)
                    scaled_cursor: Optional[Tuple[int, int, int]] = None
                    if cursor_local is not None:
                        cx = max(0, min(out_w - 1, int(round(cursor_local[0] * out_w / max(1, w_shot)))))
                        cy = max(0, min(out_h - 1, int(round(cursor_local[1] * out_h / max(1, h_shot)))))
                        scaled_cursor = (cx, cy, cursor_local[2])
                    encoded = self._downscale_and_encode_bgrx(
                        "_scaled_bgrx",
                        "_resize_cache",
                        img32,
                        raw_shot,
                        w_shot,
                        h_shot,
                        out_w,
                        out_h,
                        scaled_cursor,
                        eff_q,
                        prefer_bilinear_pil=bool(force_send or is_settling),
                        chroma_444=use_444,
                        is_settling=is_settling,
                        bgra_arr=bgra_arr,
                    )
                    if encoded is not None:
                        self._last_encoded_frame = encoded
                        return encoded, frame_unchanged

            self.last_stream_size = (w_shot, h_shot)
            encoded = self._encode_full_res_frame(
                "_work_bgra",
                dxgi_arr,
                raw_shot,
                bgra_arr,
                w_shot,
                h_shot,
                cursor_local,
                eff_q,
                chroma_444=use_444,
                is_settling=is_settling,
            )
            if encoded is not None:
                self._last_encoded_frame = encoded
                return encoded, frame_unchanged
            return None, False
        except Exception as e:
            self._consecutive_grab_errors += 1
            if force_send:
                self.force_keyframe = True
            self._release_dxgi_cam()
            self._reset_local_mss()
            now_mono = time.monotonic()
            if (now_mono - self._last_capture_err_log) >= 15.0:
                self._last_capture_err_log = now_mono
                logger.warning(f"Screen capture failed (self-healing MSS handle): {e}")
            return None, False

    def _encode_dirty_rect_tiles_from_pil(
        self,
        img: Any,
        dirty_rects: List[Tuple[int, int, int, int]],
        quality: int,
        chroma_444: bool,
        codec_id: int,
        is_settling: bool,
    ) -> Optional[Tuple[bytes, int]]:
        if DirtyRectTile is None or pack_dirty_rect_tiles is None or not dirty_rects:
            return None
        fw, fh = img.size
        tiles: List[Any] = []
        for rx, ry, rw, rh in dirty_rects[:MAX_DIRTY_RECT_TILES]:
            x0 = max(0, min(fw - 1, int(rx)))
            y0 = max(0, min(fh - 1, int(ry)))
            x1 = max(x0 + 1, min(fw, int(rx) + int(rw)))
            y1 = max(y0 + 1, min(fh, int(ry) + int(rh)))
            crop = img.crop((x0, y0, x1, y1))
            tbytes = self._encode_pil_image(
                crop, quality=quality, chroma_444=chroma_444, codec_id=codec_id, is_settling=is_settling
            )
            if tbytes:
                tiles.append(DirtyRectTile(x=x0, y=y0, width=x1 - x0, height=y1 - y0, data=tbytes))
        if not tiles:
            return None
        return pack_dirty_rect_tiles(tiles, fw, fh), len(tiles)

    def _grab_and_encode_bundle_sync(
        self,
        *,
        h264_target: Optional[Any] = None,
        v2_image_target: Optional[Any] = None,
        legacy_target: Optional[Any] = None,
        need_v2_keyframe: bool = False,
        need_h264_keyframe: bool = False,
        need_legacy_keyframe: bool = False,
    ) -> Dict[str, Any]:
        """Captures (from triple-buffer or sync grab) and encodes heterogeneous client payloads."""
        force_send = bool(
            self.force_keyframe or need_v2_keyframe or need_h264_keyframe or need_legacy_keyframe
        )
        bundle: Dict[str, Any] = {
            "has_update": False,
            "is_settling": False,
            "capture_ts_us": int(time.monotonic() * 1_000_000),
            "h264_payload": None,
            "h264_is_keyframe": False,
            "v2_full_payload": None,
            "v2_full_is_settling": False,
            "v2_dirty_payload": None,
            "v2_dirty_is_settling": False,
            "legacy_jpeg": None,
            "stream_size": None,
        }
        try:
            bgra_arr = None
            raw_shot = None
            from_dxgi = False
            pointer_visible: Optional[bool] = None
            pointer_x = 0
            pointer_y = 0
            dirty_rects: Optional[List[Tuple[int, int, int, int]]] = None
            cap_unchanged = False
            mon_left, mon_top, w_shot, h_shot = 0, 0, 0, 0
            ts_us = bundle["capture_ts_us"]

            # 1. Read from 3-slot triple buffer if background capture producer is active
            meta: Optional[_CapturedFrame] = None
            if self._cap_thread is not None and self._cap_thread.is_alive():
                with self._cap_lock:
                    if self._cap_latest_meta is not None and self._cap_ready_idx >= 0:
                        meta = self._cap_latest_meta
                        self._cap_read_idx = self._cap_ready_idx
                        slot_arr = self._cap_slots[self._cap_read_idx]
                        if slot_arr is not None:
                            bgra_arr = slot_arr
                            mon_left, mon_top = meta.left, meta.top
                            w_shot, h_shot = meta.width, meta.height
                            ts_us = meta.ts_us
                            from_dxgi = meta.from_dxgi
                            pointer_visible = meta.pointer_visible
                            pointer_x, pointer_y = meta.pointer_x, meta.pointer_y
                            dirty_rects = meta.dirty_rects
                            if meta.seq == self._cap_consumed_seq:
                                cap_unchanged = True
                            else:
                                cap_unchanged = meta.unchanged
                            self._cap_consumed_seq = meta.seq

            # 2. Fallback to synchronous capture when capture thread is not active / no slot yet
            cap_thread_alive = self._cap_thread is not None and self._cap_thread.is_alive()
            if bgra_arr is None:
                sct, monitors, idx, monitor, m_left, m_top, exp_w, exp_h = self._get_active_monitor_info()
                # Preserve COM thread affinity: never spin up DXGI on ScreenEncoder thread while ScreenCapture thread is alive.
                dx_res = (
                    self._grab_native_dxgi(idx, m_left, m_top, exp_w, exp_h, timeout_ms=8)
                    if not cap_thread_alive
                    else None
                )
                if dx_res is not None:
                    from_dxgi = True
                    pointer_visible = dx_res.pointer_visible
                    pointer_x, pointer_y = dx_res.pointer_x, dx_res.pointer_y
                    cap_unchanged = bool(dx_res.unchanged)
                    bgra_arr = self._last_dxgi_full_bgra if cap_unchanged else dx_res.frame_bgra
                    dirty_rects = dx_res.dirty_rects
                    mon_left, mon_top = dx_res.left, dx_res.top
                    w_shot = dx_res.width or (int(bgra_arr.shape[1]) if bgra_arr is not None else exp_w)
                    h_shot = dx_res.height or (int(bgra_arr.shape[0]) if bgra_arr is not None else exp_h)
                else:
                    grabbed = self._grab_raw_monitor_frame()
                    if grabbed is None:
                        return bundle
                    dxgi_arr, raw_shot, mon_left, mon_top, w_shot, h_shot = grabbed
                    from_dxgi = dxgi_arr is not None
                    if np is not None:
                        if dxgi_arr is not None:
                            bgra_arr = dxgi_arr
                        else:
                            raw_buf = getattr(raw_shot, "raw", None)
                            if not isinstance(raw_buf, (bytes, bytearray, memoryview)):
                                raw_buf = raw_shot.bgra
                            bgra_arr = np.frombuffer(raw_buf, dtype=np.uint8).reshape((h_shot, w_shot, 4))
                        if (
                            self._prev_capture_bgra is not None
                            and self._prev_capture_bgra.shape == bgra_arr.shape
                            and compute_numpy_dirty_rects is not None
                        ):
                            dirty_rects = compute_numpy_dirty_rects(
                                self._prev_capture_bgra, bgra_arr, tile_size=64, max_tiles=32, max_area_ratio=0.55
                            )
                            if dirty_rects is not None and len(dirty_rects) == 0:
                                cap_unchanged = True
                        if self._prev_capture_bgra is None or self._prev_capture_bgra.shape != bgra_arr.shape:
                            self._prev_capture_bgra = np.empty_like(bgra_arr)
                        np.copyto(self._prev_capture_bgra, bgra_arr)

            if bgra_arr is None or w_shot <= 0 or h_shot <= 0:
                return bundle

            bundle["capture_ts_us"] = ts_us
            self._consecutive_grab_errors = 0
            self.last_capture_rect = (mon_left, mon_top, w_shot, h_shot)

            cursor_local = self._resolve_cursor_for_frame(
                mon_left, mon_top, w_shot, h_shot,
                from_dxgi=from_dxgi,
                pointer_visible=pointer_visible,
                pointer_x=pointer_x,
                pointer_y=pointer_y,
            )
            cursor_moved = cursor_local != self._last_cursor_state
            prev_cursor_box = self._last_cursor_box
            self._last_cursor_state = cursor_local
            if cursor_local is not None:
                self._last_cursor_box = (
                    max(0, cursor_local[0] - 64),
                    max(0, cursor_local[1] - 64),
                    128,
                    128,
                )
            else:
                self._last_cursor_box = None

            if self.force_keyframe:
                self.force_keyframe = False
                self.consecutive_static = 0

            frame_unchanged = bool((not force_send) and (not cursor_moved) and cap_unchanged)

            if frame_unchanged and self.consecutive_static >= 1:
                self.consecutive_static += 1
                return bundle

            is_settling = bool(frame_unchanged and self.consecutive_static == 0)
            if frame_unchanged:
                self.consecutive_static += 1
            else:
                self.consecutive_static = 0
            bundle["is_settling"] = is_settling

            # Include old + new cursor bounding boxes in dirty rects if cursor moved
            if cursor_moved and dirty_rects is not None and coalesce_dirty_rects is not None:
                extra_rects = list(dirty_rects)
                if prev_cursor_box is not None:
                    extra_rects.append(prev_cursor_box)
                if self._last_cursor_box is not None:
                    extra_rects.append(self._last_cursor_box)
                dirty_rects = coalesce_dirty_rects(
                    extra_rects, w_shot, h_shot, align=16, pad=2, max_tiles=32, max_area_ratio=0.55
                )

            # Prepare composited BGRA copy if cursor is visible (only once per tick when needed)
            composited_bgra = bgra_arr
            if cursor_local is not None and np is not None:
                if self._work_bgra is None or self._work_bgra.shape != (h_shot, w_shot, 4):
                    self._work_bgra = np.empty((h_shot, w_shot, 4), dtype=np.uint8)
                np.copyto(self._work_bgra, bgra_arr)
                self.cursor_compositor.composite_on_numpy(
                    self._work_bgra,
                    cursor_local[0],
                    cursor_local[1],
                    hcursor=cursor_local[2],
                    is_bgr=True,
                )
                composited_bgra = self._work_bgra

            # A. H.264 stream encoding (respect codec_id negotiation; never force sharp/444 onto H.264)
            if (
                h264_target is not None
                and getattr(h264_target, "codec_id", CODEC_H264_ANNEXB) == CODEC_H264_ANNEXB
                and pack_frame_envelope is not None
            ):
                h_w, h_h = self._compute_scaled_dims(
                    w_shot, h_shot, h264_target.width, h264_target.height,
                    align_16=(w_shot > h264_target.width or h_shot > h264_target.height),
                )
                enc = self._get_or_init_h264_encoder(
                    h_w, h_h, h264_target.fps, h264_target.h264_bitrate_bps
                )
                if enc is not None:
                    force_idr = bool(need_h264_keyframe or self._h264_needs_idr or is_settling)
                    enc_res = enc.encode_bgra(
                        composited_bgra, force_keyframe=force_idr, timestamp_us=ts_us
                    )
                    if enc_res is not None:
                        annexb_bytes, is_idr = enc_res
                        if annexb_bytes:
                            self._h264_needs_idr = False
                            fflags = FRAME_FLAG_KEYFRAME if is_idr else 0
                            if is_settling:
                                fflags |= FRAME_FLAG_SETTLING
                            bundle["h264_payload"] = pack_frame_envelope(
                                CODEC_H264_ANNEXB,
                                fflags,
                                h_w,
                                h_h,
                                ts_us,
                                annexb_bytes,
                                rect_count=0,
                                quality=h264_target.quality,
                            )
                            bundle["h264_is_keyframe"] = bool(is_idr)
                            bundle["stream_size"] = (h_w, h_h)
                            self.last_stream_size = (h_w, h_h)
                            bundle["has_update"] = True

            # Determine if any v2 image / fallback clients need JPEG or WebP
            eff_img_target = v2_image_target
            if eff_img_target is None and h264_target is not None and bundle["h264_payload"] is None:
                # H.264 encoder unavailable or returned None -> emit crisp JPEG/WebP fallback for H.264 peers
                eff_img_target = h264_target
                self._h264_needs_idr = True

            cached_full_jpeg: Optional[Tuple[Tuple[int, int, int, bool], bytes]] = None

            if eff_img_target is not None and pack_frame_envelope is not None and Image is not None:
                out_w, out_h = self._compute_scaled_dims(
                    w_shot, h_shot, eff_img_target.width, eff_img_target.height, align_16=False
                )
                eff_q = min(95, eff_img_target.quality + 10) if is_settling else eff_img_target.quality
                use_444 = bool(is_settling or eff_img_target.chroma_444)
                codec_id = CODEC_WEBP if (is_settling and eff_img_target.codec_id == CODEC_WEBP and self.is_webp_supported() and out_w * out_h <= 2560 * 1440) else CODEC_JPEG
                bundle["stream_size"] = (out_w, out_h)
                self.last_stream_size = (out_w, out_h)

                # Build Pillow RGB frame only if scaled or WebP or dirty-rect cropping needed
                scaled_pil: Optional[Any] = None
                scale = min(out_w / max(1, w_shot), out_h / max(1, h_shot))

                def _get_target_pil() -> Any:
                    nonlocal scaled_pil
                    if scaled_pil is None:
                        base_img = Image.frombuffer("RGB", (w_shot, h_shot), composited_bgra, "raw", "BGRX", 0, 1)
                        if out_w < w_shot or out_h < h_shot:
                            scaled_pil = base_img.resize(
                                (out_w, out_h), self._choose_resample(scale, is_settling=is_settling)
                            )
                        else:
                            scaled_pil = base_img
                    return scaled_pil

                # Dirty-rect tile batch when small region changed and base dimensions match
                can_dirty = (
                    eff_img_target.use_dirty_rects
                    and not is_settling
                    and dirty_rects is not None
                    and len(dirty_rects) > 0
                    and self._v2_last_frame_dims == (out_w, out_h)
                )
                if can_dirty and coalesce_dirty_rects is not None:
                    if out_w == w_shot and out_h == h_shot:
                        scaled_rects = dirty_rects
                    else:
                        mapped: List[Tuple[int, int, int, int]] = []
                        sx_r = out_w / float(w_shot)
                        sy_r = out_h / float(h_shot)
                        for rx, ry, rw, rh in dirty_rects:
                            nx0 = int(math.floor(rx * sx_r))
                            ny0 = int(math.floor(ry * sy_r))
                            nx1 = int(math.ceil((rx + rw) * sx_r))
                            ny1 = int(math.ceil((ry + rh) * sy_r))
                            if nx1 > nx0 and ny1 > ny0:
                                mapped.append((nx0, ny0, nx1 - nx0, ny1 - ny0))
                        scaled_rects = coalesce_dirty_rects(
                            mapped, out_w, out_h, align=16, pad=0, max_tiles=32, max_area_ratio=0.55
                        )
                    if scaled_rects:
                        packed_res = self._encode_dirty_rect_tiles_from_pil(
                            _get_target_pil(), scaled_rects, eff_q, use_444, CODEC_JPEG, False
                        )
                        if packed_res:
                            packed_tiles, tile_count = packed_res
                            dflags = FRAME_FLAG_DIRTY_RECTS | (FRAME_FLAG_CHROMA_444 if use_444 else 0)
                            bundle["v2_dirty_payload"] = pack_frame_envelope(
                                CODEC_JPEG,
                                dflags,
                                out_w,
                                out_h,
                                ts_us,
                                packed_tiles,
                                rect_count=tile_count,
                                quality=eff_q,
                            )
                            bundle["has_update"] = True

                # Full keyframe for newly-joined/resyncing v2 clients, settling frames, or >55% updates
                if need_v2_keyframe or bundle["v2_dirty_payload"] is None or is_settling:
                    if out_w == w_shot and out_h == h_shot and codec_id == CODEC_JPEG and self.turbo is not None:
                        full_bytes = self.turbo.encode(
                            composited_bgra,
                            quality=eff_q,
                            pixel_format=TJPF_BGRX,
                            jpeg_subsample=TJSAMP_444 if use_444 else TJSAMP_420,
                            flags=0 if (use_444 or is_settling) else TJFLAG_FASTDCT,
                        )
                    else:
                        full_bytes = self._encode_pil_image(
                            _get_target_pil(),
                            quality=eff_q,
                            chroma_444=use_444,
                            codec_id=codec_id,
                            is_settling=is_settling,
                        )
                    if full_bytes:
                        fflags = (
                            FRAME_FLAG_KEYFRAME
                            | (FRAME_FLAG_CHROMA_444 if use_444 else 0)
                            | (FRAME_FLAG_SETTLING if is_settling else 0)
                        )
                        bundle["v2_full_payload"] = pack_frame_envelope(
                            codec_id,
                            fflags,
                            out_w,
                            out_h,
                            ts_us,
                            full_bytes,
                            rect_count=0,
                            quality=eff_q,
                        )
                        bundle["v2_full_is_settling"] = is_settling
                        self._v2_last_frame_dims = (out_w, out_h)
                        if codec_id == CODEC_JPEG:
                            cached_full_jpeg = ((out_w, out_h, eff_q, use_444), full_bytes)
                            self._last_encoded_frame = full_bytes
                        bundle["has_update"] = True

            # C. Legacy v1 raw JPEG clients (flags & 0x10 == 0)
            if legacy_target is not None:
                l_w, l_h = self._compute_scaled_dims(
                    w_shot, h_shot, legacy_target.width, legacy_target.height, align_16=False
                )
                l_q = min(95, legacy_target.quality + 10) if is_settling else legacy_target.quality
                l_444 = bool(is_settling or legacy_target.chroma_444)
                if cached_full_jpeg is not None and cached_full_jpeg[0] == (l_w, l_h, l_q, l_444):
                    legacy_bytes = cached_full_jpeg[1]
                elif l_w < w_shot or l_h < h_shot:
                    legacy_bytes = self._downscale_and_encode_bgrx(
                        "_scaled_bgrx",
                        "_resize_cache",
                        None,
                        raw_shot,
                        w_shot,
                        h_shot,
                        l_w,
                        l_h,
                        None,  # cursor already composited onto composited_bgra
                        l_q,
                        prefer_bilinear_pil=is_settling,
                        chroma_444=l_444,
                        is_settling=is_settling,
                        bgra_arr=composited_bgra,
                    )
                else:
                    legacy_bytes = self._encode_full_res_frame(
                        "_work_bgra",
                        composited_bgra,
                        raw_shot,
                        composited_bgra,
                        w_shot,
                        h_shot,
                        None,  # cursor already composited onto composited_bgra
                        l_q,
                        chroma_444=l_444,
                        is_settling=is_settling,
                    )
                if legacy_bytes:
                    bundle["legacy_jpeg"] = legacy_bytes
                    bundle["stream_size"] = bundle["stream_size"] or (l_w, l_h)
                    self.last_stream_size = bundle["stream_size"]
                    self._last_encoded_frame = legacy_bytes
                    bundle["has_update"] = True

            return bundle
        except Exception as e:
            self._consecutive_grab_errors += 1
            if force_send:
                self.force_keyframe = True
            self._release_dxgi_cam()
            self._reset_local_mss()
            now_mono = time.monotonic()
            if (now_mono - self._last_capture_err_log) >= 15.0:
                self._last_capture_err_log = now_mono
                logger.warning(f"Screen capture bundle failed (self-healing): {e}")
            return bundle

    async def get_next_frame_bundle(
        self,
        *,
        h264_target: Optional[Any] = None,
        v2_image_target: Optional[Any] = None,
        legacy_target: Optional[Any] = None,
        need_v2_keyframe: bool = False,
        need_h264_keyframe: bool = False,
        need_legacy_keyframe: bool = False,
    ) -> Dict[str, Any]:
        if not self.is_running:
            return {"has_update": False}
        loop = asyncio.get_running_loop()
        return await loop.run_in_executor(
            self.executor,
            functools.partial(
                self._grab_and_encode_bundle_sync,
                h264_target=h264_target,
                v2_image_target=v2_image_target,
                legacy_target=legacy_target,
                need_v2_keyframe=need_v2_keyframe,
                need_h264_keyframe=need_h264_keyframe,
                need_legacy_keyframe=need_legacy_keyframe,
            ),
        )

    async def get_next_frame(self) -> Optional[bytes]:
        """Asynchronously dispatches frame grabbing to worker thread."""
        if not self.is_running:
            return None
        loop = asyncio.get_running_loop()
        res, is_static = await loop.run_in_executor(self.executor, self._grab_and_compress)

        if is_static:
            self.consecutive_static += 1
        else:
            self.consecutive_static = 0

        return res

    def release_idle_buffers(self) -> None:
        """Releases large reusable frame arrays, DXGI duplication session, and H.264 encoder when idle."""
        self.stop_capture_thread()
        with self._cap_lock:
            self._release_dxgi_cam()
            if self._dxgi_duplicator is not None:
                try:
                    self._dxgi_duplicator.close()
                except Exception:
                    pass
            self._release_h264_encoder()
            self._work_bgra = None
            self._scaled_bgrx = None
            self._snapshot_bgrx = None
            self._prev_capture_bgra = None
            self._last_dxgi_full_bgra = None
            self._cap_slots = [None, None, None]
            self._cap_ready_idx = -1
            self._cap_read_idx = -1
            self._cap_latest_meta = None
            self._v2_last_frame_dims = None
            self._last_encoded_frame = None
            self._last_diff_sample = None
            self._last_cursor_state = None
            self._last_cursor_box = None
            self.force_keyframe = True

    def close(self):
        """Shuts down capture thread, executors, H.264/DXGI, and thread-local resources cleanly."""
        if (
            not self.is_running
            and not self._worker_scts
            and self._dxgi_cam is None
            and self._cap_thread is None
            and self._h264_encoder is None
        ):
            return
        self.is_running = False
        self.stop_capture_thread()
        # Wait for in-flight grab/snapshot tasks to finish before closing mss / dxgi handles
        self.executor.shutdown(wait=True, cancel_futures=True)
        self._snapshot_executor.shutdown(wait=True, cancel_futures=True)
        self._release_dxgi_cam()
        if self._dxgi_duplicator is not None:
            try:
                self._dxgi_duplicator.close()
            except Exception:
                pass
        self._release_h264_encoder()
        self._work_bgra = None
        self._scaled_bgrx = None
        self._snapshot_bgrx = None
        self._prev_capture_bgra = None
        self._last_dxgi_full_bgra = None
        self._cap_slots = [None, None, None]
        self._cap_latest_meta = None
        self._last_encoded_frame = None
        self._last_diff_sample = None
        self._resize_cache = None
        self._snapshot_resize_cache = None
        self.cursor_compositor.clear_caches()
        bio = getattr(self._local, "bio_buf", None)
        if bio is not None:
            try:
                bio.close()
            except Exception:
                pass
            self._local.bio_buf = None
        try:
            with self._sct_lock:
                for sct in self._worker_scts:
                    try:
                        sct.close()
                    except Exception:
                        pass
                self._worker_scts.clear()
        except Exception:
            pass
        logger.info("Screen grabber pipeline shut down cleanly.")

# =====================================================================
# AST SECURITY VALIDATOR FOR COMMAND EXECUTION
# =====================================================================
class AstCommandInspector:
    """Performs token analysis on shell commands to enforce HITL policies."""
    @staticmethod
    def inspect(cmd: str) -> Tuple[bool, str]:
        """Returns (is_dangerous, reason)."""
        if not isinstance(cmd, str):
            return True, "Command payload must be a string"

        normalized = cmd.strip()
        if not normalized:
            return True, "Empty command submitted for execution"

        if CommandASTFirewall is not None:
            is_allowed, risk, _, reason = CommandASTFirewall.inspect_and_sanitize(normalized)
            return (not is_allowed or risk in ("BLOCKED", "REQUIRES_BIOMETRIC")), reason

        lower_cmd = normalized.lower()
        for pattern in CRITICAL_COMMAND_PATTERNS:
            if " " in pattern or "=" in pattern:
                if re.search(rf"(?:^|[\s;|&]){re.escape(pattern)}(?:$|[\s;|&])", lower_cmd):
                    return True, f"Command contains restricted administrative token: '{pattern}'"
            elif re.search(rf"(?<![a-z0-9_-]){re.escape(pattern)}(?![a-z0-9_-])", lower_cmd):
                return True, f"Command contains restricted administrative token: '{pattern}'"

        collapsed = lower_cmd.replace("^", "").replace("'", "").replace('"', "")
        if any(hazard in collapsed for hazard in (";", "&&", "||", "| rm", "> /dev", "cmd /c", "powershell -command", "rm -rf")):
            return True, "Command contains restricted chaining or pipeline tokens"

        exact_hazards = {"taskkill", "shutdown", "format", "rm", "del", "rmdir", "remove-item", "stop-process", "reboot", "poweroff", "mkfs", "diskpart"}
        try:
            tokens = shlex.split(normalized, posix=(platform.system() != "Windows"))
            for t in tokens:
                token = os.path.basename(t.lower().strip().replace('"', '').replace("'", ""))
                base_token = token.split(".")[0]
                if token in exact_hazards or base_token in exact_hazards:
                    return True, f"Dangerous command in execution chain: '{t}'"
        except ValueError:
            return True, "Unbalanced quotation marks or invalid shell syntax"

        return False, "Command passed security policy"

# =====================================================================
# LIGHTWEIGHT LAN UDP DISCOVERY RESPONDER (ZERO-SECRET BROADCAST REPLY)
# =====================================================================
class _LanDiscoveryProtocol(asyncio.DatagramProtocol):
    """Responds to LAN UDP `CST_DISCOVER_V1` probes with public host metadata only."""

    def __init__(self, daemon: "HostAgentDaemon") -> None:
        self._daemon = daemon
        self.transport: Optional[asyncio.DatagramTransport] = None
        self._reply_history: Dict[str, List[float]] = {}

    def connection_made(self, transport: asyncio.BaseTransport) -> None:
        self.transport = transport  # type: ignore[assignment]

    def datagram_received(self, data: bytes, addr: Tuple[str, int]) -> None:
        if not self._daemon.is_running or not addr:
            return
        self._daemon._refresh_runtime_policies_throttled(1.0)
        if self._daemon.is_paused:
            return
        if not data or len(data) > 64:
            return
        if data != DISCOVERY_PROBE_BYTES and data.strip() != DISCOVERY_PROBE_BYTES:
            return
        sender_ip = addr[0] if addr else ""
        if self._daemon._is_client_blacklisted(sender_ip):
            return
        if self._daemon.subnet_geofence_only and not is_local_or_private_ip(sender_ip):
            return
        now_mono = time.monotonic()
        recent = [t for t in self._reply_history.get(sender_ip, []) if (now_mono - t) < 1.0]
        if len(recent) >= 10:
            return
        recent.append(now_mono)
        self._reply_history[sender_ip] = recent
        if len(self._reply_history) > 256:
            self._reply_history.pop(next(iter(self._reply_history)), None)
        tr = self.transport
        if tr is None or tr.is_closing():
            return
        try:
            tr.sendto(self._daemon._build_discovery_response(), addr)
        except Exception as exc:
            logger.debug("UDP discovery reply failed to %s: %s", addr, exc)

    def error_received(self, exc: Exception) -> None:
        logger.debug("UDP discovery socket error: %s", exc)

    def connection_lost(self, exc: Optional[Exception]) -> None:
        if self._daemon._udp_discovery_transport is self.transport:
            self._daemon._udp_discovery_transport = None
            self._daemon._udp_discovery_port_bound = None
        ev = self._daemon._udp_discovery_closed_event
        if ev is not None:
            ev.set()


# =====================================================================
# MAIN AI NETCONTROLLER HOST AGENT DAEMON
# =====================================================================
class HostAgentDaemon:
    def __init__(
        self,
        host: Optional[str] = None,
        port: Optional[int] = None,
        gui_state: Any = None,
        enable_tray: Optional[bool] = None,
        enable_mdns: Optional[bool] = None,
        enable_udp_discovery: Optional[bool] = None,
        discovery_port: Optional[int] = None,
        health_file: Optional[str] = None,
    ):
        self.config = load_config() if load_config else {}
        self.host = host or self.config.get("bind_host", "0.0.0.0")
        self.port = port or int(self.config.get("port", 8765))
        self.gui_state = gui_state
        self.health_file: Optional[str] = (
            str(health_file).strip()
            if health_file
            else (os.environ.get("AI_HEALTH_FILE") or "").strip() or None
        )
        self._exit_code: int = 0
        self._client_caps: Dict[WebSocketServerProtocol, Dict[str, Any]] = {}
        self._hostname = socket.gethostname()
        self._os_name = platform.system()
        self.clients: Set[WebSocketServerProtocol] = set()
        self.authenticated_clients: Set[WebSocketServerProtocol] = set()
        self._client_vaults: Dict[WebSocketServerProtocol, Any] = {}
        self._client_secrets: Dict[WebSocketServerProtocol, bytes] = {}
        self._client_replay: Dict[WebSocketServerProtocol, Any] = {}
        self._client_outbound_seq: Dict[WebSocketServerProtocol, int] = {}
        self._ws_write_locks: Dict[WebSocketServerProtocol, asyncio.Lock] = {}
        self._ws_crypto_locks: Dict[WebSocketServerProtocol, asyncio.Lock] = {}
        self._pending_pairings: Dict[WebSocketServerProtocol, Tuple[bytearray, bytes, bytes, bytes, float]] = {}
        self._clients_need_keyframe: Set[WebSocketServerProtocol] = set()
        self._clients_explicit_sync: Set[WebSocketServerProtocol] = set()
        self._client_auth_ts: Dict[WebSocketServerProtocol, float] = {}
        self._client_frame_inflight: Set[WebSocketServerProtocol] = set()
        self._client_frame_timeouts: Dict[WebSocketServerProtocol, int] = {}
        self._client_ack_capable: Set[WebSocketServerProtocol] = set()
        self._client_unacked_frames: Dict[WebSocketServerProtocol, int] = {}
        self._client_last_frame_sent_ts: Dict[WebSocketServerProtocol, float] = {}
        self._client_credit_waiting: Set[WebSocketServerProtocol] = set()
        self._client_mailboxes: Dict[WebSocketServerProtocol, Any] = {}
        self._client_mailbox_events: Dict[WebSocketServerProtocol, asyncio.Event] = {}
        self._client_ack_events: Dict[WebSocketServerProtocol, asyncio.Event] = {}
        self._client_sender_tasks: Dict[WebSocketServerProtocol, asyncio.Task] = {}
        self._client_stall_since: Dict[WebSocketServerProtocol, float] = {}
        self.abr_manager: Optional[Any] = (
            StreamAbrManager(default_width=1920, default_height=1080, default_quality=80, default_fps=60)
            if StreamAbrManager is not None
            else None
        )
        self._client_pressed_buttons: Dict[WebSocketServerProtocol, Set[str]] = {}
        self._pressed_buttons_lock = threading.Lock()
        self._crypto_executor: Optional[ThreadPoolExecutor] = ThreadPoolExecutor(
            max_workers=1, thread_name_prefix="CryptoTx"
        )
        self._input_executor: Optional[ThreadPoolExecutor] = ThreadPoolExecutor(
            max_workers=1, thread_name_prefix="InputInject"
        )
        self._latest_abs_move: Optional[Tuple[int, int]] = None
        self._abs_move_drain_task: Optional[asyncio.Task] = None
        self._pair_init_attempts: Dict[str, List[float]] = {}
        self._ollama_sem: Optional[asyncio.Semaphore] = None
        self._lock_check_cache: Tuple[float, bool] = (0.0, False)
        self._stream_wake_event: Optional[asyncio.Event] = None
        self._post_auth_wake_handles: Set[asyncio.TimerHandle] = set()
        self._background_tasks: List[asyncio.Task] = []
        self._background_task_set: Set[asyncio.Task] = set()
        self._owns_loop: bool = False
        self._start_time: float = time.time()
        self._last_policy_refresh_ts: float = 0.0
        self._pin_fail_by_ip: Dict[str, Tuple[int, float]] = {}
        self._pin_fail_count_storage: int = 0
        self._pin_lockout_until_storage: float = 0.0
        self._initial_env_secret: str = (
            os.environ.get("AI_AGENT_SECRET") or os.environ.get("CST_AGENT_SECRET") or ""
        ).strip()
        self._secret_rotated: bool = False
        self._last_cfg_mtime: float = self._safe_cfg_mtime()
        self._last_cfg_rev: int = int(get_config_revision())
        self._last_cfg_stat_ts: float = 0.0
        self._local_ip_cache: Tuple[float, str] = (0.0, "")
        self._cached_mac_entry: Tuple[float, str, str] = (0.0, "", "")
        self._cached_monitor_count: int = 1
        self._disk_pct_cache: Tuple[float, float] = (0.0, 0.0)
        self.tls_fingerprint: str = ""
        self._tls_active: bool = False
        self._udp_discovery_transport: Optional[asyncio.DatagramTransport] = None
        self._udp_discovery_port_bound: Optional[int] = None
        self._udp_discovery_closed_event: Optional[asyncio.Event] = None
        self._last_tray_title: str = ""
        if discovery_port is not None:
            self.discovery_port: int = max(0, min(65535, int(discovery_port)))
        else:
            env_disc_port = (
                os.environ.get("AI_DISCOVERY_PORT")
                or os.environ.get("CST_DISCOVERY_PORT")
                or ""
            ).strip()
            cfg_disc_port = self.config.get("discovery_port", DEFAULT_DISCOVERY_UDP_PORT)
            raw_disc_port = env_disc_port if env_disc_port else cfg_disc_port
            try:
                parsed_dp = int(raw_disc_port)
                self.discovery_port = parsed_dp if 0 <= parsed_dp <= 65535 else DEFAULT_DISCOVERY_UDP_PORT
            except (TypeError, ValueError):
                self.discovery_port = DEFAULT_DISCOVERY_UDP_PORT
        if enable_udp_discovery is None:
            self._enable_udp_discovery: bool = (
                os.environ.get("AI_DISABLE_UDP_DISCOVERY") != "1"
                and bool(self.config.get("udp_discovery_enabled", True))
            )
        else:
            self._enable_udp_discovery = bool(enable_udp_discovery)

        # Persistent credentials & policies (CSPRNG only, never hardcoded fallbacks)
        self.pairing_pin: str = str(self.config.get("pairing_pin") or f"{secrets.randbelow(900000) + 100000}")
        self.pairing_token: str = str(self.config.get("pairing_token") or f"ainet_{secrets.token_hex(24)}")
        raw_hitl_sec = (os.environ.get("AI_HITL_SECRET") or str(self.config.get("hitl_secret") or "")).strip()
        if raw_hitl_sec and not hmac.compare_digest(raw_hitl_sec, self.pairing_token):
            self.hitl_secret: bytes = raw_hitl_sec.encode("utf-8")
        else:
            # Distinct host-only HITL secret so a remote client holding pairing_token cannot self-approve HITL
            self.hitl_secret = secrets.token_bytes(32)
        self.pin_issued_at: float = float(self.config.get("pin_issued_at") or time.time())
        self.pin_ttl_seconds: float = float(self.config.get("pin_ttl_seconds") or PIN_TTL_SECONDS)
        self._last_gui_bl_sig: Optional[Tuple[int, str]] = None
        self.view_only_mode: bool = bool(self.config.get("view_only_mode", False))
        self.require_hitl_approval: bool = bool(self.config.get("require_hitl_approval", True))
        self.clipboard_sync_allowed: bool = bool(self.config.get("clipboard_sync_allowed", True))
        self.file_transfer_enabled: bool = bool(self.config.get("file_transfer_enabled", True))
        self.audio_control_enabled: bool = bool(self.config.get("audio_control_enabled", True))
        self.ollama_bridge_enabled: bool = bool(self.config.get("ollama_bridge_enabled", True))
        self.auto_lock_on_disconnect: bool = bool(self.config.get("auto_lock_on_disconnect", False))
        self.auto_ban_intrusion: bool = bool(self.config.get("auto_ban_intrusion", True))
        self.subnet_geofence_only: bool = bool(self.config.get("subnet_geofence_only", True))
        self.require_hmac_auth: bool = bool(self.config.get("require_hmac_auth", True))
        self.require_aead: bool = bool(self.config.get("require_aead", True))
        self.require_tls: bool = bool(self.config.get("require_tls", False))
        self.allowed_origins: Set[str] = {
            str(o).strip().lower() for o in (self.config.get("allowed_origins") or []) if str(o).strip()
        }
        self.security_profile: str = str(self.config.get("security_profile", "balanced"))
        self.target_fps: int = max(5, min(120, int(self.config.get("target_fps", 60) or 60)))
        self.is_paused: bool = bool(self.config.get("paused", False))
        self.blacklisted_ips: Set[str] = self._extract_blacklisted_ips(self.config.get("blacklisted_devices"))
        self._stream_paused_clients: Set[WebSocketServerProtocol] = set()
        if self.gui_state is not None:
            self._sync_gui_state_on_attach()

        # Per-connection nonce tracking: ws -> (nonce_bytes, timestamp)
        self.active_nonces: Dict[WebSocketServerProtocol, Tuple[bytes, float]] = {}
        self.screen_pipeline = AdaptiveScreenPipeline()
        self.screen_pipeline.set_target_fps(self.target_fps)
        self.multi_monitor = MultiMonitorStreamer() if MultiMonitorStreamer else None
        if self.multi_monitor is not None and getattr(self.multi_monitor, "_sct", None) is not None:
            try:
                mons = getattr(self.multi_monitor._sct, "monitors", None)
                if mons:
                    self._cached_monitor_count = max(1, len(mons) - 1)
            except Exception:
                pass
        self.zeroconf: Optional[AsyncZeroconf] = None
        self.service_info: Optional[ServiceInfo] = None
        self.server = None
        self.is_running = True
        self.capture_fps: float = 0.0
        self.pending_approvals: Dict[str, Dict[str, Any]] = {}
        self.tray_icon = None
        self._tray_lock = threading.Lock()
        self._tray_stop_event = threading.Event()
        self._tray_thread: Optional[threading.Thread] = None
        if enable_tray is None:
            self._enable_tray = (
                os.environ.get("AI_DISABLE_TRAY") != "1"
                and bool(self.config.get("enable_tray_icon", True))
                and _has_desktop_display()
            )
        else:
            self._enable_tray = bool(enable_tray)
        if enable_mdns is None:
            self._enable_mdns = (
                os.environ.get("AI_DISABLE_MDNS") != "1"
                and bool(self.config.get("mdns_enabled", True))
            )
        else:
            self._enable_mdns = bool(enable_mdns)
        self.file_writer = HostFileWriter() if HostFileWriter else None
        chaos_enabled = os.environ.get("AI_CHAOS_MODE", os.environ.get("CST_CHAOS_MODE", "0")) == "1"
        self.chaos_shield = NetworkFuzzerShield(ChaosProfile(enabled=chaos_enabled)) if NetworkFuzzerShield else None
        self.loop: Optional[asyncio.AbstractEventLoop] = None
        self._loop_thread_id: Optional[int] = None
        self._failed_auth_attempts: Dict[str, List[float]] = {}

    @staticmethod
    def _extract_blacklisted_ips(raw_list: Any) -> Set[str]:
        ips: Set[str] = set()
        if not isinstance(raw_list, list):
            return ips
        for item in raw_list:
            if isinstance(item, str) and item.strip():
                ips.add(item.strip())
            elif isinstance(item, dict):
                ip_val = str(item.get("ip", "")).strip()
                if ip_val:
                    ips.add(ip_val)
        return ips

    def _wake_stream(self) -> None:
        """Signals the screen stream loop immediately after input or viewport activity."""
        self.screen_pipeline.consecutive_static = 0
        cap_ev = getattr(self.screen_pipeline, "_cap_wake_event", None)
        if cap_ev is not None:
            cap_ev.set()
        ev = self._stream_wake_event
        if ev is not None and self.loop is not None and self.loop.is_running():
            if threading.get_ident() == self._loop_thread_id:
                ev.set()
            else:
                self.loop.call_soon_threadsafe(ev.set)

    def _schedule_post_auth_keyframe_wake(self, delay_sec: float = 0.04) -> None:
        """Schedules a rapid stream wake after vault handshake so clients get a keyframe promptly."""
        loop = self.loop
        if loop is None or not loop.is_running() or not self.is_running:
            self._wake_stream()
            return

        handle_ref: List[Optional[asyncio.TimerHandle]] = [None]

        def _fire() -> None:
            h = handle_ref[0]
            if h is not None:
                self._post_auth_wake_handles.discard(h)
            if self.is_running:
                self._wake_stream()

        def _arm() -> None:
            if not self.is_running:
                return
            h = loop.call_later(max(0.0, float(delay_sec)), _fire)
            handle_ref[0] = h
            self._post_auth_wake_handles.add(h)

        if threading.get_ident() == self._loop_thread_id:
            _arm()
        else:
            loop.call_soon_threadsafe(_arm)

    def _cancel_post_auth_wake_handles(self) -> None:
        for h in list(self._post_auth_wake_handles):
            try:
                h.cancel()
            except Exception:
                pass
        self._post_auth_wake_handles.clear()

    def _get_effective_ws_port(self) -> int:
        """Returns the live bound WebSocket TCP port."""
        if self.port and int(self.port) > 0:
            return int(self.port)
        srv = self.server
        socks = getattr(srv, "sockets", None) if srv is not None else None
        if socks:
            try:
                return int(socks[0].getsockname()[1])
            except Exception:
                pass
        return int(self.port or 8765)

    def _build_discovery_response(self) -> bytes:
        """Builds public zero-secret JSON discovery metadata (NEVER exposes PINs, tokens, or secrets)."""
        payload = {
            "protocol": DISCOVERY_PROTOCOL_TOKEN,
            "hostname": self._hostname,
            "ws_port": self._get_effective_ws_port(),
            "tls": bool(self.tls_fingerprint or self._tls_active),
            "os": self._os_name,
            "version": AGENT_DISCOVERY_VERSION,
        }
        return json.dumps(payload, separators=(",", ":")).encode("utf-8")

    async def _start_udp_discovery(self) -> None:
        """Starts lightweight LAN UDP discovery responder (default UDP 8766; skipped gracefully on bind failure)."""
        if not self._enable_udp_discovery:
            return
        loop = self.loop or asyncio.get_running_loop()
        bind_host = "127.0.0.1" if self.host in ("127.0.0.1", "localhost") else "0.0.0.0"
        try:
            self._udp_discovery_closed_event = asyncio.Event()
            transport, _ = await loop.create_datagram_endpoint(
                lambda: _LanDiscoveryProtocol(self),
                local_addr=(bind_host, self.discovery_port),
                family=socket.AF_INET,
                allow_broadcast=True,
            )
            self._udp_discovery_transport = transport
            sockname = transport.get_extra_info("sockname")
            self._udp_discovery_port_bound = int(sockname[1]) if sockname else self.discovery_port
            logger.info(
                "LAN UDP Discovery Responder active on %s:%d (%s)",
                bind_host,
                self._udp_discovery_port_bound,
                DISCOVERY_PROTOCOL_TOKEN,
            )
        except Exception as exc:
            self._udp_discovery_transport = None
            self._udp_discovery_port_bound = None
            self._udp_discovery_closed_event = None
            logger.warning(
                "LAN UDP Discovery Responder skipped (could not bind UDP %s:%d): %s",
                bind_host,
                self.discovery_port,
                exc,
            )

    def _close_udp_discovery(self) -> None:
        """Closes LAN UDP discovery socket cleanly."""
        tr = self._udp_discovery_transport
        self._udp_discovery_transport = None
        self._udp_discovery_port_bound = None
        if tr is not None:
            try:
                tr.close()
            except Exception:
                pass
            # If no running event loop will pump connection_lost, release OS socket immediately
            try:
                asyncio.get_running_loop()
            except RuntimeError:
                try:
                    sock = tr.get_extra_info("socket")
                    if sock is not None:
                        sock.close()
                except Exception:
                    pass

    async def _close_udp_discovery_async(self) -> None:
        """Closes LAN UDP discovery transport and waits briefly for OS socket teardown."""
        tr = self._udp_discovery_transport
        ev = self._udp_discovery_closed_event
        self._udp_discovery_transport = None
        self._udp_discovery_port_bound = None
        if tr is not None:
            try:
                tr.close()
            except Exception:
                pass
            if ev is not None and not ev.is_set():
                try:
                    await asyncio.wait_for(ev.wait(), timeout=0.25)
                except Exception:
                    pass
        self._udp_discovery_closed_event = None

    @property
    def _pin_fail_count(self) -> int:
        return self._pin_fail_count_storage

    @_pin_fail_count.setter
    def _pin_fail_count(self, val: int) -> None:
        self._pin_fail_count_storage = int(val)
        if val <= 0:
            self._pin_fail_by_ip.clear()

    @property
    def _pin_lockout_until(self) -> float:
        return self._pin_lockout_until_storage

    @_pin_lockout_until.setter
    def _pin_lockout_until(self, val: float) -> None:
        self._pin_lockout_until_storage = float(val)
        if val <= 0.0:
            self._pin_fail_by_ip.clear()

    def _is_pin_locked_out(self, client_ip: str, now_ts: float) -> bool:
        _, lockout_until = self._pin_fail_by_ip.get(client_ip, (0, 0.0))
        return now_ts < lockout_until

    def _record_pin_failure(self, client_ip: str, now_ts: float) -> Tuple[int, float]:
        cnt, until = self._pin_fail_by_ip.get(client_ip, (0, 0.0))
        if now_ts >= until and cnt >= 5:
            cnt = 0
        cnt += 1
        if cnt >= 5:
            until = now_ts + 60.0
            logger.warning("PAIR PIN rate-limit lockout triggered for %s (60s)", client_ip)
        self._pin_fail_by_ip[client_ip] = (cnt, until)
        if len(self._pin_fail_by_ip) > 1024:
            self._pin_fail_by_ip.pop(next(iter(self._pin_fail_by_ip)), None)
        self._pin_fail_count_storage = cnt
        self._pin_lockout_until_storage = until
        return cnt, until

    def _reset_pin_failures(self, client_ip: str) -> None:
        self._pin_fail_by_ip.pop(client_ip, None)
        self._pin_fail_count_storage = 0
        self._pin_lockout_until_storage = 0.0

    def _next_outbound_seq(self, ws: WebSocketServerProtocol) -> int:
        """Allocates a strictly monotonic 32-bit sequence number (>= 1) per client connection."""
        nxt = ((self._client_outbound_seq.get(ws, 0) + 1) & 0xFFFFFFFF) or 1
        if ws in self.clients or ws in self._ws_write_locks:
            self._client_outbound_seq[ws] = nxt
        return nxt

    def _safe_cfg_mtime(self) -> float:
        try:
            path = get_config_path() if callable(get_config_path) else ""
            return float(os.path.getmtime(path)) if path and os.path.isfile(path) else 0.0
        except Exception:
            return 0.0

    def _track_task(self, coro: Any) -> asyncio.Task:
        """Schedules an async background task and cleans up / logs errors safely."""
        task = asyncio.create_task(coro)
        self._background_task_set.add(task)

        def _on_done(t: asyncio.Task) -> None:
            self._background_task_set.discard(t)
            if t.cancelled():
                return
            exc = t.exception()
            if exc is not None:
                logger.error("Unhandled background task exception: %s", exc)

        task.add_done_callback(_on_done)
        return task

    def _sync_gui_state_on_attach(self) -> None:
        if self.gui_state is None:
            return
        self.gui_state.pairing_pin = self.pairing_pin
        self.gui_state.pairing_token = self.pairing_token
        self.gui_state.view_only_mode = self.view_only_mode
        self.gui_state.require_hitl_approval = self.require_hitl_approval
        self.gui_state.clipboard_sync_allowed = self.clipboard_sync_allowed
        self.gui_state.auto_lock_on_disconnect = self.auto_lock_on_disconnect
        self.gui_state.auto_ban_intrusion = self.auto_ban_intrusion
        self.gui_state.subnet_geofence_only = self.subnet_geofence_only

    def _refresh_runtime_policies(self, force_disk: bool = False) -> None:
        """Synchronizes live policy toggles and credentials from gui_state or persisted config (TTL cached)."""
        now_mono = time.monotonic()
        curr_rev = int(get_config_revision()) if callable(get_config_revision) else 0
        need_disk = force_disk or (curr_rev != self._last_cfg_rev)
        if not need_disk and (now_mono - self._last_cfg_stat_ts) >= 1.0:
            self._last_cfg_stat_ts = now_mono
            cfg_mtime = self._safe_cfg_mtime()
            if cfg_mtime > self._last_cfg_mtime:
                self._last_cfg_mtime = cfg_mtime
                need_disk = True

        if need_disk and callable(load_config):
            self._last_cfg_rev = curr_rev
            self._last_cfg_stat_ts = now_mono
            self._last_cfg_mtime = self._safe_cfg_mtime()
            try:
                cfg = load_config() or {}
                if isinstance(cfg, dict):
                    disk_tok = str(cfg.get("pairing_token") or "").strip()
                    disk_pin = str(cfg.get("pairing_pin") or "").strip()
                    if disk_tok and disk_tok != self.pairing_token:
                        self.pairing_token = disk_tok
                        self._secret_rotated = True
                    if disk_pin and disk_pin != self.pairing_pin:
                        self.pairing_pin = disk_pin
                        self.pin_issued_at = float(cfg.get("pin_issued_at") or time.time())
                    raw_pin_ttl = cfg.get("pin_ttl_seconds")
                    if isinstance(raw_pin_ttl, (int, float)) and not isinstance(raw_pin_ttl, bool) and 60 <= raw_pin_ttl <= 86400:
                        self.pin_ttl_seconds = float(raw_pin_ttl)
                    self.view_only_mode = bool(cfg.get("view_only_mode", self.view_only_mode))
                    if "paused" in cfg:
                        self.is_paused = bool(cfg.get("paused", self.is_paused))
                    self.require_hitl_approval = bool(cfg.get("require_hitl_approval", self.require_hitl_approval))
                    self.clipboard_sync_allowed = bool(cfg.get("clipboard_sync_allowed", self.clipboard_sync_allowed))
                    self.file_transfer_enabled = bool(cfg.get("file_transfer_enabled", self.file_transfer_enabled))
                    self.audio_control_enabled = bool(cfg.get("audio_control_enabled", self.audio_control_enabled))
                    self.ollama_bridge_enabled = bool(cfg.get("ollama_bridge_enabled", self.ollama_bridge_enabled))
                    self.auto_lock_on_disconnect = bool(cfg.get("auto_lock_on_disconnect", self.auto_lock_on_disconnect))
                    self.auto_ban_intrusion = bool(cfg.get("auto_ban_intrusion", self.auto_ban_intrusion))
                    self.subnet_geofence_only = bool(cfg.get("subnet_geofence_only", self.subnet_geofence_only))
                    self.require_hmac_auth = bool(cfg.get("require_hmac_auth", self.require_hmac_auth))
                    self.require_aead = bool(cfg.get("require_aead", self.require_aead))
                    self.require_tls = bool(cfg.get("require_tls", self.require_tls))
                    self.security_profile = str(cfg.get("security_profile", self.security_profile))
                    raw_fps = cfg.get("target_fps")
                    if isinstance(raw_fps, int) and not isinstance(raw_fps, bool) and 5 <= raw_fps <= 120:
                        self.target_fps = raw_fps
                        self.screen_pipeline.set_target_fps(raw_fps)
                    if isinstance(cfg.get("allowed_origins"), list):
                        self.allowed_origins = {str(o).strip().lower() for o in cfg["allowed_origins"] if str(o).strip()}
                    if "blacklisted_devices" in cfg:
                        self.blacklisted_ips = self._extract_blacklisted_ips(cfg.get("blacklisted_devices"))
                    # Propagate external disk updates (e.g. Web Console changes) into attached GUI state
                    # so stale in-memory GUI fields do not immediately revert disk updates below.
                    if self.gui_state is not None and not getattr(self.gui_state, "_saving_config", False):
                        with self.gui_state.lock:
                            self.gui_state.pairing_token = self.pairing_token
                            self.gui_state.pairing_pin = self.pairing_pin
                            self.gui_state.pin_issued_at = int(self.pin_issued_at)
                            self.gui_state.view_only_mode = self.view_only_mode
                            self.gui_state.is_paused = self.is_paused
                            self.gui_state.require_hitl_approval = self.require_hitl_approval
                            self.gui_state.clipboard_sync_allowed = self.clipboard_sync_allowed
                            self.gui_state.file_transfer_enabled = self.file_transfer_enabled
                            self.gui_state.audio_control_enabled = self.audio_control_enabled
                            self.gui_state.ollama_bridge_enabled = self.ollama_bridge_enabled
                            self.gui_state.auto_lock_on_disconnect = self.auto_lock_on_disconnect
                            self.gui_state.auto_ban_intrusion = self.auto_ban_intrusion
                            self.gui_state.subnet_geofence_only = self.subnet_geofence_only
                            self.gui_state.require_hmac_auth = self.require_hmac_auth
                            self.gui_state.require_aead = self.require_aead
                            self.gui_state.require_tls = self.require_tls
                            self.gui_state.security_profile = self.security_profile
            except Exception:
                pass
        if self.gui_state is not None:
            gui_tok = getattr(self.gui_state, "pairing_token", None)
            gui_pin = getattr(self.gui_state, "pairing_pin", None)
            if gui_tok and str(gui_tok).strip() != self.pairing_token:
                self.pairing_token = str(gui_tok).strip()
                self._secret_rotated = True
            if gui_pin and str(gui_pin).strip() != self.pairing_pin:
                self.pairing_pin = str(gui_pin).strip()
                self.pin_issued_at = time.time()
            self.view_only_mode = bool(getattr(self.gui_state, "view_only_mode", self.view_only_mode))
            self.require_hitl_approval = bool(getattr(self.gui_state, "require_hitl_approval", self.require_hitl_approval))
            self.clipboard_sync_allowed = bool(getattr(self.gui_state, "clipboard_sync_allowed", self.clipboard_sync_allowed))
            self.file_transfer_enabled = bool(getattr(self.gui_state, "file_transfer_enabled", self.file_transfer_enabled))
            self.audio_control_enabled = bool(getattr(self.gui_state, "audio_control_enabled", self.audio_control_enabled))
            self.ollama_bridge_enabled = bool(getattr(self.gui_state, "ollama_bridge_enabled", self.ollama_bridge_enabled))
            self.auto_lock_on_disconnect = bool(getattr(self.gui_state, "auto_lock_on_disconnect", self.auto_lock_on_disconnect))
            self.auto_ban_intrusion = bool(getattr(self.gui_state, "auto_ban_intrusion", self.auto_ban_intrusion))
            self.subnet_geofence_only = bool(getattr(self.gui_state, "subnet_geofence_only", self.subnet_geofence_only))
            self.require_hmac_auth = bool(getattr(self.gui_state, "require_hmac_auth", self.require_hmac_auth))
            self.require_aead = bool(getattr(self.gui_state, "require_aead", self.require_aead))
            self.security_profile = str(getattr(self.gui_state, "security_profile", self.security_profile))
            self.is_paused = bool(getattr(self.gui_state, "is_paused", False))
            gui_bl = getattr(self.gui_state, "blacklisted_devices", None)
            if gui_bl:
                with self.gui_state.lock:
                    bl_len = len(gui_bl)
                    last_ip = ""
                    if bl_len > 0:
                        last_item = gui_bl[-1]
                        last_ip = str(last_item.get("ip", "") if isinstance(last_item, dict) else last_item)
                    bl_sig = (bl_len, last_ip)
                    if bl_sig != self._last_gui_bl_sig:
                        bl_copy = list(gui_bl)
                        self._last_gui_bl_sig = bl_sig
                    else:
                        bl_copy = None
                if bl_copy is not None:
                    self.blacklisted_ips.update(self._extract_blacklisted_ips(bl_copy))
            else:
                self._last_gui_bl_sig = None
            unbanned = getattr(self.gui_state, "_unbanned_ips", None)
            if unbanned:
                with self.gui_state.lock:
                    to_unban = list(unbanned)
                    unbanned.clear()
                self._last_gui_bl_sig = None
                for uip in to_unban:
                    self.blacklisted_ips.discard(uip)
                    self._failed_auth_attempts.pop(uip, None)
                    self._pin_fail_by_ip.pop(uip, None)
            if hasattr(self.gui_state, "tls_fingerprint"):
                self.gui_state.tls_fingerprint = self.tls_fingerprint
            if hasattr(self.gui_state, "tls_enabled"):
                self.gui_state.tls_enabled = bool(self.tls_fingerprint)

    def _refresh_runtime_policies_throttled(self, min_interval: float = 0.25) -> None:
        """Rate-limited policy sync for high-frequency packet receive loops."""
        now_mono = time.monotonic()
        if (now_mono - self._last_policy_refresh_ts) >= min_interval:
            self._last_policy_refresh_ts = now_mono
            self._refresh_runtime_policies()

    def _aead_required(self) -> bool:
        """Returns True when host policy mandates an established ChaCha20-Poly1305 AEAD vault."""
        return bool(self.require_aead or self.security_profile in ("strict", "zero_trust"))

    def _is_client_ready_for_stream(self, ws: WebSocketServerProtocol) -> bool:
        """Returns False while a vault handshake is in progress or when AEAD is required but absent."""
        if ws in self._stream_paused_clients:
            return False
        vault = self._client_vaults.get(ws)
        if vault is not None and not vault.is_established:
            return False
        if self._aead_required() and (vault is None or not vault.is_established):
            return False
        return True

    def _is_client_blacklisted(self, client_ip: str) -> bool:
        if client_ip in self.blacklisted_ips:
            return True
        if self.gui_state is not None and hasattr(self.gui_state, "is_ip_blacklisted"):
            return bool(self.gui_state.is_ip_blacklisted(client_ip))
        return False

    def _get_ws_write_lock(self, ws: WebSocketServerProtocol) -> asyncio.Lock:
        """Returns per-socket write lock without leaking disconnected sockets into the map."""
        lock = self._ws_write_locks.get(ws)
        if lock is not None:
            return lock
        lock = asyncio.Lock()
        if ws in self.clients:
            self._ws_write_locks[ws] = lock
        return lock

    def _get_ws_crypto_lock(self, ws: WebSocketServerProtocol) -> asyncio.Lock:
        """Serializes per-socket sequence + AEAD nonce progression without holding the socket write lock."""
        lock = self._ws_crypto_locks.get(ws)
        if lock is not None:
            return lock
        lock = asyncio.Lock()
        if ws in self.clients:
            self._ws_crypto_locks[ws] = lock
        return lock

    @staticmethod
    def _configure_accepted_socket(sock: Optional[socket.socket]) -> None:
        if sock is None:
            return
        for opt_name, val in (
            (getattr(socket, "TCP_NODELAY", None), 1),
        ):
            if opt_name is not None:
                try:
                    sock.setsockopt(socket.IPPROTO_TCP, opt_name, val)
                except Exception:
                    pass
        for opt_name, val in (
            (getattr(socket, "SO_SNDBUF", None), 1_048_576),
            (getattr(socket, "SO_RCVBUF", None), 524_288),
        ):
            if opt_name is not None:
                try:
                    sock.setsockopt(socket.SOL_SOCKET, opt_name, val)
                except Exception:
                    pass

    async def _ws_send(self, ws: WebSocketServerProtocol, data: Any) -> None:
        """Serializes concurrent writes onto a WebSocket transport cleanly."""
        async with self._get_ws_write_lock(ws):
            await ws.send(data)

    @staticmethod
    def _has_running_event_loop() -> bool:
        try:
            asyncio.get_running_loop()
            return True
        except RuntimeError:
            return False

    def _schedule_ws_close_safe(self, ws: WebSocketServerProtocol, code: int = 1001, reason: str = "") -> None:
        """Closes a WebSocket only creating a close coroutine when a running loop exists (zero RuntimeWarnings)."""
        if self._has_running_event_loop():
            try:
                self._track_task(ws.close(code=code, reason=reason))
                return
            except Exception:
                pass
        tr = getattr(ws, "transport", None)
        if tr is not None:
            try:
                tr.close()
            except Exception:
                pass

    def force_disconnect_client(self, client_id_or_ip: str):
        """Forcefully disconnects active client socket by id or IP in real time."""
        def _close_matching():
            for ws in list(self.clients):
                peer = getattr(ws, "remote_address", None)
                peer_ip = peer[0] if peer else ""
                peer_port = str(peer[1]) if peer and len(peer) > 1 else ""
                cid = f"{peer_ip}:{peer_port}"
                if client_id_or_ip in (cid, peer_ip, f"{peer_ip}:*"):
                    self._schedule_ws_close_safe(ws, code=1008, reason="Disconnected by host operator")
        if self.loop and self.loop.is_running():
            self.loop.call_soon_threadsafe(_close_matching)
        else:
            _close_matching()

    def _record_auth_failure(self, client_ip: str, client_id: str):
        """Records authentication failure, enforcing headless & GUI auto-ban thresholds."""
        self._refresh_runtime_policies()
        now = time.time()
        failures = [t for t in self._failed_auth_attempts.get(client_ip, []) if now - t < 60.0]
        failures.append(now)
        self._failed_auth_attempts[client_ip] = failures
        if len(self._failed_auth_attempts) > 1024:
            oldest_ip = next(iter(self._failed_auth_attempts))
            self._failed_auth_attempts.pop(oldest_ip, None)

        if self.gui_state is not None:
            self.gui_state.add_log("ALERT", f"Failed authentication attempt from {client_id}")

        if len(failures) >= 3 and self.auto_ban_intrusion:
            self.blacklisted_ips.add(client_ip)
            logger.warning("AUTO-BAN TRIGGERED: Blacklisted %s due to 3+ failed auth attempts.", client_ip)
            if self.gui_state is not None and hasattr(self.gui_state, "blacklist_client"):
                try:
                    self.gui_state.blacklist_client(
                        client_id_or_ip=client_ip,
                        device_name=f"Intruder ({client_ip})",
                        reason="Auto-banned after 3 failed auth attempts",
                    )
                    return
                except Exception as exc:
                    logger.debug("GUI state auto-ban sync error for %s: %s", client_ip, exc)
            try:
                cfg = load_config() if load_config else {}
                bl = list(cfg.get("blacklisted_devices") or [])
                already_present = any(
                    (isinstance(x, str) and x.strip() == client_ip)
                    or (isinstance(x, dict) and str(x.get("ip", "")).strip() == client_ip)
                    for x in bl
                )
                if not already_present:
                    bl.append(client_ip)
                    cfg["blacklisted_devices"] = bl
                    if save_config:
                        save_config(cfg)
            except Exception as exc:
                logger.debug("Could not persist auto-ban for %s: %s", client_ip, exc)

    def _get_current_secret(self) -> bytes:
        """Returns configured persistent/env strong token (respecting rotation)."""
        self._refresh_runtime_policies()
        env_sec = (os.environ.get("AI_AGENT_SECRET") or os.environ.get("CST_AGENT_SECRET") or "").strip()
        if env_sec and (not self._secret_rotated or env_sec != self._initial_env_secret):
            return env_sec.encode("utf-8")
        return str(self.pairing_token).strip().encode("utf-8")

    def _get_valid_secrets(self) -> List[bytes]:
        """Returns active strong secrets for HMAC and token auth (excludes weak 6-digit PINs)."""
        self._refresh_runtime_policies()
        secrets_list: List[bytes] = []
        env_sec = (os.environ.get("AI_AGENT_SECRET") or os.environ.get("CST_AGENT_SECRET") or "").strip()
        if env_sec and (not self._secret_rotated or env_sec != self._initial_env_secret):
            secrets_list.append(env_sec.encode("utf-8"))
        if self.pairing_token:
            tok_b = str(self.pairing_token).strip().encode("utf-8")
            if tok_b and tok_b not in secrets_list:
                secrets_list.append(tok_b)
        if self.gui_state is not None:
            tok = getattr(self.gui_state, "pairing_token", None)
            if tok:
                tok_b = str(tok).strip().encode("utf-8")
                if tok_b and tok_b not in secrets_list:
                    secrets_list.append(tok_b)
        return secrets_list

    def _is_valid_pairing_pin(self, candidate: bytes) -> bool:
        """Verifies short-lived 6-digit pairing PIN for explicit PAIR onboarding only."""
        self._refresh_runtime_policies()
        if not self.pairing_pin:
            return False
        effective_ttl = max(60.0, float(getattr(self, "pin_ttl_seconds", PIN_TTL_SECONDS) or PIN_TTL_SECONDS))
        if (time.time() - self.pin_issued_at) > effective_ttl:
            return False
        pin_b = str(self.pairing_pin).strip().encode("utf-8")
        return bool(pin_b) and hmac.compare_digest(candidate, pin_b)

    async def start(self):
        """Bootstraps TLS context, mDNS advertisement, system tray icon, and WebSocket server."""
        self.loop = asyncio.get_running_loop()
        self._loop_thread_id = threading.get_ident()
        self._stream_wake_event = asyncio.Event()
        logger.info("Initializing AI NetController Host Agent & OS Bridge (v%s)...", AGENT_DISCOVERY_VERSION)

        # Initialize TLS BEFORE mDNS so TXT records accurately advertise tls=1 and full SHA-256 fp
        ssl_ctx = None
        cert_file = os.environ.get("AI_TLS_CERT") or os.environ.get("SSL_CERT_FILE")
        key_file = os.environ.get("AI_TLS_KEY") or os.environ.get("SSL_KEY_FILE")
        auto_tls = self.require_tls or (os.environ.get("AI_TLS_AUTO") == "1")
        if cert_file and key_file and os.path.isfile(cert_file) and os.path.isfile(key_file):
            import ssl
            ssl_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ssl_ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            ssl_ctx.options |= getattr(ssl, "OP_NO_COMPRESSION", 0)
            ssl_ctx.options |= getattr(ssl, "OP_CIPHER_SERVER_PREFERENCE", 0)
            ssl_ctx.load_cert_chain(cert_file, key_file)
            fp = compute_cert_fingerprint(cert_file) if callable(compute_cert_fingerprint) else ""
            if fp:
                self.tls_fingerprint = fp
                if self.gui_state is not None:
                    self.gui_state.tls_fingerprint = fp
                    self.gui_state.tls_enabled = True
            logger.info("TLS enabled for WebSocket transport (%s, fp=%s...)", cert_file, fp[:16] if fp else "n/a")
        elif auto_tls and build_server_ssl_context is not None:
            try:
                ssl_ctx, fp = build_server_ssl_context()
                self.tls_fingerprint = fp
                if self.gui_state is not None:
                    self.gui_state.tls_fingerprint = fp
                    self.gui_state.tls_enabled = True
                logger.info("Auto-generated ECDSA SAN TLS context active (fp=%s...)", fp[:16])
            except Exception as tls_err:
                if self.require_tls:
                    raise RuntimeError(f"require_tls=True but TLS initialization failed: {tls_err}") from tls_err
                logger.warning("Failed to initialize auto-TLS context, falling back cleanly: %s", tls_err)
        elif self.require_tls and ssl_ctx is None:
            raise RuntimeError("require_tls=True but TLS manager is unavailable; refusing plaintext ws:// downgrade.")

        self._tls_active = bool(ssl_ctx is not None)
        proto = "wss" if ssl_ctx else "ws"
        if websockets is not None:
            self.server = await websockets.serve(
                self.handle_connection,
                self.host,
                self.port,
                ssl=ssl_ctx,
                compression=None,
                max_size=MAX_WIRE_FRAME_SIZE,
                max_queue=64,
                write_limit=(1_048_576, 262_144),
                open_timeout=10,
                ping_interval=10,
                ping_timeout=10,
                close_timeout=5,
            )
            logger.info(f"Binary WebSocket Listener active on {proto}://{self.host}:{self.port}")
        else:
            self.server = await asyncio.start_server(
                self._handle_stdlib_ws_client,
                self.host,
                self.port,
                ssl=ssl_ctx,
            )
            logger.info(f"Stdlib RFC-6455 WebSocket Listener active on {proto}://{self.host}:{self.port}")

        await self._start_udp_discovery()
        await self._start_mdns()
        self._start_system_tray()
        if self.health_file:
            try:
                try:
                    from self_updater import write_health_file
                except ImportError:
                    from agent.self_updater import write_health_file
                write_health_file(self.health_file, AGENT_DISCOVERY_VERSION, port=self._get_effective_ws_port())
            except Exception as hf_exc:
                logger.warning("Failed to write health file %s: %s", self.health_file, hf_exc)
        if hasattr(self.screen_pipeline, "start_h264_probe_async"):
            self.screen_pipeline.start_h264_probe_async()

        self._background_tasks.append(asyncio.create_task(self._telemetry_heartbeat_loop()))
        self._background_tasks.append(asyncio.create_task(self._screen_stream_loop()))

    @staticmethod
    def _is_origin_allowed(origin_header: Optional[str]) -> bool:
        """Validates WebSocket Origin header to prevent cross-site WebSocket hijacking (CSWSH)."""
        if not origin_header:
            return True  # Native Android/Python WS clients do not send browser Origin
        try:
            from urllib.parse import urlparse
            parsed = urlparse(origin_header)
            scheme = (parsed.scheme or "").lower()
            if scheme in ("capacitor", "app", "ionic", "tauri"):
                return True
            if scheme not in ("http", "https"):
                return False
            hn = (parsed.hostname or "").lower()
            env_allow = {x.strip().lower() for x in os.environ.get("AI_ALLOWED_ORIGINS", "").split(",") if x.strip()}
            if env_allow and (origin_header.strip().lower() in env_allow or hn in env_allow):
                return True
            if hn in ("localhost", "127.0.0.1", "::1"):
                return True
            if is_local_or_private_ip(hn):
                port = parsed.port or (443 if scheme == "https" else 80)
                return port in (80, 443, 3000, 3001, 4173, 5173, 8080, 8443, 8765)
            return False
        except Exception:
            return False

    async def _handle_stdlib_ws_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        """Zero-dependency RFC 6455 WebSocket fallback with Origin check, control frames, and write lock."""
        try:
            sock = writer.get_extra_info("socket")
            self._configure_accepted_socket(sock)
            key = None
            origin_hdr = None
            header_lines = 0
            header_bytes = 0
            while True:
                line = await asyncio.wait_for(reader.readline(), timeout=5.0)
                if not line or line == b'\r\n':
                    break
                header_lines += 1
                header_bytes += len(line)
                if header_lines > 64 or header_bytes > 16384:
                    writer.write(b"HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\n\r\n")
                    await writer.drain()
                    writer.close()
                    await writer.wait_closed()
                    return
                line_str = line.decode('utf-8', errors='ignore')
                lower = line_str.lower()
                if lower.startswith('sec-websocket-key:'):
                    key = line_str.split(':', 1)[1].strip()
                elif lower.startswith('origin:'):
                    origin_hdr = line_str.split(':', 1)[1].strip()
            if origin_hdr:
                origin_low = origin_hdr.strip().lower()
                if origin_low not in self.allowed_origins and not self._is_origin_allowed(origin_hdr):
                    writer.write(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n")
                    await writer.drain()
                    writer.close()
                    await writer.wait_closed()
                    return
            if not key:
                writer.write(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
                await writer.drain()
                writer.close()
                await writer.wait_closed()
                return
            accept_val = base64.b64encode(
                hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode('utf-8')).digest()
            ).decode('ascii')
            resp = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept_val}\r\n\r\n"
            )
            writer.write(resp.encode('utf-8'))
            await writer.drain()

            peer = writer.get_extra_info('peername') or ('127.0.0.1', 0)

            class _StdlibWsAdapter:
                def __init__(self):
                    self.remote_address = peer
                    self.request_headers = {"Origin": origin_hdr} if origin_hdr else {}
                    self._closed = False
                    self._write_lock = asyncio.Lock()

                async def _send_raw_frame(self, first_byte: int, payload: bytes):
                    async with self._write_lock:
                        if self._closed:
                            return
                        frame = bytearray([first_byte])
                        plen = len(payload)
                        if plen < 126:
                            frame.append(plen)
                        elif plen <= 0xFFFF:
                            frame.append(126)
                            frame.extend(struct.pack("!H", plen))
                        else:
                            frame.append(127)
                            frame.extend(struct.pack("!Q", plen))
                        frame.extend(payload)
                        writer.write(frame)
                        await writer.drain()

                async def send(self, data):
                    is_bin = isinstance(data, (bytes, bytearray))
                    payload = bytes(data) if is_bin else str(data).encode('utf-8')
                    await self._send_raw_frame(0x82 if is_bin else 0x81, payload)

                async def close(self, code: int = 1000, reason: str = ""):
                    if not self._closed:
                        try:
                            close_body = struct.pack("!H", code) + reason.encode("utf-8")[:120]
                            await self._send_raw_frame(0x88, close_body)
                        except Exception:
                            pass
                    self._closed = True
                    try:
                        writer.close()
                        await writer.wait_closed()
                    except Exception:
                        pass

                def __aiter__(self):
                    return self

                async def __anext__(self):
                    frag_opcode: Optional[int] = None
                    frag_buf = bytearray()
                    while not self._closed:
                        try:
                            head = await reader.readexactly(2)
                            b1, b2 = head[0], head[1]
                            is_fin = (b1 & 0x80) != 0
                            opcode = b1 & 0x0F
                            is_masked = (b2 & 0x80) != 0
                            length = b2 & 0x7F
                            if length == 126:
                                length = struct.unpack("!H", await reader.readexactly(2))[0]
                            elif length == 127:
                                length = struct.unpack("!Q", await reader.readexactly(8))[0]
                            if length > MAX_WIRE_FRAME_SIZE:
                                await self.close(code=1009, reason="Message too big")
                                raise StopAsyncIteration
                            if opcode >= 0x08 and (length > 125 or not is_fin):
                                await self.close(code=1002, reason="Invalid control frame")
                                raise StopAsyncIteration
                            mask_key = await reader.readexactly(4) if is_masked else b""
                            raw_payload = await reader.readexactly(length)
                            if is_masked and length > 0:
                                repeated_mask = (mask_key * ((length // 4) + 1))[:length]
                                raw_payload = (
                                    int.from_bytes(raw_payload, "little")
                                    ^ int.from_bytes(repeated_mask, "little")
                                ).to_bytes(length, "little")
                            if opcode == 0x08:  # CLOSE
                                await self.close(code=1000)
                                raise StopAsyncIteration
                            if opcode == 0x09:  # PING -> PONG
                                await self._send_raw_frame(0x8A, raw_payload)
                                continue
                            if opcode == 0x0A:  # PONG -> ignore
                                continue
                            if opcode == 0x00:  # Continuation frame
                                if frag_opcode is None or len(frag_buf) + len(raw_payload) > MAX_WIRE_FRAME_SIZE:
                                    await self.close(code=1009 if frag_opcode is not None else 1002, reason="Invalid continuation frame")
                                    raise StopAsyncIteration
                                frag_buf.extend(raw_payload)
                                if not is_fin:
                                    continue
                                full_payload = bytes(frag_buf)
                                res_opcode = frag_opcode
                                frag_opcode = None
                                frag_buf.clear()
                                if res_opcode == 0x01:
                                    return full_payload.decode('utf-8', errors='replace')
                                return full_payload
                            if frag_opcode is not None:
                                await self.close(code=1002, reason="Unexpected data frame during fragmentation")
                                raise StopAsyncIteration
                            if not is_fin:
                                frag_opcode = opcode
                                frag_buf.clear()
                                frag_buf.extend(raw_payload)
                                continue
                            if opcode == 0x01:
                                return raw_payload.decode('utf-8', errors='replace')
                            return raw_payload
                        except StopAsyncIteration:
                            raise
                        except Exception:
                            raise StopAsyncIteration
                    raise StopAsyncIteration

            adapter = _StdlibWsAdapter()
            await self.handle_connection(adapter)
        except Exception:
            pass
        finally:
            try:
                if not writer.is_closing():
                    writer.close()
                await writer.wait_closed()
            except Exception:
                pass

    async def _start_mdns(self):
        """Registers mDNS service RFC 6762 (_cst-agent._tcp.local)."""
        if not self._enable_mdns or not AsyncZeroconf:
            if not AsyncZeroconf:
                logger.warning("Zeroconf not installed, skipping mDNS broadcast")
            return
        zc = None
        try:
            zc = AsyncZeroconf(ip_version=IPVersion.V4Only)
            self.zeroconf = zc
            local_ip = self._get_local_ip()
            hostname = socket.gethostname()

            desc = {
                'os': platform.system(),
                'version': AGENT_DISCOVERY_VERSION,
                'ai': 'ollama-bridge',
                'hostname': hostname,
                'tls': '1' if self.tls_fingerprint else '0',
                'fp': self.tls_fingerprint if self.tls_fingerprint else '',
            }
            eff_port = self._get_effective_ws_port()
            info = ServiceInfo(
                "_cst-agent._tcp.local.",
                f"{hostname}._cst-agent._tcp.local.",
                addresses=[socket.inet_aton(local_ip)],
                port=eff_port,
                properties=desc,
                server=f"{hostname}.local."
            )
            self.service_info = info
            await asyncio.wait_for(zc.async_register_service(info), timeout=3.0)
            if not self.is_running:
                await self._close_zeroconf_async()
                return
            logger.info(f"mDNS Registered: {hostname}._cst-agent._tcp.local at {local_ip}:{eff_port}")
        except Exception as e:
            logger.warning(f"mDNS Registration error: {e}")
            if self.zeroconf is not None:
                await self._close_zeroconf_async()

    def _get_local_ip(self) -> str:
        """Determines primary non-loopback LAN IPv4 passively with 30s TTL cache (no external 8.8.8.8 probe)."""
        now_mono = time.monotonic()
        cached_ts, cached_ip = self._local_ip_cache
        if cached_ip and (now_mono - cached_ts) < 30.0:
            return cached_ip
        resolved = "127.0.0.1"
        try:
            if psutil is not None:
                stats = psutil.net_if_stats()
                addrs = psutil.net_if_addrs()
                preferred: List[str] = []
                secondary: List[str] = []
                for if_name, if_addrs in addrs.items():
                    if if_name in stats and not stats[if_name].isup:
                        continue
                    lname = if_name.lower()
                    is_virtual = any(tok in lname for tok in ("loopback", "vethernet", "wsl", "hyper-v", "docker", "vmware", "virtualbox"))
                    for addr in if_addrs:
                        if addr.family == socket.AF_INET and addr.address:
                            ip = addr.address
                            if ip.startswith("127.") or ip.startswith("169.254.") or ip == "0.0.0.0":
                                continue
                            if not is_virtual:
                                preferred.append(ip)
                            else:
                                secondary.append(ip)
                if preferred:
                    resolved = preferred[0]
                elif secondary:
                    resolved = secondary[0]
        except Exception:
            pass
        if resolved == "127.0.0.1":
            try:
                for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
                    ip = info[4][0]
                    if ip and not ip.startswith("127.") and not ip.startswith("169.254."):
                        resolved = ip
                        break
            except Exception:
                pass
        self._local_ip_cache = (now_mono, resolved)
        return resolved

    def _build_tray_tooltip(self) -> str:
        """Builds a concise live system tray tooltip (<= 127 chars for Win32 NOTIFYICONDATAW)."""
        eff_port = self._get_effective_ws_port()
        local_ip = self._get_local_ip()
        peers = len(self.authenticated_clients)
        if self.is_paused:
            status = "PAUSED"
        elif self.view_only_mode:
            status = "VIEW-ONLY"
        else:
            status = "ONLINE (TLS)" if self._tls_active else "ONLINE"
        peer_str = f"{peers} peer" if peers == 1 else f"{peers} peers"
        return f"AI NetController — {status} | {local_ip}:{eff_port} | {peer_str}"[:127]

    def _update_tray_tooltip(self) -> None:
        """Updates the live system tray hover tooltip if a tray icon is active."""
        with self._tray_lock:
            icon = self.tray_icon
        if icon is None:
            return
        try:
            title = self._build_tray_tooltip()
            if title != self._last_tray_title:
                self._last_tray_title = title
                icon.title = title
        except Exception:
            pass

    def _copy_to_host_clipboard(self, text: str) -> bool:
        """Copies text to the local host clipboard using pyperclip or native Win32 clipboard."""
        if not text:
            return False
        if pyperclip is not None:
            try:
                pyperclip.copy(text)
                return True
            except Exception:
                pass
        if platform.system() == "Windows":
            return _win32_clipboard_set(text)
        return False

    def _start_system_tray(self):
        """Initializes high-visibility background Windows system tray icon with rich controls."""
        if not self._enable_tray or not pystray or not Image:
            return
        if not self.is_running or self._tray_stop_event.is_set():
            return

        def run_tray():
            img = get_icon_image(64)
            if not img:
                img = Image.new('RGBA', (64, 64), (4, 8, 18, 255))
                from PIL import ImageDraw
                draw = ImageDraw.Draw(img)
                draw.ellipse([4, 4, 60, 60], outline=(0, 240, 255, 255), width=3)
                draw.ellipse([16, 16, 48, 48], fill=(10, 22, 40, 255), outline=(138, 43, 226, 255), width=2)
                draw.ellipse([26, 26, 38, 38], fill=(0, 255, 157, 255))

            def _show_gui():
                if self.gui_state and hasattr(self.gui_state, "request_show_window"):
                    self.gui_state.request_show_window()

            def _install():
                if self.gui_state and hasattr(self.gui_state, "request_install"):
                    self.gui_state.request_install()
                elif show_install_dialog:
                    show_install_dialog()

            def _copy_endpoint_tray():
                scheme = "wss" if self._tls_active else "ws"
                uri = f"{scheme}://{self._get_local_ip()}:{self._get_effective_ws_port()}"
                if self._copy_to_host_clipboard(uri) and self.gui_state:
                    self.gui_state.add_log("INFO", f"Copied endpoint URI from System Tray: {uri}")

            def _copy_pin_tray():
                pin = str(self.pairing_pin or "").strip()
                if pin and self._copy_to_host_clipboard(pin) and self.gui_state:
                    self.gui_state.add_log("SECURITY", "6-digit pairing PIN copied from System Tray.")

            def _toggle_view_only():
                self.view_only_mode = not self.view_only_mode
                if self.gui_state:
                    self.gui_state.view_only_mode = self.view_only_mode
                    state_txt = "ENABLED (Remote Input Locked)" if self.view_only_mode else "DISABLED (Remote Input Allowed)"
                    self.gui_state.add_log("SECURITY", f"View-Only Mode from System Tray: {state_txt}")
                try:
                    cfg = load_config() if load_config else {}
                    cfg["view_only_mode"] = self.view_only_mode
                    if save_config:
                        save_config(cfg)
                except Exception:
                    pass
                self._update_tray_tooltip()

            def _toggle_pause():
                self.is_paused = not self.is_paused
                if self.gui_state:
                    self.gui_state.is_paused = self.is_paused
                    status = "PAUSED" if self.is_paused else "RESUMED"
                    self.gui_state.add_log("WARN" if self.is_paused else "INFO", f"Daemon {status} from System Tray.")
                try:
                    cfg = load_config() if load_config else {}
                    cfg["paused"] = self.is_paused
                    if save_config:
                        save_config(cfg)
                except Exception:
                    pass
                self._wake_stream()
                self._update_tray_tooltip()

            def _toggle_autostart_tray():
                curr = bool(get_windows_autostart_enabled()) if callable(get_windows_autostart_enabled) else False
                nxt = not curr
                if callable(set_windows_autostart):
                    set_windows_autostart(nxt)
                if self.gui_state:
                    self.gui_state.autostart_on_boot = nxt
                    self.gui_state.save_policy_config()
                    self.gui_state.add_log("SYSTEM", f"Run on Windows Startup {'ENABLED' if nxt else 'DISABLED'} via System Tray.")

            def _add_desktop_shortcut():
                if create_desktop_shortcut:
                    _, msg1 = create_desktop_shortcut()
                    if create_start_menu_shortcut:
                        create_start_menu_shortcut()
                    if self.gui_state:
                        self.gui_state.add_log("SUCCESS", f"Desktop shortcut created: {msg1}")

            def _uninstall():
                if self.gui_state and hasattr(self.gui_state, "request_uninstall"):
                    self.gui_state.request_uninstall()
                elif show_uninstall_dialog:
                    show_uninstall_dialog(on_exit=self.stop)
                elif perform_full_uninstall:
                    perform_full_uninstall(interactive=False, on_complete=self.stop)

            def _exit_agent():
                if self.gui_state and hasattr(self.gui_state, "request_full_exit"):
                    self.gui_state.request_full_exit()
                self.stop()

            menu = pystray.Menu(
                pystray.MenuItem("Open Control Center", _show_gui, default=True),
                pystray.MenuItem("Install / Customize PC Features...", _install),
                pystray.Menu.SEPARATOR,
                pystray.MenuItem(f"AI NetController v{AGENT_DISCOVERY_VERSION}", lambda: None, enabled=False),
                pystray.MenuItem(lambda text: f"Active Clients: {len(self.authenticated_clients)}", lambda: None, enabled=False),
                pystray.MenuItem(lambda text: f"Endpoint: {self._get_local_ip()}:{self._get_effective_ws_port()}", lambda: None, enabled=False),
                pystray.MenuItem("Copy LAN Endpoint", _copy_endpoint_tray),
                pystray.MenuItem("Copy 6-Digit PIN", _copy_pin_tray),
                pystray.Menu.SEPARATOR,
                pystray.MenuItem(lambda text: "Resume Daemon" if self.is_paused else "Pause Daemon", _toggle_pause),
                pystray.MenuItem(lambda text: "Allow Remote Input" if self.view_only_mode else "Lock Input (View-Only)", _toggle_view_only),
                pystray.MenuItem(
                    lambda text: "Disable Run on Windows Startup"
                    if (callable(get_windows_autostart_enabled) and get_windows_autostart_enabled())
                    else "Enable Run on Windows Startup",
                    _toggle_autostart_tray,
                ),
                pystray.MenuItem("Panic: Disconnect All", lambda: self.kill_all_tasks()),
                pystray.Menu.SEPARATOR,
                pystray.MenuItem("Add Desktop Shortcut", _add_desktop_shortcut),
                pystray.MenuItem("Uninstall AI NetController...", _uninstall),
                pystray.Menu.SEPARATOR,
                pystray.MenuItem("Exit & Shut Down", _exit_agent)
            )
            with self._tray_lock:
                if not self.is_running or self._tray_stop_event.is_set():
                    return
                initial_title = self._build_tray_tooltip()
                self._last_tray_title = initial_title
                icon = pystray.Icon(
                    "AI_NetController_Agent",
                    img,
                    initial_title,
                    menu
                )
                self.tray_icon = icon
            try:
                if hasattr(icon, "notify"):
                    icon.notify(
                        "AI NetController Host Agent is active and listening for remote connections.",
                        "AI NetController"
                    )
            except Exception:
                pass
            if not self.is_running or self._tray_stop_event.is_set():
                try:
                    icon.stop()
                except Exception:
                    pass
                return

            icon.run()

        tray_thread = threading.Thread(target=run_tray, daemon=True, name="TrayThread")
        with self._tray_lock:
            if not self.is_running or self._tray_stop_event.is_set():
                return
            self._tray_thread = tray_thread
        tray_thread.start()

    def _record_client_button_state(self, ws: WebSocketServerProtocol, btn_name: str, down: bool) -> None:
        """Thread-safely tracks per-client pressed mouse buttons for disconnect/panic cleanup."""
        with self._pressed_buttons_lock:
            if down:
                self._client_pressed_buttons.setdefault(ws, set()).add(btn_name)
            else:
                held = self._client_pressed_buttons.get(ws)
                if held is not None:
                    held.discard(btn_name)
                    if not held:
                        self._client_pressed_buttons.pop(ws, None)

    def _release_held_mouse_buttons_sync(self, buttons: Set[str]) -> None:
        """Releases any stuck mouse buttons on the host OS without raising."""
        if not buttons or pyautogui is None:
            return
        use_w32 = _should_use_win32_sendinput()
        for btn in list(buttons):
            try:
                if use_w32 and _win32_mouse_button_current(button=btn, down=False):
                    continue
                pyautogui.mouseUp(button=btn, _pause=False)
            except Exception:
                pass

    def _drain_and_release_buttons_sync(self, ws: Optional[WebSocketServerProtocol] = None) -> None:
        """Atomically pops held buttons under lock and releases them on the host OS."""
        buttons_to_release: Set[str] = set()
        with self._pressed_buttons_lock:
            if ws is None:
                for btns in self._client_pressed_buttons.values():
                    buttons_to_release.update(btns)
                self._client_pressed_buttons.clear()
            else:
                btns = self._client_pressed_buttons.pop(ws, None)
                if btns:
                    buttons_to_release.update(btns)
        if buttons_to_release:
            self._release_held_mouse_buttons_sync(buttons_to_release)

    def _release_client_held_buttons(self, ws: Optional[WebSocketServerProtocol] = None) -> None:
        """Releases mouse buttons held by a disconnected client FIFO after queued input tasks."""
        exec_obj = self._input_executor
        if exec_obj is not None and self.is_running:
            try:
                exec_obj.submit(self._drain_and_release_buttons_sync, ws)
                return
            except RuntimeError:
                pass
        self._drain_and_release_buttons_sync(ws)

    def kill_all_tasks(self):
        """Emergency Panic Switch: Terminates all active child processes, approvals, vaults, and sockets."""
        logger.warning("PANIC TRIGGERED: Aborting all active tasks, approvals, and client sessions.")

        def _panic_abort_async():
            for _, entry in list(self.pending_approvals.items()):
                fut = entry.get("future") if isinstance(entry, dict) else entry
                if fut and not fut.done():
                    fut.set_result(False)
            self.pending_approvals.clear()

            for ws in list(self.clients):
                self._schedule_ws_close_safe(ws, code=1008, reason="Emergency panic disconnect")
            for task in list(self._client_sender_tasks.values()):
                if task is not None and not task.done():
                    try:
                        task.cancel()
                    except Exception:
                        pass
            self._client_sender_tasks.clear()
            self._client_mailboxes.clear()
            self._client_mailbox_events.clear()
            self._client_ack_events.clear()
            self._client_stall_since.clear()
            self._ws_crypto_locks.clear()
            self.authenticated_clients.clear()
            self._clients_need_keyframe.clear()
            self._clients_explicit_sync.clear()
            self._client_auth_ts.clear()
            self._client_frame_inflight.clear()
            self._client_frame_timeouts.clear()
            self._client_ack_capable.clear()
            self._client_unacked_frames.clear()
            self._client_last_frame_sent_ts.clear()
            self._client_credit_waiting.clear()
            self._stream_paused_clients.clear()
            if self.abr_manager is not None:
                for cid in list(getattr(self.abr_manager, "_profiles", {}).keys()):
                    self.abr_manager.remove_client(cid)
            self._client_replay.clear()
            self._client_secrets.clear()
            self._latest_abs_move = None
            self._release_client_held_buttons(None)
            self._cancel_post_auth_wake_handles()
            for v in self._client_vaults.values():
                try:
                    v.close()
                except Exception:
                    pass
            self._client_vaults.clear()
            for pending in self._pending_pairings.values():
                if scrub_memory is not None and isinstance(pending[0], bytearray):
                    scrub_memory(pending[0])
            self._pending_pairings.clear()
            if self.file_writer:
                try:
                    self.file_writer.abort_all()
                except Exception:
                    pass
            if self.gui_state is not None:
                with self.gui_state.lock:
                    self.gui_state.connected_clients.clear()
                self.gui_state.add_log("ALERT", "Emergency PANIC triggered: disconnected all sessions & terminated subprocesses.")
            self._update_tray_tooltip()

        if self.loop and self.loop.is_running() and threading.get_ident() != self._loop_thread_id:
            self.loop.call_soon_threadsafe(_panic_abort_async)
        else:
            _panic_abort_async()

        if platform.system() == "Windows":
            JOB_SUPERVISOR.reset()

    def _is_client_input_allowed(self, ws: WebSocketServerProtocol) -> bool:
        """Checks global view-only policy and per-client inputAllowed lock."""
        self._refresh_runtime_policies()
        if self.view_only_mode:
            return False
        if self.gui_state is not None:
            peer = getattr(ws, "remote_address", None)
            p_ip = peer[0] if peer else ""
            p_port = str(peer[1]) if peer and len(peer) > 1 else ""
            cid = f"{p_ip}:{p_port}"
            with self.gui_state.lock:
                client_entry = next(
                    (c for c in self.gui_state.connected_clients if c.get("id") == cid),
                    None,
                )
                if client_entry is None and not p_port:
                    client_entry = next(
                        (c for c in self.gui_state.connected_clients if c.get("ip") == p_ip),
                        None,
                    )
                if client_entry and not client_entry.get("inputAllowed", True):
                    return False
        return True

    def _cleanup_client_stream_state(self, ws: WebSocketServerProtocol) -> None:
        """Releases per-client sender tasks, mailboxes, locks, and ABR state cleanly."""
        sender_task = self._client_sender_tasks.pop(ws, None)
        if sender_task is not None and not sender_task.done():
            try:
                cur_task = asyncio.current_task()
            except RuntimeError:
                cur_task = None
            if sender_task is not cur_task:
                sender_task.cancel()
        self._client_mailboxes.pop(ws, None)
        ev = self._client_mailbox_events.pop(ws, None)
        if ev is not None:
            ev.set()
        ack_ev = self._client_ack_events.pop(ws, None)
        if ack_ev is not None:
            ack_ev.set()
        self._client_stall_since.pop(ws, None)
        self._ws_crypto_locks.pop(ws, None)
        self._ws_write_locks.pop(ws, None)
        self._clients_need_keyframe.discard(ws)
        self._clients_explicit_sync.discard(ws)
        self._client_auth_ts.pop(ws, None)
        self._client_frame_inflight.discard(ws)
        self._client_frame_timeouts.pop(ws, None)
        self._client_ack_capable.discard(ws)
        self._client_unacked_frames.pop(ws, None)
        self._client_last_frame_sent_ts.pop(ws, None)
        self._client_credit_waiting.discard(ws)
        self._stream_paused_clients.discard(ws)
        self._client_caps.pop(ws, None)
        if self.abr_manager is not None:
            self.abr_manager.remove_client(ws)

    def _register_authenticated_client(self, ws: WebSocketServerProtocol, client_ip: str, resolved_client_id: str, label: str) -> None:
        self.authenticated_clients.add(ws)
        self._clients_need_keyframe.add(ws)
        self._client_auth_ts[ws] = time.monotonic()
        self.active_nonces.pop(ws, None)
        if self.abr_manager is not None:
            self.abr_manager.register_client(ws)
        if SlidingWindowReplayProtector is not None:
            self._client_replay[ws] = SlidingWindowReplayProtector(128)
        if self.chaos_shield:
            self.chaos_shield.transition_state(resolved_client_id, ConnectionState.AUTHENTICATED_STREAMING)
        if self.gui_state is not None:
            with self.gui_state.lock:
                if not any(c.get("id") == resolved_client_id for c in self.gui_state.connected_clients):
                    self.gui_state.connected_clients.append({
                        "id": resolved_client_id,
                        "ip": client_ip,
                        "mac": "N/A",
                        "device": label,
                        "connectedAt": time.strftime("%H:%M:%S"),
                        "latencyMs": 1,
                        "isTrusted": True,
                        "inputAllowed": True,
                    })
        self._update_tray_tooltip()

    # =================================================================
    # CLIENT CONNECTION LIFECYCLE
    # =================================================================
    async def handle_connection(self, ws: WebSocketServerProtocol, path: str = ""):
        """Manages lifecycle of connected Mobile or Web clients with zero-trust gates."""
        self._refresh_runtime_policies()
        client_ip = ws.remote_address[0] if ws.remote_address else "unknown"
        client_port = ws.remote_address[1] if ws.remote_address and len(ws.remote_address) > 1 else id(ws)
        client_id = f"{client_ip}:{client_port}"

        req_headers = getattr(ws, "request_headers", None)
        if req_headers is None and getattr(ws, "request", None) is not None:
            req_headers = getattr(ws.request, "headers", None)
        origin = req_headers.get("Origin") if req_headers else None
        if origin:
            origin_low = origin.strip().lower()
            if origin_low not in self.allowed_origins and not self._is_origin_allowed(origin):
                logger.warning("Rejected untrusted WebSocket Origin '%s' from %s", origin, client_id)
                await ws.close(code=1008, reason="WebSocket Origin not permitted")
                return

        if self.is_paused:
            await ws.close(code=1013, reason="Daemon is paused by host operator")
            return
        if self._is_client_blacklisted(client_ip):
            logger.warning("Rejected connection from blacklisted IP: %s", client_ip)
            await ws.close(code=1008, reason="IP address is blacklisted")
            return
        if self.subnet_geofence_only and not is_local_or_private_ip(client_ip):
            logger.warning("Rejected non-local IP %s by Subnet Geofencing.", client_ip)
            await ws.close(code=1008, reason="Subnet geofence policy violation")
            return
        if len(self.clients) >= MAX_CONCURRENT_CLIENTS:
            logger.warning("Rejected connection from %s: max concurrent clients (%d) reached.", client_id, MAX_CONCURRENT_CLIENTS)
            await ws.close(code=1013, reason="Server busy: max concurrent clients reached")
            return
        per_ip_count = sum(
            1 for existing_ws in self.clients
            if (getattr(existing_ws, "remote_address", None) or (None,))[0] == client_ip
        )
        if per_ip_count >= MAX_CONNECTIONS_PER_IP:
            logger.warning("Rejected connection from %s: per-IP limit (%d) reached.", client_id, MAX_CONNECTIONS_PER_IP)
            await ws.close(code=1013, reason="Too many connections from this IP")
            return

        try:
            self.clients.add(ws)
            self._ws_write_locks[ws] = asyncio.Lock()
            self._ws_crypto_locks[ws] = asyncio.Lock()
            ws_tr = getattr(ws, "transport", None)
            ws_sock = ws_tr.get_extra_info("socket") if ws_tr is not None and hasattr(ws_tr, "get_extra_info") else None
            self._configure_accepted_socket(ws_sock)
            logger.info("Client connected from %s", client_id)

            if self.chaos_shield:
                self.chaos_shield.register_client(client_id, lambda: self._track_task(ws.close(code=1008)))
                self.chaos_shield.transition_state(client_id, ConnectionState.AUTH_PENDING)

            nonce = secrets.token_bytes(16)
            self.active_nonces[ws] = (nonce, time.time())
            await self._ws_send(ws, pack_packet(OP_AUTH, nonce, seq=0))

            async for message in ws:
                self._refresh_runtime_policies_throttled(0.25)
                if self.is_paused:
                    await self._send_error(ws, "Daemon paused by host operator")
                    await ws.close(code=1013, reason="Daemon is paused by host operator")
                    break
                if self._is_client_blacklisted(client_ip):
                    await self._send_error(ws, "IP address is blacklisted")
                    await ws.close(code=1008, reason="IP address is blacklisted")
                    break

                if not isinstance(message, bytes):
                    active_vault = self._client_vaults.get(ws)
                    if active_vault is not None and active_vault.is_established:
                        await self._send_error(ws, "Encrypted AEAD transport (flag 0x02) required after vault handshake")
                        continue
                    max_text_chars = 2_097_152 if ws in self.authenticated_clients else 65_536
                    if isinstance(message, str) and len(message) > max_text_chars:
                        await self._send_error(ws, "JSON control frame exceeds maximum allowed size")
                        continue
                    try:
                        text_data = json.loads(message)
                        if not isinstance(text_data, dict):
                            await self._send_error(ws, "JSON control frames must be JSON objects")
                            continue
                        action = str(text_data.get("action") or text_data.get("event") or "").upper()
                        if action == "PING":
                            await self._ws_send(ws, json.dumps({
                                "event": "PONG",
                                "action": "PONG",
                                "timestamp": time.time(),
                                "seq": text_data.get("seq", 0)
                            }))
                            continue
                        elif action == "PAIR_INIT":
                            now_ts = time.time()
                            recent_inits = [
                                t for t in self._pair_init_attempts.get(client_ip, [])
                                if (now_ts - t) < 60.0
                            ]
                            if len(recent_inits) >= 15:
                                await self._ws_send(ws, json.dumps({
                                    "event": "ERROR",
                                    "error": "Too many PAIR_INIT requests; retry shortly",
                                    "code": 429,
                                }))
                                continue
                            recent_inits.append(now_ts)
                            self._pair_init_attempts[client_ip] = recent_inits
                            if len(self._pair_init_attempts) > 1024:
                                self._pair_init_attempts.pop(next(iter(self._pair_init_attempts)), None)
                            _x25519_gen = fast_x25519_generate_keypair or (FallbackCurve25519.generate_keypair if FallbackCurve25519 else None)
                            _x25519_dh = fast_x25519_shared_secret or (FallbackCurve25519.compute_shared_secret if FallbackCurve25519 else None)
                            _aead_dec = fast_chacha20_decrypt or (FallbackChaCha20Poly1305.decrypt if FallbackChaCha20Poly1305 else None)
                            if _x25519_gen is None or _x25519_dh is None or _aead_dec is None or hkdf_extract_and_expand is None:
                                await self._ws_send(ws, json.dumps({
                                    "event": "ERROR",
                                    "error": "Ephemeral encrypted pairing crypto unavailable",
                                    "code": 500,
                                }))
                                continue
                            now_ts = time.time()
                            if self._is_pin_locked_out(client_ip, now_ts):
                                await self._ws_send(ws, json.dumps({
                                    "event": "ERROR",
                                    "error": "Pairing PIN temporarily locked out due to failed attempts",
                                    "code": 429,
                                }))
                                await ws.close(code=1008, reason="Pairing locked out")
                                break
                            try:
                                cli_pub = base64.b64decode(str(text_data.get("client_pub") or ""), validate=True)
                                cli_n1 = base64.b64decode(str(text_data.get("client_nonce") or ""), validate=True)
                            except Exception:
                                cli_pub, cli_n1 = b"", b""
                            if len(cli_pub) != 32 or len(cli_n1) != 16:
                                await self._ws_send(ws, json.dumps({
                                    "event": "ERROR",
                                    "error": "Invalid PAIR_INIT key or nonce",
                                    "code": 400,
                                }))
                                continue
                            old_pending = self._pending_pairings.pop(ws, None)
                            if old_pending is not None and scrub_memory is not None and isinstance(old_pending[0], bytearray):
                                scrub_memory(old_pending[0])
                            srv_priv_raw, srv_pub = _x25519_gen()
                            srv_priv = bytearray(srv_priv_raw)
                            try:
                                srv_n2 = secrets.token_bytes(16)
                                shared = bytearray(
                                    _x25519_dh(bytes(srv_priv), cli_pub)
                                )
                                try:
                                    if bytes(shared) == (b"\x00" * 32):
                                        await self._ws_send(ws, json.dumps({
                                            "event": "ERROR",
                                            "error": "Invalid Curve25519 peer public key",
                                            "code": 400,
                                        }))
                                        continue
                                    pair_key = bytearray(
                                        hkdf_extract_and_expand(
                                            salt=cli_n1 + srv_n2,
                                            ikm=bytes(shared),
                                            info=b"CST_PAIR_WRAP_V1",
                                            length=32,
                                        )
                                    )
                                finally:
                                    if scrub_memory is not None:
                                        scrub_memory(shared)
                            finally:
                                if scrub_memory is not None:
                                    scrub_memory(srv_priv)
                            aad = b"CST_PAIR_V1" + cli_pub + srv_pub + cli_n1 + srv_n2
                            self._pending_pairings[ws] = (pair_key, aad, cli_n1, srv_n2, now_ts)
                            await self._ws_send(ws, json.dumps({
                                "event": "PAIR_CHALLENGE",
                                "host_pub": base64.b64encode(srv_pub).decode("ascii"),
                                "host_nonce": base64.b64encode(srv_n2).decode("ascii"),
                                "protocol": "CST-PAIR-X25519-V1",
                            }))
                            continue
                        elif action == "PAIR_FINISH":
                            pending = self._pending_pairings.pop(ws, None)
                            _aead_dec = fast_chacha20_decrypt or (FallbackChaCha20Poly1305.decrypt if FallbackChaCha20Poly1305 else None)
                            _aead_enc = fast_chacha20_encrypt or (FallbackChaCha20Poly1305.encrypt if FallbackChaCha20Poly1305 else None)
                            if pending is None or _aead_dec is None or _aead_enc is None:
                                await self._ws_send(ws, json.dumps({
                                    "event": "ERROR",
                                    "error": "No active PAIR_INIT challenge",
                                    "code": 400,
                                }))
                                continue
                            pair_key, aad, _cli_n1, _srv_n2, issued_ts = pending
                            try:
                                now_ts = time.time()
                                if now_ts - issued_ts > MAX_NONCE_AGE_SECONDS:
                                    await self._ws_send(ws, json.dumps({
                                        "event": "ERROR",
                                        "error": "Pairing challenge expired",
                                        "code": 401,
                                    }))
                                    await ws.close(code=1008, reason="Pairing expired")
                                    break
                                if self._is_pin_locked_out(client_ip, now_ts):
                                    self._record_auth_failure(client_ip, client_id)
                                    await self._ws_send(ws, json.dumps({
                                        "event": "ERROR",
                                        "error": "Invalid authentication token or expired PIN",
                                        "code": 401,
                                    }))
                                    await ws.close(code=1008, reason="Pairing locked out")
                                    break
                                try:
                                    raw_ct = base64.b64decode(str(text_data.get("ciphertext") or ""), validate=True)
                                except Exception:
                                    raw_ct = b""
                                if len(raw_ct) < 28 or raw_ct[:12] != (b"\x00" * 12):
                                    self._record_auth_failure(client_ip, client_id)
                                    await self._ws_send(ws, json.dumps({
                                        "event": "ERROR",
                                        "error": "Encrypted pairing verification failed",
                                        "code": 401,
                                    }))
                                    await ws.close(code=1008, reason="Authentication failed")
                                    break
                                try:
                                    pt = _aead_dec(
                                        bytes(pair_key), raw_ct[:12], raw_ct[12:], aad
                                    )
                                    if pt is None:
                                        raise ValueError("AEAD tag verification failed")
                                    inner = json.loads(pt.decode("utf-8"))
                                    if not isinstance(inner, dict):
                                        raise ValueError("PAIR_FINISH inner payload must be a JSON object")
                                except Exception:
                                    self._record_pin_failure(client_ip, now_ts)
                                    self._record_auth_failure(client_ip, client_id)
                                    await self._ws_send(ws, json.dumps({
                                        "event": "ERROR",
                                        "error": "Encrypted pairing verification failed",
                                        "code": 401,
                                    }))
                                    await ws.close(code=1008, reason="Authentication failed")
                                    break
                                candidate_pin = str(
                                    inner.get("pin") or inner.get("pair_pin") or ""
                                ).strip().encode("utf-8", errors="replace")
                                if self._is_valid_pairing_pin(candidate_pin):
                                    self._reset_pin_failures(client_ip)
                                    label = str(inner.get("device") or text_data.get("device") or f"Mobile Peer ({client_ip})")[:128]
                                    tok_bytes = str(self.pairing_token).strip().encode("utf-8")
                                    self._client_secrets[ws] = tok_bytes
                                    self._register_authenticated_client(ws, client_ip, client_id, label)
                                    if self.gui_state is not None:
                                        self.gui_state.add_log("SECURITY", f"Client {client_id} paired via encrypted X25519 PAIR_FINISH.")
                                    result_obj = {
                                        "event": "AUTHENTICATED",
                                        "status": "OK",
                                        "protocol": "AI-NET/3.0-SECURE",
                                        "app_version": AGENT_DISCOVERY_VERSION,
                                        "protocol_version": APP_PROTOCOL_VERSION,
                                        "min_protocol_version": MIN_COMPATIBLE_PROTOCOL_VERSION,
                                        "min_compatible_client": MIN_COMPATIBLE_CLIENT_VERSION,
                                        "capabilities": self._get_advertised_capabilities(),
                                        "pairingToken": self.pairing_token,
                                        "hostname": self._hostname,
                                        "os": platform.system(),
                                        "tlsFingerprint": self.tls_fingerprint,
                                        "timestamp": time.time(),
                                    }
                                    resp_nonce = struct.pack(">IQ", 0, 1)
                                    enc_res = resp_nonce + _aead_enc(
                                        bytes(pair_key),
                                        resp_nonce,
                                        json.dumps(result_obj).encode("utf-8"),
                                        aad,
                                    )
                                    await self._ws_send(ws, json.dumps({
                                        "event": "PAIR_RESULT",
                                        "status": "OK",
                                        "protocol": "CST-PAIR-X25519-V1",
                                        "ciphertext": base64.b64encode(enc_res).decode("ascii"),
                                    }))
                                    logger.info("Client %s authenticated via encrypted PAIR_FINISH.", client_id)
                                else:
                                    self._record_pin_failure(client_ip, now_ts)
                                    self._record_auth_failure(client_ip, client_id)
                                    await self._ws_send(ws, json.dumps({
                                        "event": "ERROR",
                                        "error": "Invalid authentication token or expired PIN",
                                        "code": 401,
                                    }))
                                    await ws.close(code=1008, reason="Authentication failed")
                                    break
                            finally:
                                if scrub_memory is not None and isinstance(pair_key, bytearray):
                                    scrub_memory(pair_key)
                            continue
                        elif action in ("AUTHENTICATE", "PAIR", "AUTH"):
                            if ws in self.authenticated_clients:
                                await self._ws_send(ws, json.dumps({
                                    "event": "AUTHENTICATED",
                                    "status": "OK",
                                    "protocol": "AI-NET/3.0-SECURE",
                                    "timestamp": time.time(),
                                }))
                                continue

                            candidate_raw = str(
                                text_data.get("token")
                                or text_data.get("pin")
                                or text_data.get("pair_pin")
                                or text_data.get("pair_token")
                                or text_data.get("secret")
                                or ""
                            ).strip()
                            candidate_token = candidate_raw.encode("utf-8", errors="replace")
                            candidate_hmac = str(text_data.get("hmac") or "").strip().lower()

                            now_ts = time.time()
                            valid_tokens = self._get_valid_secrets()
                            matched_token = None
                            if candidate_hmac:
                                nonce_info = self.active_nonces.get(ws)
                                if nonce_info and (now_ts - nonce_info[1]) <= MAX_NONCE_AGE_SECONDS:
                                    n_bytes = nonce_info[0]
                                    matched_token = next(
                                        (
                                            vt for vt in valid_tokens
                                            if hmac.compare_digest(
                                                candidate_hmac,
                                                hmac.new(vt, n_bytes, hashlib.sha256).hexdigest(),
                                            )
                                        ),
                                        None,
                                    )
                                    if matched_token is not None:
                                        self.active_nonces.pop(ws, None)
                            elif not self.require_hmac_auth:
                                matched_token = next(
                                    (vt for vt in valid_tokens if candidate_token and hmac.compare_digest(candidate_token, vt)),
                                    None,
                                )
                            token_ok = matched_token is not None

                            # Allow legacy cleartext 6-digit PAIR only when strict/AEAD policies are not enforcing PAIR_INIT
                            pin_ok = False
                            if action == "PAIR" and not token_ok:
                                if self._aead_required():
                                    await self._ws_send(ws, json.dumps({
                                        "event": "ERROR",
                                        "error": "Encrypted PAIR_INIT / PAIR_FINISH handshake required by host security policy",
                                        "code": 403,
                                    }))
                                    continue
                                if self._is_pin_locked_out(client_ip, now_ts):
                                    pin_ok = False
                                else:
                                    pin_ok = self._is_valid_pairing_pin(candidate_token)
                                    if pin_ok:
                                        self._reset_pin_failures(client_ip)
                                    else:
                                        self._record_pin_failure(client_ip, now_ts)

                            if token_ok or pin_ok:
                                label = str(text_data.get("device") or f"Remote Client ({client_ip})")[:128]
                                self._client_secrets[ws] = matched_token if matched_token is not None else str(self.pairing_token).strip().encode("utf-8")
                                self._register_authenticated_client(ws, client_ip, client_id, label)
                                if self.gui_state is not None:
                                    self.gui_state.add_log("SECURITY", f"Client {client_id} authenticated via JSON {action}.")
                                auth_ack = {
                                    "event": "AUTHENTICATED",
                                    "status": "OK",
                                    "protocol": "AI-NET/3.0-SECURE",
                                    "app_version": AGENT_DISCOVERY_VERSION,
                                    "protocol_version": APP_PROTOCOL_VERSION,
                                    "min_protocol_version": MIN_COMPATIBLE_PROTOCOL_VERSION,
                                    "min_compatible_client": MIN_COMPATIBLE_CLIENT_VERSION,
                                    "capabilities": self._get_advertised_capabilities(),
                                    "timestamp": time.time(),
                                }
                                # Provision long-lived pairingToken only during explicit initial PAIR exchange
                                if action == "PAIR" and pin_ok:
                                    auth_ack["pairingToken"] = self.pairing_token
                                await self._ws_send(ws, json.dumps(auth_ack))
                                logger.info("Client %s authenticated via JSON %s handshake.", client_id, action)
                            else:
                                logger.warning("JSON Authentication failed from %s", client_id)
                                self._record_auth_failure(client_ip, client_id)
                                await self._ws_send(ws, json.dumps({
                                    "event": "ERROR",
                                    "error": "Invalid authentication token or expired PIN",
                                    "code": 401
                                }))
                                await ws.close(code=1008, reason="Authentication failed")
                                break
                            continue
                        elif ws in self.authenticated_clients:
                            if self._aead_required():
                                await self._send_error(ws, "ChaCha20-Poly1305 ECDH vault handshake required by host security policy")
                                continue
                            if action == "EXECUTE_PROMPT":
                                cmd_str = str(text_data.get("prompt") or text_data.get("command") or "").strip()
                                cmd_id = str(text_data.get("command_id") or f"cmd-{int(time.time() * 1000)}")
                                if len(cmd_str.encode("utf-8", errors="replace")) > 8192:
                                    await self._ws_send(ws, json.dumps({
                                        "event": "ERROR",
                                        "error": "Command exceeds 8192 byte safety limit",
                                        "code": 413,
                                    }))
                                    continue
                                if cmd_str:
                                    self._track_task(self._process_json_shell_command(ws, cmd_str, cmd_id))
                                continue
                            elif action == "APPROVAL_RESPONSE":
                                await self._process_hitl_response(message.encode("utf-8"), ws)
                                continue
                            elif action in ("PANIC_KILL_ALL", "PANIC"):
                                if not self._is_client_input_allowed(ws):
                                    await self._send_error(ws, "Panic kill blocked while View-Only Mode or input lock is active")
                                    continue
                                await self._ws_send(ws, json.dumps({
                                    "event": "PANIC_ACK",
                                    "status": "terminated",
                                    "timestamp": time.time()
                                }))
                                self.kill_all_tasks()
                                continue
                            elif action == "DISCONNECT_CLIENT":
                                if not self._is_client_input_allowed(ws):
                                    await self._send_error(ws, "Disconnect action blocked while View-Only Mode or input lock is active")
                                    continue
                                target_cid = str(text_data.get("clientId") or text_data.get("ip") or "").strip()
                                if target_cid:
                                    self.force_disconnect_client(target_cid)
                                await self._ws_send(ws, json.dumps({
                                    "event": "DISCONNECT_ACK",
                                    "clientId": target_cid,
                                    "timestamp": time.time()
                                }))
                                continue
                            elif action in ("INPUT_EVENT", "PC_CONTROL"):
                                await self._process_virtual_input(message.encode('utf-8'), ws)
                                continue
                            elif action == "CLIPBOARD_SYNC":
                                clip_text = str(text_data.get("text") or "").encode('utf-8')
                                await self._process_clipboard(ws, clip_text)
                                continue
                    except Exception:
                        pass

                    await self._send_error(ws, "Binary protocol framing required (12-byte header)")
                    continue

                # Pass through Chaos Fuzzer Shield (state validation + keyframe sync + optional fault simulation)
                if self.chaos_shield:
                    pre_vault = self._client_vaults.get(ws)
                    allow_pre_decrypt_sync = not (pre_vault is not None and pre_vault.is_established)
                    filtered = await self.chaos_shield.filter_incoming_packet(
                        client_id,
                        message,
                        on_keyframe_request=(
                            (lambda _cid, _ws=ws: self._trigger_keyframe_resync(_ws))
                            if allow_pre_decrypt_sync
                            else None
                        ),
                    )
                    if filtered is None:
                        continue
                    message = filtered

                if len(message) < HEADER_SIZE:
                    continue

                parsed = parse_header(message)
                if not parsed:
                    continue

                opcode, flags, seq, length = parsed

                if length > MAX_PAYLOAD_SIZE or len(message) != HEADER_SIZE + length:
                    await self._send_error(ws, "Payload size exceeds limit or frame length mismatch")
                    continue

                payload = message[HEADER_SIZE:HEADER_SIZE + length]

                # Decrypt AEAD envelope if client established HostCryptoVault session (prevent downgrade)
                vault = self._client_vaults.get(ws)
                if vault is not None and vault.is_established:
                    if flags & 0x02:
                        aad = message[:HEADER_SIZE]
                        dec = vault.decrypt_frame(payload, aad=aad)
                        if dec is None:
                            await self._send_error(ws, "AEAD decryption or replay check failed")
                            continue
                        payload, _ = dec
                    else:
                        await self._send_error(ws, "Encrypted AEAD transport (flag 0x02) required after vault handshake")
                        continue

                # =====================================================
                # STRICT AUTHENTICATION FIREWALL
                # =====================================================
                if ws not in self.authenticated_clients:
                    if opcode == OP_AUTH:
                        await self._process_auth(ws, payload, client_id)
                    elif opcode == OP_PING:
                        await self._ws_send(ws, pack_packet(OP_PING, b'PONG', seq=seq))
                    else:
                        logger.warning("Unauthenticated attempt on opcode 0x%02X from %s. Dropping.", opcode, client_id)
                        await self._send_error(ws, "Authentication required. Complete OP_AUTH handshake first.")
                        await ws.close(code=1008, reason="Authentication failed")
                        break
                    continue

                if opcode not in (OP_PING, OP_AUTH, OP_ERR) and self._aead_required():
                    if vault is None or not vault.is_established:
                        await self._send_error(ws, "ChaCha20-Poly1305 ECDH vault handshake required by host security policy")
                        continue

                # Replay check on operational binary frames (seq >= 1, no duplicates)
                if opcode not in (OP_PING, OP_AUTH, OP_FRAME_SYNC):
                    replay_guard = self._client_replay.get(ws)
                    if replay_guard is not None and not replay_guard.validate_and_update(seq):
                        logger.warning("Replay or invalid zero sequence (%d) on opcode 0x%02X from %s", seq, opcode, client_id)
                        await self._send_error(ws, f"Invalid or replayed sequence number: {seq}")
                        continue

                # =====================================================
                # AUTHENTICATED OPCODES
                # =====================================================
                if opcode == OP_PING:
                    await self._send_encrypted_or_plain(ws, OP_PING, b'PONG', seq=seq)

                elif opcode == OP_AUTH:
                    vault = self._client_vaults.get(ws)
                    if vault is None and HostCryptoVault is not None and (
                        payload == b"INIT_ECDH_VAULT"
                        or (payload.startswith(b"INIT_ECDH_VAULT_M:") and len(payload) == 34)
                    ):
                        secrets_list = self._get_valid_secrets()
                        vault_psk = self._client_secrets.get(ws) or (secrets_list[0] if secrets_list else None)
                        if vault_psk:
                            vault = HostCryptoVault(vault_psk)
                            self._client_vaults[ws] = vault
                            chal = vault.create_handshake_challenge()
                            if len(payload) == 34:
                                client_chal = payload[18:]
                                host_mac = hmac.new(
                                    vault_psk,
                                    b"CST_HOST_CHAL_M:" + client_chal + chal,
                                    hashlib.sha256,
                                ).digest()
                                chal = chal + host_mac
                            await self._ws_send(ws, pack_packet(OP_AUTH, chal, seq=seq, flags=0x01))
                            continue
                    if vault is not None and not vault.is_established:
                        vault_ok = False
                        async with self._get_ws_write_lock(ws):
                            if len(payload) >= 80 and vault.complete_handshake(payload):
                                self._clients_need_keyframe.add(ws)
                                self._clients_explicit_sync.add(ws)
                                self._client_auth_ts[ws] = time.monotonic()
                                self.screen_pipeline.force_keyframe = True
                                await ws.send(pack_packet(OP_AUTH, b'OK_ECDH_VAULT', seq=seq, flags=0x01))
                                vault_ok = True
                        if vault_ok:
                            self._schedule_post_auth_keyframe_wake(delay_sec=0.04)
                            continue
                        self._record_auth_failure(client_ip, client_id)
                        vault.close()
                        self._client_vaults.pop(ws, None)
                        await self._send_error(ws, "ECDH vault handshake verification failed")
                        continue
                    await self._send_encrypted_or_plain(ws, OP_AUTH, b'OK_AUTHENTICATED', seq=seq)

                elif opcode == OP_SHELL:
                    self._track_task(self._process_shell_command(ws, payload, seq))

                elif opcode == OP_HITL:
                    await self._process_hitl_response(payload, ws)

                elif opcode == OP_CLIP:
                    await self._process_clipboard(ws, payload)

                elif opcode == OP_INPUT:
                    await self._process_virtual_input(payload, ws)

                elif opcode == OP_AUDIO:
                    if not self.audio_control_enabled:
                        await self._send_error(ws, "Remote audio and media control is disabled by host policy")
                    else:
                        await self._process_audio_control(payload, ws)

                elif opcode == OP_VIEWPORT_RESIZE:
                    await self._process_viewport_resize(payload, ws)

                elif opcode == OP_LLM_STREAM:
                    if not self.ollama_bridge_enabled:
                        await self._send_error(ws, "Local Ollama AI Bridge is disabled by host policy")
                    else:
                        self._track_task(self._process_ollama_query(ws, payload, seq))

                elif opcode == OP_FILE_TRANSFER:
                    if not self.file_transfer_enabled:
                        await self._send_error(ws, "Remote file transfer is disabled by host policy")
                    elif not self._is_client_input_allowed(ws):
                        await self._send_error(ws, "File upload blocked while View-Only Mode or input lock is active")
                    elif self.file_writer:
                        ack_packet = await self.file_writer.handle_packet_async(payload)
                        unpacked_ack = unpack_packet(ack_packet)
                        ack_payload = unpacked_ack[5] if unpacked_ack else ack_packet[HEADER_SIZE:]
                        await self._send_encrypted_or_plain(
                            ws, OP_FILE_TRANSFER, ack_payload
                        )
                    else:
                        await self._send_error(ws, "File transfer service inactive")

                elif opcode == OP_DISPLAY_ENUM:
                    await self._process_display_enum(ws, payload, seq)

                elif opcode == OP_FRAME_ACK:
                    await self._process_frame_ack(ws, payload)

                elif opcode == OP_AI_CONTROL:
                    self._track_task(self._process_ai_control(ws, payload, seq))

                elif opcode == OP_HELLO:
                    await self._process_hello(ws, payload, seq)

                elif opcode == OP_UPDATE_TRIGGER:
                    self._track_task(self._process_update_trigger(ws, payload, seq))

                elif opcode == OP_FRAME_SYNC:
                    self._trigger_keyframe_resync(ws)

                else:
                    await self._send_error(ws, f"Unknown opcode: 0x{opcode:02X}")

        except Exception as e:
            if websockets is not None and isinstance(e, websockets.exceptions.ConnectionClosed):
                pass
            else:
                logger.error("Error handling client %s: %s", client_ip, e)
        finally:
            if self.chaos_shield:
                await self.chaos_shield.cleanup_and_scrub(client_id)
            if self.gui_state is not None:
                with self.gui_state.lock:
                    self.gui_state.connected_clients = [
                        c for c in self.gui_state.connected_clients if c.get("id") != client_id
                    ]
            for aid, entry in list(self.pending_approvals.items()):
                if isinstance(entry, dict) and entry.get("ws") is ws:
                    fut = entry.get("future")
                    if fut and not fut.done():
                        try:
                            fut.set_result(False)
                        except Exception:
                            pass
                    self.pending_approvals.pop(aid, None)
            pending_pair = self._pending_pairings.pop(ws, None)
            if pending_pair is not None and scrub_memory is not None and isinstance(pending_pair[0], bytearray):
                scrub_memory(pending_pair[0])
            vault = self._client_vaults.pop(ws, None)
            if vault is not None:
                try:
                    vault.close()
                except Exception:
                    pass
            self._client_replay.pop(ws, None)
            self._client_secrets.pop(ws, None)
            self._client_outbound_seq.pop(ws, None)
            self._cleanup_client_stream_state(ws)
            self._release_client_held_buttons(ws)
            was_authenticated = ws in self.authenticated_clients
            self.clients.discard(ws)
            self.authenticated_clients.discard(ws)
            self.active_nonces.pop(ws, None)
            self._update_tray_tooltip()
            if self.file_writer:
                try:
                    self.file_writer.prune_stale_transfers()
                    if not self.authenticated_clients:
                        self.file_writer.abort_all()
                except Exception:
                    pass
            if was_authenticated and self.auto_lock_on_disconnect and not self.authenticated_clients and platform.system() == "Windows":
                try:
                    ctypes.windll.user32.LockWorkStation()
                except Exception:
                    pass
            logger.info("Client disconnected: %s", client_id)

    # =================================================================
    # AUTHENTICATION & HANDSHAKE
    # =================================================================
    async def _process_auth(self, ws: WebSocketServerProtocol, payload: bytes, client_id: Optional[str] = None):
        """
        Validates HMAC-SHA256 signature using constant-time comparison.
        Always resolves client identity before auth validation to prevent UnboundLocalError.
        """
        client_ip = ws.remote_address[0] if ws.remote_address else "unknown"
        client_port = ws.remote_address[1] if ws.remote_address and len(ws.remote_address) > 1 else id(ws)
        resolved_client_id = client_id or f"{client_ip}:{client_port}"

        nonce_info = self.active_nonces.pop(ws, None)
        if not nonce_info:
            await self._send_error(ws, "Handshake state invalid")
            await ws.close(code=1008)
            return

        nonce, timestamp = nonce_info
        if time.time() - timestamp > MAX_NONCE_AGE_SECONDS:
            await self._send_error(ws, "Authentication nonce expired")
            await ws.close(code=1008)
            return

        if len(payload) < 32:
            self._record_auth_failure(client_ip, resolved_client_id)
            await self._send_error(ws, "Auth payload too short (minimum 32 bytes)")
            await ws.close(code=1008)
            return

        client_hmac = payload[:32]
        valid_secrets = self._get_valid_secrets()
        matched_secret = next(
            (sec for sec in valid_secrets if hmac.compare_digest(client_hmac, hmac.new(sec, nonce, hashlib.sha256).digest())),
            None,
        )
        if matched_secret is not None:
            self._client_secrets[ws] = matched_secret
            self._register_authenticated_client(ws, client_ip, resolved_client_id, f"Binary Peer ({client_ip})")
            if self.gui_state is not None:
                self.gui_state.add_log("SECURITY", f"Client {resolved_client_id} authenticated via HMAC-SHA256.")
            await self._ws_send(ws, pack_packet(OP_AUTH, b'OK_AUTHENTICATED'))
            logger.info("Client %s authenticated successfully.", resolved_client_id)
        else:
            logger.warning("HMAC Authentication failed from %s", resolved_client_id)
            self._record_auth_failure(client_ip, resolved_client_id)
            await self._send_error(ws, "Invalid HMAC signature")
            await ws.close(code=1008, reason="Authentication failed")

    async def _process_frame_ack(self, ws: WebSocketServerProtocol, payload: bytes) -> None:
        """Processes OP_FRAME_ACK (0x0E) (4B, 12B v2, or JSON) decode acks + ABR telemetry."""
        ack_v2 = parse_frame_ack(payload) if parse_frame_ack is not None else None
        if ack_v2 is None:
            acked_seq: Optional[int] = None
            try:
                stripped = payload.lstrip()
                if len(payload) == 4 and not stripped.startswith(b'{'):
                    acked_seq = struct.unpack("!I", payload)[0]
                elif stripped.startswith(b'{'):
                    data = json.loads(stripped.decode("utf-8"))
                    if isinstance(data, dict) and "ack_seq" in data:
                        raw_val = data.get("ack_seq")
                        if raw_val is not None and not isinstance(raw_val, bool):
                            f_val = float(raw_val)
                            if math.isfinite(f_val) and f_val >= 0:
                                acked_seq = int(round(f_val))
            except Exception:
                acked_seq = None
            if acked_seq is None:
                return
        else:
            acked_seq = ack_v2.ack_seq

        self._client_ack_capable.add(ws)
        prev_unacked = self._client_unacked_frames.get(ws, 0)
        self._client_unacked_frames[ws] = max(0, prev_unacked - 1)
        self._client_stall_since.pop(ws, None)
        was_waiting = ws in self._client_credit_waiting
        self._client_credit_waiting.discard(ws)

        should_wake = False
        if self.abr_manager is not None and ack_v2 is not None:
            ctrl = self.abr_manager.get_controller(ws)
            should_wake = bool(ctrl.on_frame_ack(ack_v2))

        ack_ev = self._client_ack_events.get(ws)
        if ack_ev is not None:
            ack_ev.set()

        if prev_unacked >= 2 or was_waiting or should_wake:
            self._wake_stream()

    def _trigger_keyframe_resync(self, ws: Optional[WebSocketServerProtocol] = None) -> None:
        if ws is not None:
            self._clients_need_keyframe.add(ws)
            self._clients_explicit_sync.add(ws)
        else:
            for cws in list(self.authenticated_clients):
                self._clients_need_keyframe.add(cws)
                self._clients_explicit_sync.add(cws)
        self.screen_pipeline.force_keyframe = True
        self.screen_pipeline._h264_needs_idr = True
        self._wake_stream()

    async def _send_encrypted_or_plain(
        self,
        ws: WebSocketServerProtocol,
        opcode: int,
        payload: bytes,
        seq: int = 0,
        extra_flags: int = 0,
    ) -> int:
        wire_extra = int(extra_flags) & 0xFF
        vault = self._client_vaults.get(ws)
        if vault is not None and vault.is_established:
            # Serialize seq allocation, AEAD encryption, and wire transmission per socket so
            # tx_seq = N+1 can NEVER overtake tx_seq = N on the wire, while keeping _ws_write_locks
            # unlocked while off-loop ChaCha20 runs on _crypto_executor.
            async with self._get_ws_crypto_lock(ws):
                if seq <= 0 and opcode not in (OP_AUTH, OP_PING):
                    seq = self._next_outbound_seq(ws)
                enc_flags = 0x02 | wire_extra
                # AAD binds the exact outer 12-byte wire header (wire_len = len(payload) + 12B nonce + 16B Poly1305 tag)
                wire_len = len(payload) + 28
                aad = _HEADER_STRUCT.pack(MAGIC, opcode, enc_flags, seq, wire_len)
                crypto_exec = self._crypto_executor
                if (
                    opcode == OP_FRAME
                    and len(payload) >= 16384
                    and crypto_exec is not None
                    and self.is_running
                ):
                    loop = asyncio.get_running_loop()
                    try:
                        enc_payload, _ = await loop.run_in_executor(
                            crypto_exec,
                            functools.partial(vault.encrypt_frame, payload, aad=aad),
                        )
                    except RuntimeError:
                        enc_payload, _ = vault.encrypt_frame(payload, aad=aad)
                else:
                    enc_payload, _ = vault.encrypt_frame(payload, aad=aad)
                packet = pack_packet(opcode, enc_payload, seq=seq, flags=enc_flags)
                async with self._get_ws_write_lock(ws):
                    await ws.send(packet)
            return seq

        async with self._get_ws_write_lock(ws):
            if seq <= 0 and opcode not in (OP_AUTH, OP_PING):
                seq = self._next_outbound_seq(ws)
            packet = pack_packet(opcode, payload, seq=seq, flags=wire_extra)
            await ws.send(packet)
        return seq

    # =================================================================
    # COMMAND EXECUTION & HITL CONTAINMENT
    # =================================================================
    async def _request_hitl_approval(
        self,
        ws: WebSocketServerProtocol,
        cmd_str: str,
        reason: str,
        seq: int = 0,
        is_binary: bool = False,
        client_cmd_id: Optional[str] = None,
    ) -> Tuple[bool, str]:
        """
        Generates a server-bound HITL challenge tied to this WebSocket session,
        prompts the local GUI operator if present, and awaits verification.
        """
        approval_id = secrets.token_hex(12)
        challenge_nonce = secrets.token_hex(16)
        fut = asyncio.get_running_loop().create_future()
        self.pending_approvals[approval_id] = {
            "future": fut,
            "ws": ws,
            "nonce": challenge_nonce,
            "command": cmd_str,
        }

        if self.gui_state is not None and hasattr(self.gui_state, "request_local_hitl_approval"):
            self.gui_state.request_local_hitl_approval(
                approval_id=approval_id,
                command=cmd_str,
                reason=reason,
                resolve_cb=lambda ok, aid=approval_id: self.resolve_local_hitl(aid, ok),
            )

        hitl_event = {
            "event": "APPROVAL_REQUIRED",
            "approval_id": approval_id,
            "command_id": client_cmd_id or approval_id,
            "challenge_nonce": challenge_nonce,
            "command": cmd_str,
            "proposed_command": cmd_str,
            "reason": reason,
            "explanation": reason,
            "risk_level": "HIGH",
            "requires_signature": True,
            "target_id": self._hostname,
            "timestamp": time.time(),
        }
        try:
            if is_binary:
                await self._send_encrypted_or_plain(
                    ws, OP_HITL, json.dumps(hitl_event).encode("utf-8")
                )
            else:
                await self._ws_send(ws, json.dumps(hitl_event))
            approved = await asyncio.wait_for(fut, timeout=30.0)
        except asyncio.TimeoutError:
            approved = False
        finally:
            self.pending_approvals.pop(approval_id, None)
        return bool(approved), approval_id

    def resolve_local_hitl(self, approval_id: str, approved: bool) -> None:
        """Called by trusted local host GUI operator dialog to approve or deny pending HITL request."""
        def _resolve():
            entry = self.pending_approvals.get(approval_id)
            if entry:
                fut = entry.get("future")
                if fut and not fut.done():
                    fut.set_result(bool(approved))
        if self.loop and self.loop.is_running() and threading.get_ident() != self._loop_thread_id:
            self.loop.call_soon_threadsafe(_resolve)
        else:
            _resolve()

    async def _process_json_shell_command(self, ws: WebSocketServerProtocol, cmd_str: str, command_id: str):
        """Executes JSON EXECUTE_PROMPT commands with AST + HITL safety gate."""
        if not self._is_client_input_allowed(ws):
            await self._ws_send(ws, json.dumps({
                "event": "EXECUTION_RESULT",
                "command_id": command_id,
                "status": "rejected",
                "output": "Shell execution forbidden while host is in View-Only Mode or client input is locked.",
                "exit_code": -1,
                "timestamp": int(time.time())
            }))
            return

        if CommandASTFirewall is not None:
            is_allowed, risk, normalized_cmd, fw_reason = CommandASTFirewall.inspect_and_sanitize(cmd_str)
            if not is_allowed or risk == "BLOCKED":
                await self._ws_send(ws, json.dumps({
                    "event": "EXECUTION_RESULT",
                    "command_id": command_id,
                    "status": "rejected",
                    "output": f"Security Firewall Block: {fw_reason}",
                    "exit_code": -1,
                    "risk_level": "BLOCKED",
                    "timestamp": int(time.time())
                }))
                return
        else:
            normalized_cmd = cmd_str
            is_dangerous, ast_reason = AstCommandInspector.inspect(normalized_cmd)
            risk = "REQUIRES_BIOMETRIC" if is_dangerous else "SAFE"
            fw_reason = ast_reason

        reason = fw_reason
        biometric_approved = False
        if risk == "REQUIRES_BIOMETRIC":
            approved, _ = await self._request_hitl_approval(ws, normalized_cmd, reason, is_binary=False, client_cmd_id=command_id)
            if not approved:
                await self._ws_send(ws, json.dumps({
                    "event": "EXECUTION_RESULT",
                    "command_id": command_id,
                    "status": "rejected",
                    "output": "Execution denied by operator (HITL Safety Gate).",
                    "exit_code": -1,
                    "timestamp": int(time.time())
                }))
                return
            biometric_approved = True

        try:
            t0 = time.perf_counter()
            if CommandASTFirewall is None:
                raise RuntimeError("CommandASTFirewall unavailable")
            exec_res = await CommandASTFirewall.execute_sandboxed(
                normalized_cmd,
                timeout_sec=15.0,
                biometric_approved=biometric_approved,
            )
            if self.gui_state is not None:
                with self.gui_state.lock:
                    self.gui_state.commands_executed += 1
            elapsed_ms = int((time.perf_counter() - t0) * 1000)
            out_parts = [p for p in (exec_res.get("stdout") or "", exec_res.get("stderr") or "") if p]
            combined_output = "\n".join(out_parts)
            await self._ws_send(ws, json.dumps({
                "event": "EXECUTION_RESULT",
                "command_id": command_id,
                "status": "success" if exec_res["success"] else "error",
                "exit_code": exec_res["exit_code"],
                "output": combined_output,
                "command": cmd_str,
                "execution_time_ms": elapsed_ms,
                "timestamp": int(time.time())
            }))
        except Exception as e:
            await self._ws_send(ws, json.dumps({
                "event": "EXECUTION_RESULT",
                "command_id": command_id,
                "status": "error",
                "output": str(e),
                "exit_code": -1,
                "timestamp": int(time.time())
            }))

    async def _process_shell_command(self, ws: WebSocketServerProtocol, payload: bytes, seq: int):
        """Executes shell commands inside sandbox Job Object with strict AST + HITL gates."""
        if len(payload) > 8192:
            resp = json.dumps({
                "event": "EXECUTION_RESULT",
                "command_id": f"cmd-{seq or int(time.time() * 1000)}",
                "status": "rejected",
                "output": "Security Firewall Block: Command exceeds 8192 byte safety limit.",
                "exit_code": -1,
                "risk_level": "BLOCKED",
                "is_terminal": True,
                "timestamp": int(time.time())
            }).encode("utf-8")
            await self._send_encrypted_or_plain(ws, OP_SHELL, resp)
            return

        if not self._is_client_input_allowed(ws):
            resp = json.dumps({
                "event": "EXECUTION_RESULT",
                "command_id": f"cmd-{seq or int(time.time() * 1000)}",
                "status": "rejected",
                "output": "Shell execution forbidden while host is in View-Only Mode or client input is locked.",
                "exit_code": -1,
                "is_terminal": True,
                "timestamp": int(time.time())
            }).encode('utf-8')
            await self._send_encrypted_or_plain(ws, OP_SHELL, resp)
            return

        cmd_str = payload.decode('utf-8', errors='replace').strip()
        if not cmd_str:
            return

        if CommandASTFirewall is not None:
            is_allowed, risk, normalized_cmd, fw_reason = CommandASTFirewall.inspect_and_sanitize(cmd_str)
            if not is_allowed or risk == "BLOCKED":
                resp = json.dumps({
                    "event": "EXECUTION_RESULT",
                    "command_id": f"cmd-{seq or int(time.time() * 1000)}",
                    "status": "rejected",
                    "output": f"Security Firewall Block: {fw_reason}",
                    "exit_code": -1,
                    "risk_level": "BLOCKED",
                    "is_terminal": True,
                    "timestamp": int(time.time())
                }).encode("utf-8")
                await self._send_encrypted_or_plain(ws, OP_SHELL, resp)
                return
        else:
            normalized_cmd = cmd_str
            is_dangerous, ast_reason = AstCommandInspector.inspect(normalized_cmd)
            risk = "REQUIRES_BIOMETRIC" if is_dangerous else "SAFE"
            fw_reason = ast_reason

        reason = fw_reason
        biometric_approved = False
        if risk == "REQUIRES_BIOMETRIC":
            approved, approval_id = await self._request_hitl_approval(ws, normalized_cmd, reason, seq=seq, is_binary=True)
            if not approved:
                resp = json.dumps({
                    "event": "EXECUTION_RESULT",
                    "command_id": approval_id,
                    "status": "rejected",
                    "output": "Execution denied by operator (HITL Safety Gate).",
                    "exit_code": -1,
                    "is_terminal": True,
                    "timestamp": int(time.time())
                }).encode('utf-8')
                await self._send_encrypted_or_plain(ws, OP_SHELL, resp)
                return
            biometric_approved = True

        try:
            if CommandASTFirewall is None:
                raise RuntimeError("CommandASTFirewall unavailable")
            exec_res = await CommandASTFirewall.execute_sandboxed(
                normalized_cmd,
                timeout_sec=15.0,
                biometric_approved=biometric_approved,
            )
            if self.gui_state is not None:
                with self.gui_state.lock:
                    self.gui_state.commands_executed += 1
            out_parts = [p for p in (exec_res.get("stdout") or "", exec_res.get("stderr") or "") if p]
            combined_output = "\n".join(out_parts)
            result = {
                "event": "EXECUTION_RESULT",
                "command_id": f"cmd-{seq or int(time.time() * 1000)}",
                "status": "success" if exec_res["success"] else "error",
                "exit_code": exec_res["exit_code"],
                "output": combined_output,
                "command": cmd_str,
                "risk_level": exec_res.get("risk_level", "SAFE"),
                "is_terminal": True,
                "timestamp": int(time.time())
            }
            await self._send_encrypted_or_plain(
                ws, OP_SHELL, json.dumps(result).encode('utf-8')
            )

        except Exception as e:
            err_msg = json.dumps({
                "event": "EXECUTION_RESULT",
                "command_id": f"cmd-{seq or int(time.time() * 1000)}",
                "status": "error",
                "output": str(e),
                "exit_code": -1,
                "is_terminal": True,
                "timestamp": int(time.time())
            }).encode('utf-8')
            await self._send_encrypted_or_plain(ws, OP_SHELL, err_msg)

    async def _process_hitl_response(self, payload: bytes, ws: Optional[WebSocketServerProtocol] = None):
        """Handles HITL challenge responses with session binding and secret HMAC proof."""
        try:
            data = json.loads(payload.decode('utf-8'))
            if not isinstance(data, dict):
                return
            action_upper = str(data.get("action") or "").upper()
            if action_upper in ("PANIC_KILL_ALL", "PANIC") and ws in self.authenticated_clients:
                if not self._is_client_input_allowed(ws):
                    await self._send_error(ws, "Panic kill blocked while View-Only Mode or input lock is active")
                    return
                try:
                    await self._send_encrypted_or_plain(
                        ws, OP_HITL,
                        json.dumps({"event": "PANIC_ACK", "status": "terminated", "timestamp": time.time()}).encode("utf-8"),
                    )
                except Exception:
                    pass
                self.kill_all_tasks()
                return
            if action_upper == "DISCONNECT_CLIENT" and ws in self.authenticated_clients:
                if not self._is_client_input_allowed(ws):
                    await self._send_error(ws, "Disconnect action blocked while View-Only Mode or input lock is active")
                    return
                target_cid = str(data.get("clientId") or data.get("ip") or "").strip()
                if target_cid:
                    self.force_disconnect_client(target_cid)
                try:
                    await self._send_encrypted_or_plain(
                        ws, OP_HITL,
                        json.dumps({"event": "DISCONNECT_ACK", "clientId": target_cid, "timestamp": time.time()}).encode("utf-8"),
                    )
                except Exception:
                    pass
                return
            approval_id = str(data.get("approval_id") or data.get("command_id") or "")
            approved = bool(data.get("approved", False))
            provided_sig = str(data.get("signature") or data.get("approval_hmac") or "").strip().lower()

            entry = self.pending_approvals.get(approval_id)
            if not entry:
                return
            if ws is not None and entry.get("ws") is not None and entry["ws"] is not ws:
                logger.warning("Blocked cross-session HITL approval attempt for %s", approval_id)
                return

            fut = entry.get("future")
            if not fut or fut.done():
                return

            if not approved:
                fut.set_result(False)
                return

            if self.security_profile in ("strict", "zero_trust"):
                logger.warning("Remote HITL approval ignored under %s profile (local host approval required)", self.security_profile)
                if ws is not None:
                    await self._send_error(
                        ws,
                        f"Host is in {self.security_profile} mode: approve this command directly on the PC desktop prompt.",
                    )
                return

            # Privilege separation: verify HMAC-SHA256 against the host-only HITL secret,
            # NEVER against the client-held pairing_token (prevents remote self-approval).
            nonce = str(entry.get("nonce") or "")
            cmd = str(entry.get("command") or "")
            proof_msg = f"{approval_id}:{nonce}:{cmd}".encode("utf-8")
            hitl_key = getattr(self, "hitl_secret", b"")
            sig_ok = (
                bool(provided_sig)
                and bool(hitl_key)
                and hmac.compare_digest(
                    provided_sig,
                    hmac.new(hitl_key, proof_msg, hashlib.sha256).hexdigest().lower(),
                )
            )
            if not sig_ok:
                logger.warning("Rejected unverified/pairing-token remote HITL approval for %s", approval_id)
                if self.gui_state is not None:
                    self.gui_state.add_log("ALERT", f"Blocked unverified remote HITL self-approval for '{cmd[:40]}'")
                if ws is not None:
                    await self._send_error(
                        ws,
                        "HITL requires local host operator approval or a valid distinct HITL authority signature.",
                    )
                return

            fut.set_result(True)
        except Exception as e:
            logger.debug("HITL response parse error: %s", e)

    async def _process_clipboard(self, ws: WebSocketServerProtocol, payload: bytes):
        """
        Opcode 0x07: Bidirectional Clipboard Synchronization (safe across non-Tk threads).
        """
        if payload and len(payload) > 1_048_576:
            await self._send_error(ws, "Clipboard payload exceeds 1 MiB limit")
            return
        self._refresh_runtime_policies()
        if not self.clipboard_sync_allowed:
            logger.info("Clipboard sync ignored: disabled by host security policy.")
            return
        try:
            loop = asyncio.get_running_loop()
            if payload:
                if not self._is_client_input_allowed(ws):
                    logger.info("Clipboard write rejected: host in View-Only Mode or client input locked.")
                    return
                text = payload.decode('utf-8', errors='replace')
                copied_ok = False
                if pyperclip:
                    try:
                        await loop.run_in_executor(None, pyperclip.copy, text)
                        copied_ok = True
                    except Exception:
                        copied_ok = False
                if not copied_ok and platform.system() == "Windows":
                    copied_ok = await loop.run_in_executor(None, _win32_clipboard_set, text)
                elif not copied_ok and platform.system() == "Darwin":
                    import subprocess
                    await loop.run_in_executor(
                        None,
                        lambda: subprocess.run(["pbcopy"], input=text.encode("utf-8"), check=False, timeout=2.0),
                    )

            host_clip = ""
            paste_ok = False
            if pyperclip:
                try:
                    host_clip = await loop.run_in_executor(None, pyperclip.paste)
                    paste_ok = True
                except Exception:
                    paste_ok = False
            if not paste_ok and platform.system() == "Windows":
                w32_clip = await loop.run_in_executor(None, _win32_clipboard_get)
                if w32_clip is not None:
                    host_clip = w32_clip
            if host_clip or not payload:
                await self._send_encrypted_or_plain(
                    ws, OP_CLIP, (host_clip or "")[:1_048_576].encode('utf-8')
                )
            if payload:
                self._wake_stream()
        except Exception as e:
            logger.debug("Clipboard sync error: %s", e)

    def _get_active_capture_rect(self) -> Tuple[int, int, int, int]:
        """Returns active monitor capture rect (left, top, width, height) with primary screen fallback."""
        c_rect = getattr(self.screen_pipeline, "last_capture_rect", None)
        if isinstance(c_rect, (tuple, list)) and len(c_rect) == 4:
            try:
                left, top, cap_w, cap_h = int(c_rect[0]), int(c_rect[1]), int(c_rect[2]), int(c_rect[3])
                if cap_w > 0 and cap_h > 0:
                    return left, top, cap_w, cap_h
            except (TypeError, ValueError):
                pass

        mon_idx = int(getattr(self.screen_pipeline, "monitor_index", 1) or 1)
        mm_bbox = getattr(self.multi_monitor, "_current_bbox", None) if self.multi_monitor is not None else None
        if mon_idx > 1 and isinstance(mm_bbox, dict):
            try:
                mw = int(mm_bbox.get("width", 0))
                mh = int(mm_bbox.get("height", 0))
                if mw > 0 and mh > 0:
                    return int(mm_bbox.get("left", 0)), int(mm_bbox.get("top", 0)), mw, mh
            except (TypeError, ValueError):
                pass

        if pyautogui is not None and hasattr(pyautogui, "size"):
            try:
                sz = pyautogui.size()
                if isinstance(sz, (tuple, list)) and len(sz) >= 2:
                    sw, sh = sz[0], sz[1]
                    if (
                        isinstance(sw, (int, float))
                        and isinstance(sh, (int, float))
                        and not isinstance(sw, bool)
                        and not isinstance(sh, bool)
                        and math.isfinite(sw)
                        and math.isfinite(sh)
                        and sw > 0
                        and sh > 0
                    ):
                        return 0, 0, int(sw), int(sh)
            except Exception:
                pass

        if isinstance(mm_bbox, dict):
            try:
                mw = int(mm_bbox.get("width", 0))
                mh = int(mm_bbox.get("height", 0))
                if mw > 0 and mh > 0:
                    return int(mm_bbox.get("left", 0)), int(mm_bbox.get("top", 0)), mw, mh
            except (TypeError, ValueError):
                pass

        if platform.system() == "Windows":
            try:
                u32 = ctypes.windll.user32
                sw = u32.GetSystemMetrics(0)
                sh = u32.GetSystemMetrics(1)
                if (
                    isinstance(sw, int)
                    and isinstance(sh, int)
                    and not isinstance(sw, bool)
                    and not isinstance(sh, bool)
                    and sw > 0
                    and sh > 0
                ):
                    return 0, 0, sw, sh
            except Exception:
                pass

        t_res = getattr(self.screen_pipeline, "target_res", None)
        if isinstance(t_res, (tuple, list)) and len(t_res) == 2:
            try:
                tw, th = int(t_res[0]), int(t_res[1])
                if tw > 0 and th > 0:
                    return 0, 0, tw, th
            except (TypeError, ValueError):
                pass

        return 0, 0, 1920, 1080

    def _map_normalized_xy(self, nx: Any, ny: Any) -> Tuple[int, int]:
        """Maps normalized [0.0..1.0] coordinates linearly across the active capture monitor rect."""
        fx = float(nx)
        fy = float(ny)
        clamped_x = 0.0 if not math.isfinite(fx) else max(0.0, min(1.0, fx))
        clamped_y = 0.0 if not math.isfinite(fy) else max(0.0, min(1.0, fy))
        left, top, cap_w, cap_h = self._get_active_capture_rect()
        max_dx = max(0, cap_w - 1)
        max_dy = max(0, cap_h - 1)
        mx = left + int(round(clamped_x * max_dx))
        my = top + int(round(clamped_y * max_dy))
        return (
            max(left, min(left + max_dx, mx)),
            max(top, min(top + max_dy, my)),
        )

    async def _run_on_input_executor(self, fn: Any, *args: Any) -> Any:
        loop = asyncio.get_running_loop()
        executor = self._input_executor
        if executor is not None and self.is_running:
            try:
                return await loop.run_in_executor(executor, fn, *args)
            except RuntimeError:
                pass
        return await loop.run_in_executor(None, fn, *args)

    @staticmethod
    def _execute_abs_move(tx: int, ty: int) -> None:
        if _should_use_win32_sendinput():
            if _win32_mouse_move_abs(tx, ty):
                return
        if pyautogui is not None:
            pyautogui.moveTo(tx, ty, _pause=False)

    async def _drain_abs_moves(self) -> None:
        try:
            while self._latest_abs_move is not None and self.is_running:
                coords = self._latest_abs_move
                self._latest_abs_move = None
                tx, ty = coords
                await self._run_on_input_executor(self._execute_abs_move, tx, ty)
                self._wake_stream()
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.debug("Abs move drain error: %s", exc)

    async def _flush_pending_abs_move(self) -> None:
        task = self._abs_move_drain_task
        if task is not None and not task.done():
            try:
                await task
            except Exception:
                pass
        pending = self._latest_abs_move
        if pending is not None:
            self._latest_abs_move = None
            await self._run_on_input_executor(self._execute_abs_move, pending[0], pending[1])
            self._wake_stream()

    async def _process_virtual_input(self, payload: bytes, ws: Optional[WebSocketServerProtocol] = None):
        """
        Opcode 0x08: Remote Virtual Input (Touchscreen Absolute, Trackpad Relative, Scroll & Keystrokes).
        """
        try:
            if ws is not None and not self._is_client_input_allowed(ws):
                logger.info("Remote input ignored: View-Only Mode or client input locked.")
                return
            elif ws is None and (self.view_only_mode or (self.gui_state is not None and getattr(self.gui_state, "view_only_mode", False))):
                return

            if not pyautogui:
                logger.debug("pyautogui not installed - input forwarding skipped")
                return

            def _finite_float(val: Any, lo: float = -5000.0, hi: float = 5000.0, default: float = 0.0) -> float:
                v = float(val)
                if not math.isfinite(v):
                    return default
                return max(lo, min(hi, v))

            def _clamp_int(val: Any, lo: int = -5000, hi: int = 5000, default: int = 0) -> int:
                v = float(val)
                if not math.isfinite(v):
                    return default
                return max(lo, min(hi, int(round(v))))

            def _exec_hscroll(dx_val: int, tx: Optional[int] = None, ty: Optional[int] = None) -> None:
                if dx_val == 0:
                    return
                hscroll_fn = getattr(pyautogui, "hscroll", None)
                if callable(hscroll_fn):
                    if tx is not None and ty is not None:
                        hscroll_fn(dx_val, x=tx, y=ty, _pause=False)
                    else:
                        hscroll_fn(dx_val, _pause=False)

            if len(payload) == 6 and not payload.startswith(b'{'):
                event_type = payload[0]
                if event_type in (1, 2, 3, 7):
                    _, dx, dy, btn_code = struct.unpack("!BhhB", payload)
                    dx = max(-5000, min(5000, int(dx)))
                    dy = max(-5000, min(5000, int(dy)))
                    btn = "right" if btn_code == 2 else ("middle" if btn_code == 3 else "left")

                    def _exec_bin_rel_input():
                        use_w32 = _should_use_win32_sendinput()
                        if event_type == 1:
                            if use_w32 and _win32_mouse_move_rel(dx, dy):
                                return
                            pyautogui.moveRel(dx, dy, _pause=False)
                        elif event_type == 2:
                            if use_w32 and _win32_mouse_click_current(btn, double=(btn_code == 4)):
                                return
                            if btn_code == 4:
                                pyautogui.doubleClick(_pause=False)
                            else:
                                pyautogui.click(button=btn, _pause=False)
                        elif event_type == 3:
                            if use_w32 and _win32_mouse_scroll(dy):
                                return
                            pyautogui.scroll(dy, _pause=False)
                        elif event_type == 7:
                            if use_w32 and _win32_mouse_scroll(dy, dx=dx):
                                return
                            if dy != 0:
                                pyautogui.scroll(dy, _pause=False)
                            if dx != 0:
                                _exec_hscroll(dx)

                    await self._run_on_input_executor(_exec_bin_rel_input)
                    self._wake_stream()
                    return

                if event_type in (4, 5, 6):
                    _, ux, uy, btn_code = struct.unpack("!BHHB", payload)
                    tx, ty = self._map_normalized_xy(ux / 65535.0, uy / 65535.0)
                    if event_type == 4:
                        if ws is not None:
                            self._latest_abs_move = (tx, ty)
                            if self._abs_move_drain_task is None or self._abs_move_drain_task.done():
                                self._abs_move_drain_task = self._track_task(self._drain_abs_moves())
                            return
                        await self._run_on_input_executor(self._execute_abs_move, tx, ty)
                        self._wake_stream()
                        return

                    if ws is not None:
                        await self._flush_pending_abs_move()

                    def _exec_bin_abs_input():
                        use_w32 = _should_use_win32_sendinput()
                        if event_type == 5:
                            if btn_code == 4:
                                if use_w32 and _win32_mouse_click_abs(tx, ty, button="left", double=True):
                                    return
                                pyautogui.doubleClick(x=tx, y=ty, _pause=False)
                            else:
                                btn = "right" if btn_code == 2 else ("middle" if btn_code == 3 else "left")
                                if use_w32 and _win32_mouse_click_abs(tx, ty, button=btn, double=False):
                                    return
                                pyautogui.click(x=tx, y=ty, button=btn, _pause=False)
                        elif event_type == 6:
                            _btn_state_map = {
                                1: ("down", "left"),
                                2: ("up", "left"),
                                3: ("down", "right"),
                                4: ("up", "right"),
                                5: ("down", "middle"),
                                6: ("up", "middle"),
                            }
                            spec = _btn_state_map.get(btn_code)
                            if spec is not None:
                                state_dir, btn_name = spec
                                if ws is not None:
                                    self._record_client_button_state(ws, btn_name, state_dir == "down")
                                if use_w32 and _win32_mouse_button_abs(tx, ty, button=btn_name, down=(state_dir == "down")):
                                    return
                                if state_dir == "down":
                                    pyautogui.mouseDown(x=tx, y=ty, button=btn_name, _pause=False)
                                else:
                                    pyautogui.mouseUp(x=tx, y=ty, button=btn_name, _pause=False)

                    await self._run_on_input_executor(_exec_bin_abs_input)
                    self._wake_stream()
                    return

                return

            data = json.loads(payload.decode('utf-8'))
            if not isinstance(data, dict):
                return
            raw_action = str(data.get("action") or "").lower()
            if raw_action in ("", "input_event", "pc_control", "remote_input"):
                action = str(data.get("kind") or data.get("type") or raw_action).lower()
            else:
                action = raw_action

            def _map_xy(raw_x: Any, raw_y: Any) -> Tuple[int, int]:
                rx = _finite_float(raw_x, -65535.0, 65535.0)
                ry = _finite_float(raw_y, -65535.0, 65535.0)
                s_size = getattr(self.screen_pipeline, "last_stream_size", None)
                c_rect = getattr(self.screen_pipeline, "last_capture_rect", None)
                if s_size and c_rect and s_size[0] > 0 and s_size[1] > 0:
                    left, top, cap_w, cap_h = c_rect
                    sw, sh = s_size
                    mx = left + int(round((rx * cap_w) / sw))
                    my = top + int(round((ry * cap_h) / sh))
                    return (
                        max(left, min(left + max(0, cap_w - 1), mx)),
                        max(top, min(top + max(0, cap_h - 1), my)),
                    )
                return int(round(rx)), int(round(ry))

            def _resolve_target_xy() -> Optional[Tuple[int, int]]:
                if "nx" in data and "ny" in data and data.get("nx") is not None and data.get("ny") is not None:
                    return self._map_normalized_xy(data["nx"], data["ny"])
                if "x" in data and "y" in data and data.get("x") is not None and data.get("y") is not None:
                    return _map_xy(data["x"], data["y"])
                return None

            def _type_unicode_safe(text_val: str) -> None:
                if not text_val:
                    return
                if all(ord(ch) < 128 for ch in text_val):
                    pyautogui.write(text_val, _pause=False)
                    return
                if platform.system() == "Windows":
                    try:
                        # Native Win32 SendInput KEYEVENTF_UNICODE supports Cyrillic/Unicode without clobbering clipboard
                        INPUT_KEYBOARD = 1
                        KEYEVENTF_UNICODE = 0x0004
                        KEYEVENTF_KEYUP = 0x0002
                        events = []
                        for ch in text_val:
                            if ch == "\n":
                                events.append(_WIN_INPUT(type=INPUT_KEYBOARD, u=_WIN_INPUT_UNION(ki=_WIN_KEYBDINPUT(wVk=0x0D))))
                                events.append(_WIN_INPUT(type=INPUT_KEYBOARD, u=_WIN_INPUT_UNION(ki=_WIN_KEYBDINPUT(wVk=0x0D, dwFlags=KEYEVENTF_KEYUP))))
                                continue
                            utf16 = ch.encode("utf-16-le")
                            for idx in range(0, len(utf16), 2):
                                code_unit = int.from_bytes(utf16[idx:idx + 2], "little")
                                events.append(_WIN_INPUT(type=INPUT_KEYBOARD, u=_WIN_INPUT_UNION(ki=_WIN_KEYBDINPUT(wScan=code_unit, dwFlags=KEYEVENTF_UNICODE))))
                                events.append(_WIN_INPUT(type=INPUT_KEYBOARD, u=_WIN_INPUT_UNION(ki=_WIN_KEYBDINPUT(wScan=code_unit, dwFlags=KEYEVENTF_UNICODE | KEYEVENTF_KEYUP))))
                        if events:
                            arr = (_WIN_INPUT * len(events))(*events)
                            u32 = ctypes.windll.user32
                            u32.SendInput.argtypes = [wintypes.UINT, ctypes.c_void_p, ctypes.c_int]
                            u32.SendInput.restype = wintypes.UINT
                            u32.SendInput(len(events), ctypes.byref(arr), ctypes.sizeof(_WIN_INPUT))
                            return
                    except Exception:
                        pass
                if pyperclip is not None and self.clipboard_sync_allowed:
                    try:
                        prev_clip = pyperclip.paste()
                    except Exception:
                        prev_clip = None
                    try:
                        pyperclip.copy(text_val)
                        pyautogui.hotkey("ctrl", "v", _pause=False)
                        if prev_clip is not None:
                            time.sleep(0.05)
                            pyperclip.copy(prev_clip)
                        return
                    except Exception:
                        pass
                pyautogui.write(text_val, _pause=False)

            def _exec_json_input():
                use_w32 = _should_use_win32_sendinput()
                if action == "media":
                    if not self.audio_control_enabled:
                        logger.info("Media command via OP_INPUT ignored: disabled by host audio policy.")
                        return
                    media_cmd = str(data.get("command") or "").lower()
                    if media_cmd:
                        self._execute_media_command(media_cmd, steps=1)
                    return
                if action == "move":
                    if "nx" in data and "ny" in data and data.get("nx") is not None and data.get("ny") is not None:
                        tx, ty = self._map_normalized_xy(data["nx"], data["ny"])
                        if not (use_w32 and _win32_mouse_move_abs(tx, ty)):
                            pyautogui.moveTo(tx, ty, _pause=False)
                    elif "x" in data and "y" in data and "dx" not in data and "dy" not in data:
                        x, y = _map_xy(data.get("x", 0), data.get("y", 0))
                        if not (use_w32 and _win32_mouse_move_abs(x, y)):
                            pyautogui.moveTo(x, y, _pause=False)
                    else:
                        dx = _finite_float(data.get("dx", 0))
                        dy = _finite_float(data.get("dy", 0))
                        if not (use_w32 and _win32_mouse_move_rel(int(round(dx)), int(round(dy)))):
                            pyautogui.moveRel(dx, dy, _pause=False)
                elif action in ("move_to", "mouse_move"):
                    target = _resolve_target_xy()
                    x, y = target if target is not None else _map_xy(data.get("x", 0), data.get("y", 0))
                    if not (use_w32 and _win32_mouse_move_abs(x, y)):
                        pyautogui.moveTo(x, y, _pause=False)
                elif action in ("click", "mouse_click"):
                    raw_btn = str(data.get("button", "left")).lower()
                    btn = raw_btn if raw_btn in ("left", "right", "middle", "double") else "left"
                    target = _resolve_target_xy()
                    if target is not None:
                        if use_w32 and _win32_mouse_click_abs(target[0], target[1], button=btn, double=(btn == "double")):
                            return
                        if btn == "double":
                            pyautogui.doubleClick(x=target[0], y=target[1], _pause=False)
                        else:
                            pyautogui.click(x=target[0], y=target[1], button=btn, _pause=False)
                    else:
                        if use_w32 and _win32_mouse_click_current(btn, double=(btn == "double")):
                            return
                        if btn == "double":
                            pyautogui.doubleClick(_pause=False)
                        else:
                            pyautogui.click(button=btn, _pause=False)
                elif action == "click_at":
                    target = _resolve_target_xy()
                    x, y = target if target is not None else _map_xy(data.get("x", 0), data.get("y", 0))
                    raw_btn = str(data.get("button", "left")).lower()
                    if raw_btn == "double":
                        if not (use_w32 and _win32_mouse_click_abs(x, y, button="left", double=True)):
                            pyautogui.doubleClick(x=x, y=y, _pause=False)
                    else:
                        btn = raw_btn if raw_btn in ("left", "right", "middle") else "left"
                        if not (use_w32 and _win32_mouse_click_abs(x, y, button=btn, double=False)):
                            pyautogui.click(x=x, y=y, button=btn, _pause=False)
                elif action in ("double_click", "mouse_double_click", "dblclick"):
                    target = _resolve_target_xy()
                    if target is not None:
                        if not (use_w32 and _win32_mouse_click_abs(target[0], target[1], button="left", double=True)):
                            pyautogui.doubleClick(x=target[0], y=target[1], _pause=False)
                    else:
                        if not (use_w32 and _win32_mouse_click_current("left", double=True)):
                            pyautogui.doubleClick(_pause=False)
                elif action == "double_click_at":
                    target = _resolve_target_xy()
                    x, y = target if target is not None else _map_xy(data.get("x", 0), data.get("y", 0))
                    if not (use_w32 and _win32_mouse_click_abs(x, y, button="left", double=True)):
                        pyautogui.doubleClick(x=x, y=y, _pause=False)
                elif action == "right_click_at":
                    target = _resolve_target_xy()
                    x, y = target if target is not None else _map_xy(data.get("x", 0), data.get("y", 0))
                    if not (use_w32 and _win32_mouse_click_abs(x, y, button="right", double=False)):
                        pyautogui.rightClick(x=x, y=y, _pause=False)
                elif action in ("mouse_down", "mousedown"):
                    raw_btn = str(data.get("button", "left")).lower()
                    btn = raw_btn if raw_btn in ("left", "right", "middle") else "left"
                    if ws is not None:
                        self._record_client_button_state(ws, btn, True)
                    target = _resolve_target_xy()
                    if target is not None:
                        if not (use_w32 and _win32_mouse_button_abs(target[0], target[1], button=btn, down=True)):
                            pyautogui.mouseDown(x=target[0], y=target[1], button=btn, _pause=False)
                    else:
                        if not (use_w32 and _win32_mouse_button_current(button=btn, down=True)):
                            pyautogui.mouseDown(button=btn, _pause=False)
                elif action in ("mouse_up", "mouseup"):
                    raw_btn = str(data.get("button", "left")).lower()
                    btn = raw_btn if raw_btn in ("left", "right", "middle") else "left"
                    if ws is not None:
                        self._record_client_button_state(ws, btn, False)
                    target = _resolve_target_xy()
                    if target is not None:
                        if not (use_w32 and _win32_mouse_button_abs(target[0], target[1], button=btn, down=False)):
                            pyautogui.mouseUp(x=target[0], y=target[1], button=btn, _pause=False)
                    else:
                        if not (use_w32 and _win32_mouse_button_current(button=btn, down=False)):
                            pyautogui.mouseUp(button=btn, _pause=False)
                elif action in ("scroll", "mouse_scroll"):
                    dy = _clamp_int(data.get("dy", 0))
                    dx = _clamp_int(data.get("dx", 0)) if "dx" in data and data.get("dx") is not None else 0
                    target = _resolve_target_xy()
                    if target is not None:
                        if use_w32 and _win32_mouse_scroll(dy, dx=dx, x=target[0], y=target[1]):
                            return
                        if dy != 0 or dx == 0:
                            pyautogui.scroll(dy, x=target[0], y=target[1], _pause=False)
                        if dx != 0:
                            _exec_hscroll(dx, target[0], target[1])
                    else:
                        if use_w32 and _win32_mouse_scroll(dy, dx=dx):
                            return
                        if dy != 0 or dx == 0:
                            pyautogui.scroll(dy, _pause=False)
                        if dx != 0:
                            _exec_hscroll(dx)
                elif action == "scroll_at":
                    target = _resolve_target_xy()
                    x, y = target if target is not None else _map_xy(data.get("x", 0), data.get("y", 0))
                    dy = _clamp_int(data.get("dy", 0))
                    dx = _clamp_int(data.get("dx", 0)) if "dx" in data and data.get("dx") is not None else 0
                    if use_w32 and _win32_mouse_scroll(dy, dx=dx, x=x, y=y):
                        return
                    if dy != 0 or dx == 0:
                        pyautogui.scroll(dy, x=x, y=y, _pause=False)
                    if dx != 0:
                        _exec_hscroll(dx, x, y)
                elif action in ("hscroll", "mouse_hscroll", "hscroll_at"):
                    dx = _clamp_int(data.get("dx", 0))
                    target = _resolve_target_xy()
                    if target is not None:
                        if use_w32 and _win32_mouse_scroll(0, dx=dx, x=target[0], y=target[1]):
                            return
                        _exec_hscroll(dx, target[0], target[1])
                    else:
                        if use_w32 and _win32_mouse_scroll(0, dx=dx):
                            return
                        _exec_hscroll(dx)
                elif action in ("type", "type_text", "keyboard_type"):
                    raw_text = str(data.get("text", ""))[:2048]
                    text = "".join(ch for ch in raw_text if ord(ch) >= 32 or ch in ("\n", "\t"))
                    press_enter = bool(data.get("press_enter", data.get("pressEnter", False)))
                    if text:
                        _type_unicode_safe(text)
                    if press_enter:
                        pyautogui.press('enter', _pause=False)
                elif action in ("key", "key_press"):
                    raw_key = str(data.get("key", ""))
                    if raw_key == " ":
                        key = "space"
                    else:
                        key = raw_key.strip().lower()
                    _single_key_aliases = {
                        "arrowup": "up",
                        "arrowdown": "down",
                        "arrowleft": "left",
                        "arrowright": "right",
                        "escape": "esc",
                        "return": "enter",
                        "control": "ctrl",
                        "meta": "command" if platform.system() == "Darwin" else "win",
                        "super": "command" if platform.system() == "Darwin" else "win",
                        "cmd": "command" if platform.system() == "Darwin" else "win",
                    }
                    key = _single_key_aliases.get(key, key)
                    if key and len(key) <= 32 and key in getattr(pyautogui, "KEYBOARD_KEYS", {key}):
                        pyautogui.press(key, _pause=False)
                elif action in ("hotkey", "key_combo", "keyboard_hotkey"):
                    raw_keys = data.get("keys") if data.get("keys") is not None else data.get("command", [])
                    if isinstance(raw_keys, str):
                        normalized_keys = raw_keys.replace("+", ",")
                        keys = [k.strip().lower() for k in normalized_keys.split(",") if k.strip()][:6]
                    elif isinstance(raw_keys, list):
                        keys = [("space" if str(k) == " " else str(k).strip().lower()) for k in raw_keys if str(k)][:6]
                    else:
                        keys = []
                    _wire_key_aliases = {
                        "control": "ctrl",
                        "escape": "esc",
                        "return": "enter",
                        "arrowup": "up",
                        "arrowdown": "down",
                        "arrowleft": "left",
                        "arrowright": "right",
                        "meta": "command" if platform.system() == "Darwin" else "win",
                        "super": "command" if platform.system() == "Darwin" else "win",
                        "cmd": "command" if platform.system() == "Darwin" else "win",
                    }
                    keys = [_wire_key_aliases.get(k, k) for k in keys if k]
                    _key_aliases = {
                        "ctrlleft": "ctrl",
                        "ctrlright": "ctrl",
                        "control": "ctrl",
                        "altleft": "alt",
                        "altright": "alt",
                        "shiftleft": "shift",
                        "shiftright": "shift",
                        "escape": "esc",
                        "delete": "del",
                    }
                    key_set = {_key_aliases.get(k, k) for k in keys}
                    blocked_combos = (
                        {"ctrl", "alt", "del"},
                        {"ctrl", "shift", "esc"},
                    )
                    if key_set in blocked_combos:
                        return
                    valid_keyset = set(getattr(pyautogui, "KEYBOARD_KEYS", []))
                    if keys and (not valid_keyset or all(k in valid_keyset for k in keys)):
                        pyautogui.hotkey(*keys, _pause=False)

            if ws is not None:
                await self._flush_pending_abs_move()
            await self._run_on_input_executor(_exec_json_input)
            self._wake_stream()
        except Exception as e:
            logger.debug("Virtual input injection error: %s", e)

    @staticmethod
    def _execute_media_command(action: str, steps: int = 1) -> None:
        """Executes OS-level media/audio/workstation-lock actions safely."""
        repeats = max(1, min(10, int(steps)))
        if platform.system() == "Windows":
            VK_MEDIA_NEXT_TRACK = 0xB0
            VK_MEDIA_PREV_TRACK = 0xB1
            VK_VOLUME_MUTE = 0xAD
            VK_VOLUME_DOWN = 0xAE
            VK_VOLUME_UP = 0xAF
            VK_MEDIA_PLAY_PAUSE = 0xB3
            user32 = ctypes.windll.user32
            if action in ("volume_up", "vol_up"):
                for _ in range(repeats):
                    user32.keybd_event(VK_VOLUME_UP, 0, 0, 0)
                    user32.keybd_event(VK_VOLUME_UP, 0, 2, 0)
            elif action in ("volume_down", "vol_down"):
                for _ in range(repeats):
                    user32.keybd_event(VK_VOLUME_DOWN, 0, 0, 0)
                    user32.keybd_event(VK_VOLUME_DOWN, 0, 2, 0)
            elif action in ("mute", "volume_mute"):
                user32.keybd_event(VK_VOLUME_MUTE, 0, 0, 0)
                user32.keybd_event(VK_VOLUME_MUTE, 0, 2, 0)
            elif action == "play_pause":
                user32.keybd_event(VK_MEDIA_PLAY_PAUSE, 0, 0, 0)
                user32.keybd_event(VK_MEDIA_PLAY_PAUSE, 0, 2, 0)
            elif action in ("next", "next_track"):
                user32.keybd_event(VK_MEDIA_NEXT_TRACK, 0, 0, 0)
                user32.keybd_event(VK_MEDIA_NEXT_TRACK, 0, 2, 0)
            elif action in ("prev", "previous", "prev_track", "previous_track"):
                user32.keybd_event(VK_MEDIA_PREV_TRACK, 0, 0, 0)
                user32.keybd_event(VK_MEDIA_PREV_TRACK, 0, 2, 0)
            elif action in ("lock_pc", "lock"):
                user32.LockWorkStation()
        elif platform.system() == "Linux":
            import subprocess
            if action in ("volume_up", "vol_up"):
                subprocess.run(["amixer", "-D", "pulse", "sset", "Master", f"{min(50, repeats * 5)}%+"], check=False, timeout=3.0)
            elif action in ("volume_down", "vol_down"):
                subprocess.run(["amixer", "-D", "pulse", "sset", "Master", f"{min(50, repeats * 5)}%-"], check=False, timeout=3.0)
            elif action in ("mute", "volume_mute"):
                subprocess.run(["amixer", "-D", "pulse", "sset", "Master", "toggle"], check=False, timeout=3.0)
            elif action == "play_pause":
                subprocess.run(["playerctl", "play-pause"], check=False, timeout=3.0)
            elif action in ("next", "next_track"):
                subprocess.run(["playerctl", "next"], check=False, timeout=3.0)
            elif action in ("prev", "previous", "prev_track", "previous_track"):
                subprocess.run(["playerctl", "previous"], check=False, timeout=3.0)
            elif action in ("lock_pc", "lock"):
                subprocess.run(["loginctl", "lock-session"], check=False, timeout=3.0)

    async def _process_audio_control(self, payload: bytes, ws: Optional[WebSocketServerProtocol] = None):
        """
        Opcode 0x09: Remote Audio & Media Session Control (subject to View-Only / input lock).
        """
        if ws is not None and not self._is_client_input_allowed(ws):
            logger.info("Audio/Lock control ignored: host is in View-Only Mode or client input locked.")
            return
        try:
            steps = 1
            if len(payload) == 2 and not payload.startswith(b'{'):
                action_code, vol_pct = struct.unpack("!BB", payload)
                _AUDIO_ACTION_MAP = {1: "volume_up", 2: "volume_down", 3: "mute", 4: "play_pause"}
                action = _AUDIO_ACTION_MAP.get(action_code, "")
                if vol_pct >= 10 and action in ("volume_up", "volume_down"):
                    steps = max(1, min(10, round(vol_pct / 10)))
            else:
                data = json.loads(payload.decode('utf-8'))
                if not isinstance(data, dict):
                    return
                action = str(data.get("action") or data.get("command") or data.get("type") or "").lower()
                if "steps" in data:
                    steps = max(1, min(10, int(data["steps"])))

            if not action:
                return
            loop = asyncio.get_running_loop()
            await loop.run_in_executor(None, self._execute_media_command, action, steps)
        except Exception as e:
            logger.debug("Audio control error: %s", e)

    def _switch_active_monitor(self, idx: int) -> None:
        if hasattr(self.screen_pipeline, "invalidate_mss_monitors"):
            self.screen_pipeline.invalidate_mss_monitors()
        monitors = self.multi_monitor.enumerate_monitors() if self.multi_monitor else []
        max_idx = max(1, len(monitors))
        self._cached_monitor_count = max_idx
        clamped = max(1, min(max_idx, int(idx)))
        self.screen_pipeline.monitor_index = clamped
        self.screen_pipeline.force_keyframe = True
        self.screen_pipeline._h264_needs_idr = True
        self.screen_pipeline._v2_last_frame_dims = None
        self.screen_pipeline._prev_capture_bgra = None
        self.screen_pipeline._last_dxgi_full_bgra = None
        self.screen_pipeline.consecutive_static = 0
        self.screen_pipeline.last_stream_size = None
        self.screen_pipeline._last_encoded_frame = None
        if self.multi_monitor:
            self.multi_monitor.switch_monitor(clamped)
            selected = next((m for m in monitors if isinstance(m, dict) and int(m.get("index", 0)) == clamped), None)
            if selected is not None:
                try:
                    mw = int(selected.get("width", 0))
                    mh = int(selected.get("height", 0))
                    if mw > 0 and mh > 0:
                        self.screen_pipeline.last_capture_rect = (
                            int(selected.get("left", 0)),
                            int(selected.get("top", 0)),
                            mw,
                            mh,
                        )
                except (TypeError, ValueError):
                    pass
        self._wake_stream()

    async def _process_viewport_resize(self, payload: bytes, ws: Optional[WebSocketServerProtocol] = None):
        """
        Handles 0x0A (VIEWPORT_RESIZE) control packet cleanly for both JSON and 8-byte binary structs.
        Supports v2 capability negotiation (cap_v, frame_envelope, dirty_rects, codecs, chroma, quality_mode),
        isolated snapshots up to 2560x1440, and multi-client live ABR profile coordination.
        """
        def _safe_int(val: Any) -> Optional[int]:
            if val is None or isinstance(val, bool):
                return None
            try:
                f = float(val)
                if not math.isfinite(f):
                    return None
                return int(round(f))
            except (TypeError, ValueError):
                return None

        try:
            stripped = payload.lstrip()
            if stripped.startswith(b'{'):
                data = json.loads(stripped.decode('utf-8'))
                if not isinstance(data, dict):
                    return
                needs_keyframe = False
                if ws is not None and "frame_ack" in data:
                    if bool(data["frame_ack"]):
                        self._client_ack_capable.add(ws)
                    else:
                        self._client_ack_capable.discard(ws)
                        self._client_unacked_frames.pop(ws, None)
                        self._client_last_frame_sent_ts.pop(ws, None)
                        self._client_credit_waiting.discard(ws)

                if ws is not None and "stream_enabled" in data:
                    if bool(data["stream_enabled"]):
                        self._stream_paused_clients.discard(ws)
                        self.screen_pipeline.force_keyframe = True
                        needs_keyframe = True
                    else:
                        self._stream_paused_clients.add(ws)
                        needs_keyframe = False

                if bool(data.get("snapshot")):
                    # Snapshot requests must never mutate active stream target_res, ABR, or global quality.
                    max_w = _safe_int(data.get("max_width")) or _safe_int(data.get("width")) or 640
                    max_h = _safe_int(data.get("max_height")) or _safe_int(data.get("height")) or 360
                    snap_q = _safe_int(data.get("quality"))
                    if snap_q is None:
                        snap_q = 55
                    max_w = max(160, min(2560, max_w))
                    max_h = max(90, min(1440, max_h))
                    snap_q = max(15, min(95, snap_q))
                    if ws is not None:
                        if self.abr_manager is not None and normalize_client_caps is not None:
                            snap_caps = normalize_client_caps(data)
                            if ws in self._stream_paused_clients and snap_caps.stream_enabled is None:
                                snap_caps = NormalizedClientCaps(
                                    cap_v=snap_caps.cap_v,
                                    frame_envelope=snap_caps.frame_envelope,
                                    dirty_rects=snap_caps.dirty_rects,
                                    codecs=snap_caps.codecs,
                                    chroma=snap_caps.chroma,
                                    quality_mode=snap_caps.quality_mode,
                                    width=snap_caps.width,
                                    height=snap_caps.height,
                                    max_width=snap_caps.max_width,
                                    max_height=snap_caps.max_height,
                                    quality=snap_caps.quality,
                                    fps=snap_caps.fps,
                                    stream_enabled=False,
                                    frame_ack=snap_caps.frame_ack,
                                    monitor=snap_caps.monitor,
                                    snapshot=True,
                                )
                            self.abr_manager.apply_viewport_caps(ws, snap_caps)
                        loop = asyncio.get_running_loop()
                        snap_exec = (
                            getattr(self.screen_pipeline, "_snapshot_executor", None)
                            or (self.screen_pipeline.executor if self.screen_pipeline.is_running else None)
                        )
                        try:
                            snap_bytes = await loop.run_in_executor(
                                snap_exec,
                                self.screen_pipeline.capture_snapshot,
                                max_w,
                                max_h,
                                snap_q,
                            )
                        except RuntimeError:
                            snap_bytes = self.screen_pipeline.capture_snapshot(max_w, max_h, snap_q)
                        if snap_bytes:
                            await self._send_encrypted_or_plain(ws, OP_FRAME, snap_bytes)
                    if needs_keyframe and ws is not None and ws not in self._stream_paused_clients:
                        self._clients_need_keyframe.add(ws)
                        self._clients_explicit_sync.add(ws)
                        self._wake_stream()
                    return

                caps = normalize_client_caps(data) if normalize_client_caps is not None else None
                if ws is not None and self.abr_manager is not None and caps is not None:
                    existing = self.abr_manager.get_profile(ws)
                    # Preserve prior v2 negotiation flags when a partial slider JSON omits them
                    if existing.cap_v >= 2 and "cap_v" not in data and "frame_envelope" not in data:
                        caps = NormalizedClientCaps(
                            cap_v=existing.cap_v,
                            frame_envelope=existing.frame_envelope,
                            dirty_rects=caps.dirty_rects if "dirty_rects" in data else existing.dirty_rects,
                            codecs=caps.codecs if "codecs" in data else existing.codecs,
                            chroma=caps.chroma if "chroma" in data else existing.chroma,
                            quality_mode=caps.quality_mode if "quality_mode" in data else existing.quality_mode,
                            width=caps.width,
                            height=caps.height,
                            max_width=caps.max_width,
                            max_height=caps.max_height,
                            quality=caps.quality,
                            fps=caps.fps,
                            stream_enabled=caps.stream_enabled if "stream_enabled" in data else (False if ws in self._stream_paused_clients else None),
                            frame_ack=caps.frame_ack,
                            monitor=caps.monitor,
                            snapshot=False,
                        )
                    elif ws in self._stream_paused_clients and "stream_enabled" not in data:
                        caps = NormalizedClientCaps(
                            cap_v=caps.cap_v,
                            frame_envelope=caps.frame_envelope,
                            dirty_rects=caps.dirty_rects,
                            codecs=caps.codecs,
                            chroma=caps.chroma,
                            quality_mode=caps.quality_mode,
                            width=caps.width,
                            height=caps.height,
                            max_width=caps.max_width,
                            max_height=caps.max_height,
                            quality=caps.quality,
                            fps=caps.fps,
                            stream_enabled=False,
                            frame_ack=caps.frame_ack,
                            monitor=caps.monitor,
                            snapshot=False,
                        )

                    self.abr_manager.apply_viewport_caps(ws, caps)
                    if caps.monitor is not None:
                        self._switch_active_monitor(caps.monitor)
                        needs_keyframe = True
                    if any(k in data for k in ("width", "height", "max_width", "max_height", "quality", "fps", "cap_v", "frame_envelope", "dirty_rects", "codecs", "chroma", "quality_mode", "stream_enabled")):
                        needs_keyframe = True
                        if ws not in self._stream_paused_clients:
                            live_clients = [
                                c for c in self.authenticated_clients
                                if self._is_client_ready_for_stream(c)
                            ]
                            if ws not in live_clients:
                                live_clients.append(ws)
                            eff = self.abr_manager.compute_effective_target(
                                live_clients,
                                h264_available=(
                                    self.screen_pipeline.is_h264_available_nonblocking()
                                    if hasattr(self.screen_pipeline, "is_h264_available_nonblocking")
                                    else self.screen_pipeline.is_h264_available()
                                ),
                                webp_available=self.screen_pipeline.is_webp_supported(),
                            )
                            if eff.active_client_count > 0:
                                self.screen_pipeline.set_target_resolution(eff.width, eff.height)
                                self.screen_pipeline.set_quality(eff.quality)
                                self.target_fps = eff.fps
                                self.screen_pipeline.set_target_fps(eff.fps)
                else:
                    cap_w = _safe_int(data.get("max_width"))
                    cap_h = _safe_int(data.get("max_height"))
                    if "width" in data and "height" in data:
                        req_w = _safe_int(data.get("width"))
                        req_h = _safe_int(data.get("height"))
                        if req_w is not None and req_h is not None and req_w > 0 and req_h > 0:
                            if cap_w is not None and cap_w > 0:
                                req_w = min(req_w, cap_w)
                            if cap_h is not None and cap_h > 0:
                                req_h = min(req_h, cap_h)
                            self.screen_pipeline.set_target_resolution(req_w, req_h)
                            needs_keyframe = True
                    elif (cap_w is not None and cap_w > 0) or (cap_h is not None and cap_h > 0):
                        cur_w, cur_h = self.screen_pipeline.target_res
                        next_w = min(cur_w, cap_w) if (cap_w is not None and cap_w > 0) else cur_w
                        next_h = min(cur_h, cap_h) if (cap_h is not None and cap_h > 0) else cur_h
                        if (next_w, next_h) != (cur_w, cur_h):
                            self.screen_pipeline.set_target_resolution(next_w, next_h)
                            needs_keyframe = True
                    if "quality" in data:
                        req_q = _safe_int(data.get("quality"))
                        if req_q is not None:
                            self.screen_pipeline.set_quality(req_q)
                            needs_keyframe = True
                    if "monitor" in data:
                        req_mon = _safe_int(data.get("monitor"))
                        if req_mon is not None:
                            self._switch_active_monitor(req_mon)
                            needs_keyframe = True
                    if "fps" in data:
                        req_fps = _safe_int(data.get("fps"))
                        if req_fps is not None:
                            clamped_fps = max(5, min(120, req_fps))
                            self.target_fps = clamped_fps
                            self.screen_pipeline.set_target_fps(clamped_fps)
                if ws is not None and "stream_enabled" in data and not bool(data["stream_enabled"]):
                    needs_keyframe = False
                if needs_keyframe and ws is not None and ws not in self._stream_paused_clients:
                    self._clients_need_keyframe.add(ws)
                    self._clients_explicit_sync.add(ws)
                    self.screen_pipeline._h264_needs_idr = True
                self._wake_stream()
            elif len(payload) == 8:
                width, height = struct.unpack('!II', payload)
                self.screen_pipeline.set_target_resolution(width, height)
                if ws is not None and self.abr_manager is not None:
                    prof = self.abr_manager.get_profile(ws)
                    prof.target_width, prof.target_height = self.screen_pipeline.target_res
                if ws is not None and ws not in self._stream_paused_clients:
                    self._clients_need_keyframe.add(ws)
                    self._clients_explicit_sync.add(ws)
                    self.screen_pipeline._h264_needs_idr = True
                self._wake_stream()
        except Exception as e:
            logger.debug("Viewport resize decode error: %s", e)

    async def _process_display_enum(self, ws: WebSocketServerProtocol, payload: bytes, seq: int):
        """Opcode 0x0D: Enumerates monitors or switches active capture monitor."""
        try:
            switched = False
            if payload:
                stripped = payload.lstrip()
                if stripped.startswith(b'{'):
                    data = json.loads(stripped.decode('utf-8'))
                    if isinstance(data, dict):
                        mon_target = data.get("monitor", data.get("switch_to"))
                        if mon_target is not None:
                            self._switch_active_monitor(int(mon_target))
                            switched = True
                elif len(payload) == 1:
                    self._switch_active_monitor(payload[0])
                    switched = True
            monitors = self.multi_monitor.enumerate_monitors() if self.multi_monitor else [
                {"index": 1, "width": self.screen_pipeline.target_res[0], "height": self.screen_pipeline.target_res[1], "left": 0, "top": 0, "label": "Display 1"}
            ]
            self._cached_monitor_count = max(1, len(monitors))
            resp = json.dumps({"monitors": monitors, "active": self.screen_pipeline.monitor_index}).encode("utf-8")
            await self._send_encrypted_or_plain(
                ws, OP_DISPLAY_ENUM, resp
            )
            if switched:
                self._clients_need_keyframe.add(ws)
                self._clients_explicit_sync.add(ws)
                self._wake_stream()
        except Exception as exc:
            await self._send_error(ws, f"Display enumeration error: {exc}")

    # =================================================================
    # AI COMPANION STRUCTURED CONTROL, APP DISCOVERY & MEMORY SYNC (0x0F)
    # =================================================================
    async def _process_ai_control(self, ws: WebSocketServerProtocol, payload: bytes, seq: int):
        """
        Opcode 0x0F: Handles structured AI companion requests:
          - discover_apps: returns installed browsers, editors, terminals, media & utilities
          - launch_app: launches verified app or category default (returns needs_choice if ambiguous)
          - memory_get / memory_update: syncs durable per-PC ai_memory.json
          - capture_snapshot: returns single resized JPEG base64 frame for Vision AI
          - clipboard_read / clipboard_write: policy-gated Smart Clipboard RPC
          - health_snapshot: returns live CPU/RAM/disk/process anomalies & local LLM availability
        """
        req_id = ""
        action = ""
        try:
            if len(payload) > 262144:
                await self._send_encrypted_or_plain(
                    ws,
                    OP_AI_CONTROL,
                    json.dumps({"ok": False, "error": "OP_AI_CONTROL payload exceeds 256 KiB limit"}).encode("utf-8"),
                )
                return

            data = json.loads(payload.decode("utf-8"))
            if not isinstance(data, dict):
                return
            req_id = str(data.get("req_id") or "")[:64]
            action = str(data.get("action") or "").strip().lower()
            self._refresh_runtime_policies()
            loop = asyncio.get_running_loop()

            async def _reply(body: Dict[str, Any]):
                out = {"req_id": req_id, "action": action, **body}
                await self._send_encrypted_or_plain(
                    ws, OP_AI_CONTROL, json.dumps(out, ensure_ascii=False).encode("utf-8")
                )

            if action == "discover_apps":
                if discover_installed_apps is None:
                    await _reply({"ok": False, "error": "ai_host_companion module unavailable"})
                    return
                category = data.get("category")
                force_refresh = bool(data.get("force_refresh", False))
                apps = await loop.run_in_executor(
                    None,
                    lambda: discover_installed_apps(
                        category=str(category) if category else None,
                        force_refresh=force_refresh,
                    ),
                )
                mem = load_host_memory() if load_host_memory is not None else {}
                await _reply({
                    "ok": True,
                    "hostname": socket.gethostname(),
                    "os": platform.system().lower(),
                    "apps": apps,
                    "defaults": mem.get("defaults", {}),
                })
                return

            if action == "launch_app":
                if launch_verified_app is None:
                    await _reply({"ok": False, "error": "ai_host_companion module unavailable"})
                    return
                dry_run = bool(data.get("dry_run", False))
                if not dry_run and not self._is_client_input_allowed(ws):
                    await _reply({
                        "ok": False,
                        "blocked_by_view_only": True,
                        "error": "App launch blocked while host is in View-Only Mode or input is locked.",
                    })
                    return
                result = await loop.run_in_executor(
                    None,
                    lambda: launch_verified_app(
                        category=data.get("category"),
                        app_id=data.get("app_id"),
                        app_name=data.get("app_name"),
                        url=data.get("url"),
                        remember=bool(data.get("remember", False)),
                        dry_run=dry_run,
                    ),
                )
                await _reply(result)
                return

            if action == "memory_get":
                if load_host_memory is None:
                    await _reply({"ok": False, "error": "ai_host_companion module unavailable"})
                    return
                mem = await loop.run_in_executor(None, load_host_memory)
                resp: Dict[str, Any] = {"ok": True, "memory": mem, "hostname": socket.gethostname()}
                if bool(data.get("include_apps", False)) and discover_installed_apps is not None:
                    resp["apps"] = await loop.run_in_executor(None, discover_installed_apps)
                await _reply(resp)
                return

            if action == "memory_update":
                if update_host_memory is None:
                    await _reply({"ok": False, "error": "ai_host_companion module unavailable"})
                    return
                if not self._is_client_input_allowed(ws):
                    await _reply({
                        "ok": False,
                        "blocked_by_view_only": True,
                        "error": "Host memory update blocked while host is in View-Only Mode or input is locked.",
                    })
                    return
                patch = data.get("patch") if isinstance(data.get("patch"), dict) else data
                updated = await loop.run_in_executor(None, update_host_memory, patch)
                await _reply({"ok": True, "memory": updated, "hostname": socket.gethostname()})
                return

            if action == "capture_snapshot":
                def _safe_bound_int(raw_val: Any, default: int, lo: int, hi: int) -> int:
                    if raw_val is None or isinstance(raw_val, bool):
                        return default
                    try:
                        fval = float(raw_val)
                        if not math.isfinite(fval):
                            return default
                        return max(lo, min(hi, int(round(fval))))
                    except (TypeError, ValueError):
                        return default

                max_w = _safe_bound_int(data.get("max_width"), 1280, 320, 1920)
                max_h = _safe_bound_int(data.get("max_height"), 720, 180, 1080)
                snap_q = _safe_bound_int(data.get("quality"), 70, 25, 90)
                snap_exec = self.screen_pipeline.executor if self.screen_pipeline.is_running else None
                try:
                    snap_bytes = await loop.run_in_executor(
                        snap_exec,
                        self.screen_pipeline.capture_snapshot,
                        max_w,
                        max_h,
                        snap_q,
                    )
                except RuntimeError:
                    snap_bytes = self.screen_pipeline.capture_snapshot(max_w, max_h, snap_q)
                if not snap_bytes:
                    await _reply({"ok": False, "error": "Unable to capture desktop snapshot on host."})
                    return
                await _reply({
                    "ok": True,
                    "mime": "image/jpeg",
                    "image_base64": base64.b64encode(snap_bytes).decode("ascii"),
                    "bytes": len(snap_bytes),
                    "hostname": socket.gethostname(),
                })
                return

            if action == "clipboard_read":
                if not self.clipboard_sync_allowed:
                    await _reply({"ok": False, "error": "Clipboard sync is disabled by host security policy."})
                    return
                host_clip = ""
                paste_ok = False
                if pyperclip:
                    try:
                        host_clip = await loop.run_in_executor(None, pyperclip.paste)
                        paste_ok = True
                    except Exception:
                        paste_ok = False
                if not paste_ok and platform.system() == "Windows":
                    w32_clip = await loop.run_in_executor(None, _win32_clipboard_get)
                    if w32_clip is not None:
                        host_clip = w32_clip
                await _reply({"ok": True, "text": str(host_clip or "")[:131072]})
                return

            if action == "clipboard_write":
                if not self.clipboard_sync_allowed:
                    await _reply({"ok": False, "error": "Clipboard sync is disabled by host security policy."})
                    return
                if not self._is_client_input_allowed(ws):
                    await _reply({
                        "ok": False,
                        "blocked_by_view_only": True,
                        "error": "Clipboard write blocked while host is in View-Only Mode.",
                    })
                    return
                text = str(data.get("text") or "")[:131072]
                copied_ok = False
                if pyperclip:
                    try:
                        await loop.run_in_executor(None, pyperclip.copy, text)
                        copied_ok = True
                    except Exception:
                        copied_ok = False
                if not copied_ok and platform.system() == "Windows":
                    copied_ok = await loop.run_in_executor(None, _win32_clipboard_set, text)
                await _reply({"ok": bool(copied_ok), "chars": len(text), **({} if copied_ok else {"error": "Clipboard write failed"})})
                return

            if action == "health_snapshot":
                if collect_host_health_snapshot is None:
                    await _reply({"ok": False, "error": "ai_host_companion module unavailable"})
                    return
                health = await loop.run_in_executor(None, collect_host_health_snapshot)
                health["view_only_mode"] = bool(self.view_only_mode)
                health["ollama_bridge_enabled"] = bool(self.ollama_bridge_enabled)
                health["clipboard_sync_allowed"] = bool(self.clipboard_sync_allowed)
                await _reply({"ok": True, "health": health})
                return

            await _reply({"ok": False, "error": f"Unknown OP_AI_CONTROL action: {action}"})
        except Exception as exc:
            logger.error("OP_AI_CONTROL error (%s): %s", action, exc)
            try:
                await self._send_encrypted_or_plain(
                    ws,
                    OP_AI_CONTROL,
                    json.dumps({"req_id": req_id, "action": action, "ok": False, "error": str(exc)}).encode("utf-8"),
                )
            except Exception:
                pass

    # =================================================================
    # LOCAL OLLAMA / LM STUDIO AI STREAMING BRIDGE (0x0B)
    # =================================================================
    async def _process_ollama_query(self, ws: WebSocketServerProtocol, payload: bytes, seq: int):
        """
        Connects to local loopback Ollama (:11434) or LM Studio / llama.cpp (:1234/:8080)
        and streams tokens cleanly over OP_LLM_STREAM (0x0B) with bounded concurrency.
        Supports:
          - Legacy `{model, prompt}` -> Ollama `/api/generate`
          - `{action: "list_models", backend?, port?}` -> discovers local Ollama & LM Studio models
          - `{action: "chat", model, messages, backend?, port?, images?}` -> multi-turn chat streaming
        """
        import urllib.error
        import urllib.request
        from urllib.parse import urlparse

        class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, req, fp, code, msg, headers, newurl):  # type: ignore[override]
                raise urllib.error.HTTPError(req.full_url, code, "Redirects are disabled for loopback LLM bridge", headers, fp)

        loopback_opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({}),
            _NoRedirectHandler(),
        )
        if self._ollama_sem is None:
            self._ollama_sem = asyncio.Semaphore(2)
        req_id = ""
        try:
            async with self._ollama_sem:
                if len(payload) > 4 * 1024 * 1024:
                    await self._send_encrypted_or_plain(
                        ws, OP_LLM_STREAM, json.dumps({"error": "Prompt payload exceeds 4 MiB limit"}).encode("utf-8")
                    )
                    return
                req_data = json.loads(payload.decode('utf-8'))
                if not isinstance(req_data, dict):
                    return

                req_id = str(req_data.get("req_id") or "")[:64]
                action = str(req_data.get("action") or "generate").strip().lower()
                backend = str(req_data.get("backend") or "ollama").strip().lower()

                def _allowed_llm_ports() -> Set[int]:
                    ports: Set[int] = {11434, 1234, 8080}
                    cfg_port = self.config.get("ollama_port")
                    if isinstance(cfg_port, int) and not isinstance(cfg_port, bool) and 1024 <= cfg_port <= 65535:
                        ports.add(cfg_port)
                    env_host = (os.environ.get("OLLAMA_HOST") or "").strip()
                    if env_host:
                        try:
                            p_env = urlparse(env_host if "://" in env_host else f"http://{env_host}")
                            if (p_env.hostname or "").lower() in ("127.0.0.1", "localhost", "::1") and p_env.port:
                                ports.add(int(p_env.port))
                        except Exception:
                            pass
                    for raw_p_str in os.environ.get("AI_LLM_ALLOWED_PORTS", "").split(","):
                        raw_p_str = raw_p_str.strip()
                        if raw_p_str.isdigit():
                            p_val = int(raw_p_str)
                            if 1024 <= p_val <= 65535:
                                ports.add(p_val)
                    return ports

                allowed_llm_ports = _allowed_llm_ports()
                raw_req_port = req_data.get("port")
                if raw_req_port is not None:
                    if (
                        not isinstance(raw_req_port, int)
                        or isinstance(raw_req_port, bool)
                        or raw_req_port not in allowed_llm_ports
                    ):
                        await self._send_encrypted_or_plain(
                            ws,
                            OP_LLM_STREAM,
                            json.dumps({
                                "req_id": req_id,
                                "error": f"LLM bridge port {raw_req_port!r} is not in host allowlist {sorted(allowed_llm_ports)}",
                            }).encode("utf-8"),
                        )
                        return

                def _resolve_loopback_base(default_port: int) -> str:
                    raw_port = req_data.get("port")
                    if isinstance(raw_port, int) and not isinstance(raw_port, bool) and raw_port in allowed_llm_ports:
                        return f"http://127.0.0.1:{raw_port}"
                    if backend == "ollama":
                        env_base = (os.environ.get("OLLAMA_HOST") or f"http://127.0.0.1:{default_port}").rstrip("/")
                        parsed_url = urlparse(env_base)
                        if parsed_url.scheme in ("http", "https") and (parsed_url.hostname or "").lower() in ("127.0.0.1", "localhost", "::1"):
                            return env_base
                    return f"http://127.0.0.1:{default_port}"

                loop = asyncio.get_running_loop()
                was_auth = ws in self.authenticated_clients

                if action == "list_models":
                    def _discover_local_llms() -> Dict[str, Any]:
                        found: List[Dict[str, Any]] = []
                        # 1. Probe Ollama on loopback
                        ollama_base = _resolve_loopback_base(11434)
                        try:
                            with loopback_opener.open(f"{ollama_base}/api/tags", timeout=2.0) as resp:
                                parsed = json.loads(resp.read(1024 * 1024).decode("utf-8", errors="replace"))
                                for m in parsed.get("models") or []:
                                    mid = str(m.get("name") or m.get("model") or "").strip()
                                    if mid:
                                        found.append({
                                            "id": mid,
                                            "name": mid,
                                            "backend": "ollama",
                                            "port": urlparse(ollama_base).port or 11434,
                                            "size": m.get("size"),
                                        })
                        except Exception:
                            pass
                        # 2. Probe LM Studio / OpenAI-compatible local servers on allowlisted ports
                        probe_ports = [p for p in (1234, 8080) if p in allowed_llm_ports]
                        raw_p = req_data.get("port")
                        if isinstance(raw_p, int) and not isinstance(raw_p, bool) and raw_p in allowed_llm_ports and raw_p != 11434 and raw_p not in probe_ports:
                            probe_ports.insert(0, raw_p)
                        for p in probe_ports:
                            try:
                                with loopback_opener.open(f"http://127.0.0.1:{p}/v1/models", timeout=1.5) as resp:
                                    parsed = json.loads(resp.read(1024 * 1024).decode("utf-8", errors="replace"))
                                    for m in parsed.get("data") or []:
                                        mid = str(m.get("id") or "").strip()
                                        if mid:
                                            found.append({
                                                "id": mid,
                                                "name": mid,
                                                "backend": "lmstudio" if p == 1234 else "openai_local",
                                                "port": p,
                                            })
                            except Exception:
                                pass
                        return {"req_id": req_id, "action": "list_models", "models": found, "done": True}

                    discovered = await loop.run_in_executor(None, _discover_local_llms)
                    await self._send_encrypted_or_plain(
                        ws, OP_LLM_STREAM, json.dumps(discovered).encode("utf-8")
                    )
                    return

                model = str(req_data.get("model") or "qwen2.5-coder:latest").strip()
                if not re.fullmatch(r"[A-Za-z0-9._:/@-]{1,160}", model):
                    await self._send_encrypted_or_plain(
                        ws, OP_LLM_STREAM, json.dumps({"req_id": req_id, "error": "Invalid local LLM model identifier"}).encode("utf-8")
                    )
                    return

                if action == "chat":
                    raw_messages = req_data.get("messages")
                    if not isinstance(raw_messages, list) or len(raw_messages) == 0:
                        await self._send_encrypted_or_plain(
                            ws, OP_LLM_STREAM, json.dumps({"req_id": req_id, "error": "messages list is required for chat"}).encode("utf-8")
                        )
                        return

                    if backend in ("lmstudio", "llamacpp", "openai_local"):
                        base_url = _resolve_loopback_base(1234 if backend == "lmstudio" else 8080)
                        oai_msgs = []
                        for m in raw_messages[-24:]:
                            if not isinstance(m, dict):
                                continue
                            role = str(m.get("role") or "user")
                            if role not in ("system", "user", "assistant"):
                                role = "assistant" if role == "model" else "user"
                            content = str(m.get("content") or "")[:32768]
                            oai_msgs.append({"role": role, "content": content})
                        url = f"{base_url}/v1/chat/completions"
                        body = json.dumps({"model": model, "messages": oai_msgs, "stream": True}).encode("utf-8")
                        req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})

                        def sync_oai_stream():
                            total_streamed = 0
                            max_stream_bytes = 2 * 1024 * 1024
                            with loopback_opener.open(req, timeout=45.0) as resp:
                                while True:
                                    if not self.is_running or (was_auth and ws not in self.authenticated_clients):
                                        return
                                    raw_line = resp.readline(65536)
                                    if not raw_line:
                                        break
                                    line = raw_line.decode("utf-8", errors="replace").strip()
                                    if not line or not line.startswith("data:"):
                                        continue
                                    data_part = line[5:].strip()
                                    if data_part == "[DONE]":
                                        break
                                    try:
                                        chunk = json.loads(data_part)
                                        delta = chunk.get("choices", [{}])[0].get("delta", {}).get("content", "")
                                    except Exception:
                                        delta = ""
                                    if delta:
                                        tok_bytes = json.dumps({"req_id": req_id, "token": delta}).encode("utf-8") if req_id else delta.encode("utf-8")
                                        if total_streamed + len(tok_bytes) > max_stream_bytes:
                                            break
                                        total_streamed += len(tok_bytes)
                                        asyncio.run_coroutine_threadsafe(
                                            self._send_encrypted_or_plain(ws, OP_LLM_STREAM, tok_bytes),
                                            loop,
                                        ).result(timeout=5.0)
                            eof_payload = json.dumps({"req_id": req_id, "done": True}).encode("utf-8") if req_id else b'{"done":true}'
                            asyncio.run_coroutine_threadsafe(
                                self._send_encrypted_or_plain(ws, OP_LLM_STREAM, eof_payload),
                                loop,
                            ).result(timeout=5.0)

                        await loop.run_in_executor(None, sync_oai_stream)
                        return

                    # Ollama /api/chat with optional images
                    base_url = _resolve_loopback_base(11434)
                    ollama_msgs = []
                    for m in raw_messages[-24:]:
                        if not isinstance(m, dict):
                            continue
                        role = str(m.get("role") or "user")
                        if role not in ("system", "user", "assistant"):
                            role = "assistant" if role == "model" else "user"
                        entry: Dict[str, Any] = {"role": role, "content": str(m.get("content") or "")[:32768]}
                        if isinstance(m.get("images"), list) and m["images"]:
                            entry["images"] = [
                                str(img) for img in m["images"][:4]
                                if isinstance(img, str) and len(img) <= 2 * 1024 * 1024
                            ]
                        ollama_msgs.append(entry)
                    url = f"{base_url}/api/chat"
                    body = json.dumps({"model": model, "messages": ollama_msgs, "stream": True}).encode("utf-8")
                    req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})

                    def sync_ollama_chat():
                        total_streamed = 0
                        max_stream_bytes = 2 * 1024 * 1024
                        sent_done = False
                        with loopback_opener.open(req, timeout=45.0) as resp:
                            while True:
                                if not self.is_running or (was_auth and ws not in self.authenticated_clients):
                                    return
                                line = resp.readline(65536)
                                if not line:
                                    break
                                if not line.strip():
                                    continue
                                chunk = json.loads(line.decode("utf-8", errors="replace"))
                                token = (chunk.get("message") or {}).get("content", "")
                                if token:
                                    tok_bytes = json.dumps({"req_id": req_id, "token": token}).encode("utf-8") if req_id else token.encode("utf-8")
                                    if total_streamed + len(tok_bytes) > max_stream_bytes:
                                        break
                                    total_streamed += len(tok_bytes)
                                    asyncio.run_coroutine_threadsafe(
                                        self._send_encrypted_or_plain(ws, OP_LLM_STREAM, tok_bytes),
                                        loop,
                                    ).result(timeout=5.0)
                                if chunk.get("done", False):
                                    eof_payload = json.dumps({"req_id": req_id, "done": True}).encode("utf-8") if req_id else b'{"done":true}'
                                    asyncio.run_coroutine_threadsafe(
                                        self._send_encrypted_or_plain(ws, OP_LLM_STREAM, eof_payload),
                                        loop,
                                    ).result(timeout=5.0)
                                    sent_done = True
                                    break
                        if not sent_done and self.is_running and (not was_auth or ws in self.authenticated_clients):
                            eof_payload = json.dumps({"req_id": req_id, "done": True}).encode("utf-8") if req_id else b'{"done":true}'
                            asyncio.run_coroutine_threadsafe(
                                self._send_encrypted_or_plain(ws, OP_LLM_STREAM, eof_payload),
                                loop,
                            ).result(timeout=5.0)

                    await loop.run_in_executor(None, sync_ollama_chat)
                    return

                # Legacy single-prompt Ollama /api/generate path
                if len(payload) > 65536:
                    err_obj: Dict[str, Any] = {"error": "Prompt payload exceeds 64 KiB limit"}
                    if req_id:
                        err_obj["req_id"] = req_id
                    await self._send_encrypted_or_plain(ws, OP_LLM_STREAM, json.dumps(err_obj).encode("utf-8"))
                    return
                prompt = str(req_data.get("prompt") or "")
                if len(prompt.encode("utf-8", errors="replace")) > 32768:
                    err_obj2: Dict[str, Any] = {"error": "Prompt exceeds 32 KiB limit"}
                    if req_id:
                        err_obj2["req_id"] = req_id
                    await self._send_encrypted_or_plain(ws, OP_LLM_STREAM, json.dumps(err_obj2).encode("utf-8"))
                    return

                base_url = _resolve_loopback_base(11434)
                url = f"{base_url}/api/generate"
                body = json.dumps({"model": model, "prompt": prompt, "stream": True}).encode('utf-8')
                req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})

                def sync_stream():
                    total_streamed = 0
                    max_stream_bytes = 2 * 1024 * 1024  # 2 MiB output cap
                    sent_done = False
                    with loopback_opener.open(req, timeout=10.0) as resp:
                        while True:
                            if not self.is_running or (was_auth and ws not in self.authenticated_clients):
                                return
                            line = resp.readline(65536)
                            if not line:
                                break
                            if not line.strip():
                                continue
                            chunk = json.loads(line.decode('utf-8', errors='replace'))
                            token = chunk.get("response", "")
                            if token:
                                tok_bytes = token.encode('utf-8')
                                if total_streamed + len(tok_bytes) > max_stream_bytes:
                                    break
                                total_streamed += len(tok_bytes)
                                send_fut = asyncio.run_coroutine_threadsafe(
                                    self._send_encrypted_or_plain(
                                        ws, OP_LLM_STREAM, tok_bytes
                                    ),
                                    loop
                                )
                                send_fut.result(timeout=5.0)
                            if chunk.get("done", False):
                                eof_fut = asyncio.run_coroutine_threadsafe(
                                    self._send_encrypted_or_plain(
                                        ws, OP_LLM_STREAM, b'{"done":true}'
                                    ),
                                    loop
                                )
                                eof_fut.result(timeout=5.0)
                                sent_done = True
                                break
                    if not sent_done and self.is_running and (not was_auth or ws in self.authenticated_clients):
                        asyncio.run_coroutine_threadsafe(
                            self._send_encrypted_or_plain(ws, OP_LLM_STREAM, b'{"done":true}'),
                            loop,
                        ).result(timeout=5.0)

                await loop.run_in_executor(None, sync_stream)
        except Exception as e:
            err_body: Dict[str, Any] = {"error": f"Ollama local bridge error: {e}"}
            if req_id:
                err_body["req_id"] = req_id
            err_json = json.dumps(err_body).encode('utf-8')
            await self._send_encrypted_or_plain(
                ws, OP_LLM_STREAM, err_json
            )

    # =================================================================
    # STREAMING & HEARTBEAT BACKGROUND LOOPS
    # =================================================================
    @staticmethod
    def _is_workstation_locked() -> bool:
        """Fast Win32 desktop lock check with 64-bit safe HDESK bindings (zero kernel handle leaks)."""
        global _WIN_USER32_LOCK_BOUND
        if platform.system() != "Windows":
            return False
        try:
            u32 = ctypes.windll.user32
            if not _WIN_USER32_LOCK_BOUND:
                u32.OpenInputDesktop.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
                u32.OpenInputDesktop.restype = wintypes.HANDLE
                u32.CloseDesktop.argtypes = [wintypes.HANDLE]
                u32.CloseDesktop.restype = wintypes.BOOL
                _WIN_USER32_LOCK_BOUND = True
            h_desk = u32.OpenInputDesktop(0, False, 0x0001)
            if not h_desk:
                return True
            u32.CloseDesktop(h_desk)
            return False
        except Exception:
            return False

    def _get_capture_backend_label(self) -> str:
        dxgi_dup = getattr(self.screen_pipeline, "_dxgi_duplicator", None)
        if dxgi_dup is not None and getattr(dxgi_dup, "is_available", False):
            return "dxgi"
        dxgi_cam = getattr(self.screen_pipeline, "_dxgi_cam", None)
        if dxgi_cam is not None and not getattr(self.screen_pipeline, "_dxgi_disabled", False):
            return "dxgi"
        return "mss"

    def _get_encoder_telemetry_fields(self, *, nonblocking: bool = False) -> Tuple[Optional[str], str, List[str]]:
        h264_enc = getattr(self.screen_pipeline, "_h264_encoder", None)
        h264_avail = (
            self.screen_pipeline.is_h264_available_nonblocking()
            if nonblocking and hasattr(self.screen_pipeline, "is_h264_available_nonblocking")
            else self.screen_pipeline.is_h264_available()
        )
        hw_name: Optional[str] = None
        if h264_enc is not None:
            hw_name = getattr(h264_enc, "backend_name", None) or getattr(h264_enc, "encoder_name", None) or "media_foundation"
        elif h264_avail:
            hw_name = getattr(self.screen_pipeline, "_h264_backend_name", "") or "media_foundation"
        codecs: List[str] = []
        if h264_avail:
            codecs.append("h264")
        if self.screen_pipeline.is_webp_supported():
            codecs.append("webp")
        codecs.append("jpeg")
        active_codec = "h264" if (h264_enc is not None and h264_avail) else "jpeg"
        return hw_name, active_codec, codecs

    def _enqueue_client_frame(
        self,
        ws: WebSocketServerProtocol,
        payload: bytes,
        *,
        extra_flags: int = 0,
        is_keyframe: bool = False,
        is_settling: bool = False,
        is_dirty: bool = False,
        full_fallback_payload: Optional[bytes] = None,
    ) -> bool:
        """
        Enqueues into a 1-slot latest-frame-wins per-client mailbox:
        - Never cancels an in-flight ws.send() mid-frame.
        - Never lets a delta/dirty-rect frame overwrite an unsent keyframe or settling frame.
        - Guarantees delivery of the final frame before idle.
        """
        if not payload:
            return False

        prev = self._client_mailboxes.get(ws)
        new_item = (payload, int(extra_flags) & 0xFF, bool(is_keyframe), bool(is_settling), bool(is_dirty))

        flag_meta = FLAG_FRAME_META if FLAG_FRAME_META is not None else 0x10
        h264_codec_id = CODEC_H264_ANNEXB if CODEC_H264_ANNEXB is not None else 2
        if prev is not None:
            prev_payload, prev_flags, prev_kf, prev_settling, prev_dirty = prev
            if is_dirty and (prev_kf or prev_settling):
                if full_fallback_payload:
                    new_item = (
                        full_fallback_payload,
                        int(extra_flags) & 0xFF,
                        True,
                        prev_settling,
                        False,
                    )
                else:
                    # Preserve queued keyframe/settling frame rather than downgrading it to a delta.
                    return False
            elif (extra_flags & flag_meta) and prev_kf and not is_keyframe:
                # Preserve queued H.264 IDR keyframe if a P-frame arrives before IDR is sent.
                return False
            elif (
                (prev_flags & flag_meta)
                and not prev_kf
                and not prev_dirty
                and not is_keyframe
                and len(prev_payload) >= 1
                and (prev_payload[0] & 0x0F) == h264_codec_id
            ):
                # Dropping an unsent H.264 P-frame breaks the decoder's DPB reference chain;
                # request an immediate IDR so the client recovers cleanly without frame artifacts.
                self.screen_pipeline._h264_needs_idr = True
                self._clients_need_keyframe.add(ws)

        self._client_mailboxes[ws] = new_item
        ev = self._client_mailbox_events.get(ws)
        if ev is None:
            ev = asyncio.Event()
            self._client_mailbox_events[ws] = ev
        if ws not in self._client_ack_events:
            self._client_ack_events[ws] = asyncio.Event()

        task = self._client_sender_tasks.get(ws)
        if task is None or task.done():
            try:
                asyncio.get_running_loop()
                created = self._track_task(self._client_frame_sender_loop(ws))
                if isinstance(created, asyncio.Task):
                    self._client_sender_tasks[ws] = created
            except RuntimeError:
                pass
        ev.set()
        return True

    async def _client_frame_sender_loop(self, ws: WebSocketServerProtocol) -> None:
        """Dedicated per-client async frame sender consuming the 1-slot mailbox without mid-frame cancellation."""
        cur_task: Optional[asyncio.Task] = None
        try:
            cur_task = asyncio.current_task()
        except RuntimeError:
            cur_task = None

        try:
            last_drop_report = 0.0
            while self.is_running and ws in self.authenticated_clients:
                ev = self._client_mailbox_events.get(ws)
                if ev is None:
                    break
                if ws not in self._client_mailboxes:
                    ev.clear()
                    try:
                        await asyncio.wait_for(ev.wait(), timeout=1.0)
                    except asyncio.TimeoutError:
                        continue
                    continue

                pending = self._client_mailboxes.get(ws)
                if pending is None:
                    ev.clear()
                    continue

                payload_preview = pending[0]
                now_mono = time.monotonic()
                tr = getattr(ws, "transport", None)
                buf_bytes = 0
                if tr is not None and hasattr(tr, "get_write_buffer_size"):
                    try:
                        buf_bytes = int(tr.get_write_buffer_size() or 0)
                    except Exception:
                        buf_bytes = 0

                buf_limit = max(524_288, 2 * len(payload_preview))
                if buf_bytes > buf_limit:
                    stall_since = self._client_stall_since.setdefault(ws, now_mono)
                    if self.abr_manager is not None and (now_mono - last_drop_report) >= 0.25:
                        last_drop_report = now_mono
                        ctrl = self.abr_manager.get_controller(ws)
                        ctrl.last_write_buffer_bytes = buf_bytes
                        ctrl.on_frame_dropped("write_buffer", now_mono)
                    if (now_mono - stall_since) >= 6.0:
                        self.authenticated_clients.discard(ws)
                        self._schedule_ws_close_safe(ws, code=1001, reason="Video stream transport stalled")
                        break
                    await asyncio.sleep(0.015)
                    continue

                self._client_stall_since.pop(ws, None)

                ctrl = self.abr_manager.get_controller(ws) if self.abr_manager is not None else None
                unacked = self._client_unacked_frames.get(ws, 0)
                if ws in self._client_ack_capable:
                    credit_win = ctrl.credit_window(self.target_fps) if ctrl is not None else 2
                    if unacked >= credit_win:
                        last_sent = self._client_last_frame_sent_ts.get(ws, 0.0)
                        wait_rem = 0.35 - (now_mono - last_sent)
                        if wait_rem > 0.0:
                            self._client_credit_waiting.add(ws)
                            ack_ev = self._client_ack_events.get(ws)
                            if ack_ev is None:
                                ack_ev = asyncio.Event()
                                self._client_ack_events[ws] = ack_ev
                            ack_ev.clear()
                            if self._client_unacked_frames.get(ws, 0) >= credit_win:
                                try:
                                    await asyncio.wait_for(ack_ev.wait(), timeout=min(0.35, wait_rem))
                                except asyncio.TimeoutError:
                                    pass
                            continue
                        self._client_unacked_frames[ws] = 0
                        unacked = 0
                    self._client_credit_waiting.discard(ws)

                popped = self._client_mailboxes.pop(ws, None)
                if popped is None:
                    ev.clear()
                    continue
                if ws not in self._client_mailboxes:
                    ev.clear()

                payload, extra_flags, is_kf, _is_settling, is_dirty = popped
                if ws in self._client_ack_capable:
                    self._client_unacked_frames[ws] = self._client_unacked_frames.get(ws, 0) + 1
                    self._client_last_frame_sent_ts[ws] = time.monotonic()

                send_t0 = time.perf_counter()
                try:
                    sent_seq = await self._send_encrypted_or_plain(
                        ws, OP_FRAME, payload, extra_flags=extra_flags
                    )
                except asyncio.CancelledError:
                    raise
                except Exception:
                    self.authenticated_clients.discard(ws)
                    self._clients_need_keyframe.discard(ws)
                    self._clients_explicit_sync.discard(ws)
                    self._client_ack_capable.discard(ws)
                    self._client_unacked_frames.pop(ws, None)
                    self._client_last_frame_sent_ts.pop(ws, None)
                    self._client_credit_waiting.discard(ws)
                    self._schedule_ws_close_safe(ws, code=1001, reason="Video stream send error")
                    break

                send_ms = (time.perf_counter() - send_t0) * 1000.0
                if ctrl is not None:
                    ctrl.last_queue_depth = 1 if ws in self._client_mailboxes else 0
                    ctrl.on_frame_dispatched(
                        seq=sent_seq,
                        send_dt_ms=send_ms,
                        write_buffer_bytes=buf_bytes,
                        now_mono=time.monotonic(),
                    )
                self._client_frame_timeouts.pop(ws, None)
                if not is_dirty or is_kf:
                    self._clients_need_keyframe.discard(ws)
                    self._clients_explicit_sync.discard(ws)
        except asyncio.CancelledError:
            pass
        finally:
            if cur_task is not None and self._client_sender_tasks.get(ws) is cur_task:
                self._client_sender_tasks.pop(ws, None)

    async def _send_frame_guarded(self, ws: WebSocketServerProtocol, frame_bytes: bytes, extra_flags: int = 0) -> None:
        """Sends a single video frame without mid-frame cancellation, updating ABR/credit tracking."""
        self._client_frame_inflight.add(ws)
        send_t0 = time.perf_counter()
        try:
            sent_seq = await self._send_encrypted_or_plain(ws, OP_FRAME, frame_bytes, extra_flags=extra_flags)
            send_ms = (time.perf_counter() - send_t0) * 1000.0
            if self.abr_manager is not None:
                self.abr_manager.get_controller(ws).on_frame_dispatched(
                    seq=sent_seq,
                    send_dt_ms=send_ms,
                    now_mono=time.monotonic(),
                )
            self._client_frame_timeouts.pop(ws, None)
            self._clients_need_keyframe.discard(ws)
            self._clients_explicit_sync.discard(ws)
        except asyncio.TimeoutError:
            strikes = self._client_frame_timeouts.get(ws, 0) + 1
            self._client_frame_timeouts[ws] = strikes
            self._clients_need_keyframe.add(ws)
            if ws in self._client_ack_capable:
                self._client_unacked_frames[ws] = max(0, self._client_unacked_frames.get(ws, 0) - 1)
            if strikes >= 4:
                self._client_frame_timeouts.pop(ws, None)
                self.authenticated_clients.discard(ws)
                self._clients_need_keyframe.discard(ws)
                self._clients_explicit_sync.discard(ws)
                self._client_ack_capable.discard(ws)
                self._client_unacked_frames.pop(ws, None)
                self._client_last_frame_sent_ts.pop(ws, None)
                self._client_credit_waiting.discard(ws)
                try:
                    self._track_task(ws.close(code=1001, reason="Video stream send timeout"))
                except Exception:
                    pass
        except Exception:
            self._client_frame_timeouts.pop(ws, None)
            self.authenticated_clients.discard(ws)
            self._clients_need_keyframe.discard(ws)
            self._clients_explicit_sync.discard(ws)
            self._client_ack_capable.discard(ws)
            self._client_unacked_frames.pop(ws, None)
            self._client_last_frame_sent_ts.pop(ws, None)
            self._client_credit_waiting.discard(ws)
        finally:
            self._client_frame_inflight.discard(ws)

    def _dispatch_frame_to_clients(self, targets: List[WebSocketServerProtocol], frame_bytes: bytes, *, extra_flags: int = 0, is_keyframe: bool = True, is_settling: bool = False) -> int:
        dispatched = 0
        for ws in targets:
            if self._enqueue_client_frame(
                ws,
                frame_bytes,
                extra_flags=extra_flags,
                is_keyframe=is_keyframe,
                is_settling=is_settling,
                is_dirty=False,
            ):
                dispatched += 1
        return dispatched

    @staticmethod
    def _compute_stream_sleep_dt(consecutive_static: int, target_fps: int, work_dt: float) -> float:
        """Computes progressive backoff sleep preserving full FPS up to 120 FPS for active motion."""
        clamped_fps = max(5, min(120, int(target_fps or 60)))
        if consecutive_static < 10:
            return max(0.0, (1.0 / float(clamped_fps)) - max(0.0, float(work_dt)))
        if consecutive_static <= 20:
            return 0.04
        if consecutive_static <= 40:
            return 0.08
        return 0.16

    async def _screen_stream_loop(self):
        """Streams desktop frames via monotonic deadline pacing, DXGI/MSS capture, ABR, and heterogeneous encoding."""
        fps_window_start = time.perf_counter()
        fps_frame_count = 0
        idle_since: Optional[float] = None
        idle_buffers_released = False
        next_deadline: Optional[float] = None
        timer_acquired = False

        def _release_timer_if_held() -> None:
            nonlocal timer_acquired
            if timer_acquired and WinTimerPeriodGuard is not None:
                try:
                    WinTimerPeriodGuard.release_global()
                except Exception:
                    pass
                timer_acquired = False

        try:
            while self.is_running:
                self._refresh_runtime_policies_throttled(0.5)
                ready_clients = (
                    []
                    if self.is_paused
                    else [
                        ws for ws in list(self.authenticated_clients)
                        if self._is_client_ready_for_stream(ws)
                    ]
                )
                if not ready_clients:
                    _release_timer_if_held()
                    if hasattr(self.screen_pipeline, "pause_capture_thread"):
                        self.screen_pipeline.pause_capture_thread()
                    next_deadline = None
                    self.capture_fps = 0.0
                    if self.gui_state is not None:
                        self.gui_state.capture_fps = 0.0
                    fps_window_start = time.perf_counter()
                    fps_frame_count = 0
                    now_idle = time.monotonic()
                    if idle_since is None:
                        idle_since = now_idle
                        idle_buffers_released = False
                    elif not idle_buffers_released and (now_idle - idle_since) >= 15.0:
                        self.screen_pipeline.release_idle_buffers()
                        idle_buffers_released = True
                    ev = self._stream_wake_event
                    if ev is not None:
                        ev.clear()
                        try:
                            await asyncio.wait_for(ev.wait(), timeout=0.5)
                        except asyncio.TimeoutError:
                            pass
                    else:
                        await asyncio.sleep(0.5)
                    continue

                idle_since = None
                idle_buffers_released = False

                now_mono = time.monotonic()
                if (now_mono - self._lock_check_cache[0]) >= 0.5:
                    self._lock_check_cache = (now_mono, self._is_workstation_locked())
                if self._lock_check_cache[1]:
                    _release_timer_if_held()
                    if hasattr(self.screen_pipeline, "pause_capture_thread"):
                        self.screen_pipeline.pause_capture_thread()
                    next_deadline = None
                    self.capture_fps = 0.0
                    if self.gui_state is not None:
                        self.gui_state.capture_fps = 0.0
                    await asyncio.sleep(0.6)
                    continue

                if not timer_acquired and WinTimerPeriodGuard is not None:
                    try:
                        WinTimerPeriodGuard.acquire_global()
                        timer_acquired = True
                    except Exception:
                        pass

                ev = self._stream_wake_event
                if ev is not None:
                    ev.clear()

                has_legacy_stub = (
                    "_grab_and_compress" in self.screen_pipeline.__dict__
                    or "get_next_frame" in self.screen_pipeline.__dict__
                )
                eff_fps = max(5, min(120, int(getattr(self.screen_pipeline, "target_fps", self.target_fps) or 60)))

                if has_legacy_stub:
                    frame = await self.screen_pipeline.get_next_frame()
                    now_mono = time.monotonic()
                    if frame:
                        fps_frame_count += 1
                        now = time.perf_counter()
                        elapsed = now - fps_window_start
                        if elapsed >= 1.0:
                            self.capture_fps = round(fps_frame_count / elapsed, 1)
                            fps_window_start = now
                            fps_frame_count = 0
                            if self.gui_state is not None:
                                self.gui_state.capture_fps = self.capture_fps
                        if self.gui_state is not None:
                            with self.gui_state.lock:
                                self.gui_state.frames_broadcast += 1
                        self._dispatch_frame_to_clients(ready_clients, frame)
                    else:
                        now = time.perf_counter()
                        elapsed = now - fps_window_start
                        if elapsed >= 1.5:
                            self.capture_fps = round(fps_frame_count / elapsed, 1) if fps_frame_count > 0 else 0.0
                            fps_window_start = now
                            fps_frame_count = 0
                            if self.gui_state is not None:
                                self.gui_state.capture_fps = self.capture_fps
                        sync_targets = [
                            ws for ws in ready_clients
                            if ws in self._clients_need_keyframe
                            and (
                                ws in self._clients_explicit_sync
                                or (now_mono - self._client_auth_ts.get(ws, 0.0)) >= 0.15
                            )
                        ]
                        if sync_targets:
                            cached_frame = getattr(self.screen_pipeline, "_last_encoded_frame", None)
                            if cached_frame:
                                self._dispatch_frame_to_clients(sync_targets, cached_frame)
                            else:
                                self.screen_pipeline.force_keyframe = True
                                self.screen_pipeline.consecutive_static = 0
                else:
                    if hasattr(self.screen_pipeline, "start_capture_thread"):
                        self.screen_pipeline.start_capture_thread()

                    h264_avail = (
                        self.screen_pipeline.is_h264_available_nonblocking()
                        if hasattr(self.screen_pipeline, "is_h264_available_nonblocking")
                        else self.screen_pipeline.is_h264_available()
                    )
                    webp_avail = self.screen_pipeline.is_webp_supported()
                    h264_clients: List[WebSocketServerProtocol] = []
                    v2_img_clients: List[WebSocketServerProtocol] = []
                    legacy_clients: List[WebSocketServerProtocol] = []

                    if self.abr_manager is not None:
                        for cws in ready_clients:
                            prof = self.abr_manager.get_profile(cws)
                            if prof.frame_envelope:
                                wants_sharp_444 = (prof.quality_mode == "sharp" or prof.chroma == "444")
                                if h264_avail and "h264" in prof.codecs and not wants_sharp_444:
                                    h264_clients.append(cws)
                                else:
                                    v2_img_clients.append(cws)
                            else:
                                legacy_clients.append(cws)

                        h264_target = (
                            self.abr_manager.compute_effective_target(
                                h264_clients, h264_available=True, webp_available=webp_avail
                            )
                            if h264_clients
                            else None
                        )
                        v2_target = (
                            self.abr_manager.compute_effective_target(
                                v2_img_clients, h264_available=False, webp_available=webp_avail
                            )
                            if v2_img_clients
                            else None
                        )
                        legacy_target = (
                            self.abr_manager.compute_effective_target(
                                legacy_clients, h264_available=False, webp_available=False
                            )
                            if legacy_clients
                            else None
                        )
                        active_targets = [t for t in (h264_target, v2_target, legacy_target) if t is not None]
                        if active_targets:
                            eff_fps = max(5, min(120, max(t.fps for t in active_targets)))
                    else:
                        h264_target = None
                        v2_target = None
                        legacy_clients = ready_clients
                        legacy_target = EffectiveStreamTarget(
                            width=self.screen_pipeline.target_res[0],
                            height=self.screen_pipeline.target_res[1],
                            quality=self.screen_pipeline.jpeg_quality,
                            fps=eff_fps,
                            chroma_444=False,
                            codec_id=0,
                            use_frame_envelope=False,
                            use_dirty_rects=False,
                            active_client_count=len(ready_clients),
                            h264_bitrate_bps=8_000_000,
                        )

                    need_h264_kf = any(c in self._clients_need_keyframe for c in h264_clients)
                    need_v2_kf = any(c in self._clients_need_keyframe for c in v2_img_clients)
                    need_legacy_kf = any(c in self._clients_need_keyframe for c in legacy_clients)

                    bundle = await self.screen_pipeline.get_next_frame_bundle(
                        h264_target=h264_target,
                        v2_image_target=v2_target,
                        legacy_target=legacy_target,
                        need_h264_keyframe=need_h264_kf,
                        need_v2_keyframe=need_v2_kf,
                        need_legacy_keyframe=need_legacy_kf,
                    )
                    now_mono = time.monotonic()
                    if bundle.get("has_update"):
                        fps_frame_count += 1
                        now = time.perf_counter()
                        elapsed = now - fps_window_start
                        if elapsed >= 1.0:
                            self.capture_fps = round(fps_frame_count / elapsed, 1)
                            fps_window_start = now
                            fps_frame_count = 0
                            if self.gui_state is not None:
                                self.gui_state.capture_fps = self.capture_fps
                        if self.gui_state is not None:
                            with self.gui_state.lock:
                                self.gui_state.frames_broadcast += 1

                        flag_meta = FLAG_FRAME_META if FLAG_FRAME_META is not None else 0x10
                        h264_payload = bundle.get("h264_payload")
                        h264_is_kf = bool(bundle.get("h264_is_keyframe"))
                        v2_dirty = bundle.get("v2_dirty_payload")
                        v2_full = bundle.get("v2_full_payload")
                        v2_full_settling = bool(bundle.get("v2_full_is_settling"))
                        legacy_jpeg = bundle.get("legacy_jpeg")
                        is_settling = bool(bundle.get("is_settling"))

                        for cws in h264_clients:
                            if h264_payload:
                                self._enqueue_client_frame(
                                    cws,
                                    h264_payload,
                                    extra_flags=flag_meta,
                                    is_keyframe=h264_is_kf,
                                    is_settling=False,
                                    is_dirty=False,
                                )
                            elif v2_full:
                                self._enqueue_client_frame(
                                    cws,
                                    v2_full,
                                    extra_flags=flag_meta,
                                    is_keyframe=True,
                                    is_settling=v2_full_settling,
                                    is_dirty=False,
                                )

                        for cws in v2_img_clients:
                            wants_full = (
                                cws in self._clients_need_keyframe
                                or v2_dirty is None
                                or v2_full_settling
                            )
                            if wants_full and v2_full:
                                self._enqueue_client_frame(
                                    cws,
                                    v2_full,
                                    extra_flags=flag_meta,
                                    is_keyframe=True,
                                    is_settling=v2_full_settling,
                                    is_dirty=False,
                                )
                            elif v2_dirty:
                                self._enqueue_client_frame(
                                    cws,
                                    v2_dirty,
                                    extra_flags=flag_meta,
                                    is_keyframe=False,
                                    is_settling=False,
                                    is_dirty=True,
                                    full_fallback_payload=v2_full,
                                )

                        if legacy_jpeg and legacy_clients:
                            self._dispatch_frame_to_clients(
                                legacy_clients,
                                legacy_jpeg,
                                extra_flags=0,
                                is_keyframe=True,
                                is_settling=is_settling,
                            )
                    else:
                        now = time.perf_counter()
                        elapsed = now - fps_window_start
                        if elapsed >= 1.5:
                            self.capture_fps = round(fps_frame_count / elapsed, 1) if fps_frame_count > 0 else 0.0
                            fps_window_start = now
                            fps_frame_count = 0
                            if self.gui_state is not None:
                                self.gui_state.capture_fps = self.capture_fps

                        sync_targets = [
                            ws for ws in ready_clients
                            if ws in self._clients_need_keyframe
                            and (
                                ws in self._clients_explicit_sync
                                or (now_mono - self._client_auth_ts.get(ws, 0.0)) >= 0.15
                            )
                        ]
                        if sync_targets:
                            self.screen_pipeline.force_keyframe = True
                            self.screen_pipeline._h264_needs_idr = True
                            self.screen_pipeline.consecutive_static = 0

                if self.screen_pipeline.consecutive_static < 10:
                    period = 1.0 / float(eff_fps)
                    now_p = time.perf_counter()
                    if next_deadline is None:
                        next_deadline = now_p + period
                    else:
                        next_deadline += period
                    if (now_p - next_deadline) > (2.0 * period):
                        next_deadline = now_p
                    sleep_dt = max(0.0, next_deadline - now_p)
                else:
                    next_deadline = None
                    sleep_dt = self._compute_stream_sleep_dt(
                        self.screen_pipeline.consecutive_static,
                        eff_fps,
                        0.0,
                    )

                if sleep_dt <= 0.0 and self.screen_pipeline.consecutive_static < 10:
                    await asyncio.sleep(0)
                else:
                    ev = self._stream_wake_event
                    if ev is not None:
                        if not ev.is_set():
                            try:
                                await asyncio.wait_for(ev.wait(), timeout=sleep_dt)
                            except asyncio.TimeoutError:
                                pass
                    else:
                        await asyncio.sleep(sleep_dt)
        finally:
            _release_timer_if_held()
            if hasattr(self.screen_pipeline, "stop_capture_thread"):
                self.screen_pipeline.stop_capture_thread()

    def _get_primary_mac(self) -> str:
        local_ip = self._get_local_ip()
        now_mono = time.monotonic()
        cached_ts, cached_ip, cached_mac = self._cached_mac_entry
        if cached_ip == local_ip and (now_mono - cached_ts) < 30.0:
            return cached_mac
        mac_val = ""
        try:
            if psutil is not None:
                stats = psutil.net_if_stats()
                addrs = psutil.net_if_addrs()
                af_link = getattr(psutil, "AF_LINK", getattr(socket, "AF_PACKET", None))
                for if_name, if_addrs in addrs.items():
                    if if_name in stats and not stats[if_name].isup:
                        continue
                    has_local_ip = any(a.family == socket.AF_INET and a.address == local_ip for a in if_addrs)
                    if has_local_ip and af_link is not None:
                        for a in if_addrs:
                            if a.family == af_link and a.address:
                                cand = a.address.replace("-", ":").upper()
                                if cand not in ("00:00:00:00:00:00", "FF:FF:FF:FF:FF:FF"):
                                    mac_val = cand
                                    break
                    if mac_val:
                        break
        except Exception:
            pass
        self._cached_mac_entry = (now_mono, local_ip, mac_val)
        return mac_val

    def _get_advertised_capabilities(self, codecs: Optional[List[str]] = None) -> List[str]:
        if codecs is None:
            _, _, codecs = self._get_encoder_telemetry_fields(nonblocking=True)
        return [
            "frame_ack",
            "frame_ack_v2",
            "frame_envelope",
            "dirty_rects",
            "snapshot",
            "cursor_overlay",
            "udp_discovery",
            "x25519_aead",
            "op_hello",
            "op_update_trigger",
            "manifest_relay",
            "self_update_ab",
            *(["h264"] if "h264" in codecs else []),
            *(["webp"] if "webp" in codecs else []),
        ]

    async def _process_hello(self, ws: WebSocketServerProtocol, payload: bytes, seq: int) -> None:
        """OP_HELLO (0x10): Bidirectional app/protocol version & capability negotiation."""
        client_info: Dict[str, Any] = {}
        if payload:
            try:
                parsed = json.loads(payload.decode("utf-8", errors="replace"))
                if isinstance(parsed, dict):
                    client_info = parsed
                    self._client_caps[ws] = client_info
            except Exception:
                pass
        client_pv = client_info.get("protocol_version")
        compatible = True
        upgrade_required = False
        if isinstance(client_pv, int) and not isinstance(client_pv, bool):
            if client_pv < MIN_COMPATIBLE_PROTOCOL_VERSION:
                compatible = False
                upgrade_required = True
        resp = {
            "event": "HELLO",
            "app_version": AGENT_DISCOVERY_VERSION,
            "version": AGENT_DISCOVERY_VERSION,
            "protocol_version": APP_PROTOCOL_VERSION,
            "min_protocol_version": MIN_COMPATIBLE_PROTOCOL_VERSION,
            "min_compatible_client": MIN_COMPATIBLE_CLIENT_VERSION,
            "capabilities": self._get_advertised_capabilities(),
            "compatible": compatible,
            "upgrade_required": upgrade_required,
            "hostname": self._hostname,
            "os": self._os_name,
        }
        await self._send_encrypted_or_plain(ws, OP_HELLO, json.dumps(resp).encode("utf-8"), seq=seq)

    async def _process_update_trigger(self, ws: WebSocketServerProtocol, payload: bytes, seq: int) -> None:
        """OP_UPDATE_TRIGGER (0x11): Handles update status, manifest check/relay, and verified A/B self-update."""
        req_id = ""
        try:
            try:
                import self_updater as su_mod
            except ImportError:
                from agent import self_updater as su_mod  # type: ignore

            data = json.loads(payload.decode("utf-8", errors="replace")) if payload else {}
            if not isinstance(data, dict):
                data = {}
            req_id = str(data.get("req_id") or "")[:64]
            action = str(data.get("action") or "status").strip().lower()

            if action == "status":
                st = su_mod.get_update_status()
                resp = {
                    "event": "UPDATE_STATUS",
                    "req_id": req_id,
                    "app_version": AGENT_DISCOVERY_VERSION,
                    "protocol_version": APP_PROTOCOL_VERSION,
                    **st,
                }
                await self._send_encrypted_or_plain(ws, OP_UPDATE_TRIGGER, json.dumps(resp).encode("utf-8"), seq=seq)
                return

            if action == "relay_manifest":
                found = su_mod.find_local_release_manifest()
                if found is None:
                    resp = {
                        "event": "UPDATE_ERROR",
                        "req_id": req_id,
                        "error": "No signed local release manifest available to relay",
                    }
                else:
                    manifest_obj, sig_b64 = found
                    resp = {
                        "event": "MANIFEST_RELAY",
                        "req_id": req_id,
                        "manifest": manifest_obj,
                        "signature_b64": sig_b64,
                        "app_version": AGENT_DISCOVERY_VERSION,
                    }
                await self._send_encrypted_or_plain(ws, OP_UPDATE_TRIGGER, json.dumps(resp).encode("utf-8"), seq=seq)
                return

            if action in ("check", "apply"):
                manifest_obj = data.get("manifest") if isinstance(data.get("manifest"), dict) else None
                sig_b64 = str(data.get("signature_b64") or data.get("signature") or "").strip()
                manifest_url = str(data.get("manifest_url") or "").strip()
                sig_url = str(data.get("sig_url") or "").strip() or None

                if manifest_obj is None and manifest_url:
                    manifest_obj, sig_b64 = await asyncio.to_thread(
                        su_mod.fetch_and_verify_manifest,
                        manifest_url,
                        sig_url,
                    )
                elif manifest_obj is None:
                    found = su_mod.find_local_release_manifest()
                    if found is None:
                        raise ValueError("Missing manifest_url or signed manifest payload")
                    manifest_obj, sig_b64 = found
                else:
                    if not su_mod.verify_manifest_signature(manifest_obj, sig_b64):
                        raise ValueError("Ed25519 manifest signature verification failed")

                latest_ver = str(manifest_obj.get("version") or manifest_obj.get("tag") or "").lstrip("v")
                is_newer = su_mod.compare_semver(latest_ver, AGENT_DISCOVERY_VERSION) > 0

                if action == "check":
                    resp = {
                        "event": "UPDATE_AVAILABLE" if is_newer else "UPDATE_UP_TO_DATE",
                        "req_id": req_id,
                        "current_version": AGENT_DISCOVERY_VERSION,
                        "latest_version": latest_ver,
                        "update_available": is_newer,
                        "manifest": manifest_obj,
                        "signature_b64": sig_b64,
                    }
                    await self._send_encrypted_or_plain(ws, OP_UPDATE_TRIGGER, json.dumps(resp).encode("utf-8"), seq=seq)
                    return

                if not self._is_client_input_allowed(ws):
                    await self._send_encrypted_or_plain(
                        ws,
                        OP_UPDATE_TRIGGER,
                        json.dumps({"event": "UPDATE_ERROR", "req_id": req_id, "error": "Update apply blocked in View-Only Mode"}).encode("utf-8"),
                        seq=seq,
                    )
                    return

                if self.security_profile in ("strict", "zero_trust") and self.require_hitl_approval:
                    approved, _ = await self._request_hitl_approval(
                        ws,
                        f"apply-update {latest_ver}",
                        f"Host self-update to v{latest_ver} requested remotely",
                        seq=seq,
                        is_binary=True,
                    )
                    if not approved:
                        await self._send_encrypted_or_plain(
                            ws,
                            OP_UPDATE_TRIGGER,
                            json.dumps({"event": "UPDATE_ERROR", "req_id": req_id, "error": "Update rejected by HITL gate"}).encode("utf-8"),
                            seq=seq,
                        )
                        return

                local_art = data.get("local_artifact_path")
                stage_res = await asyncio.to_thread(
                    su_mod.stage_and_promote_update,
                    manifest_obj,
                    sig_b64,
                    local_artifact_path=Path(local_art) if local_art else None,
                )
                self._exit_code = int(stage_res.get("exit_code", su_mod.EXIT_CODE_APPLY_UPDATE))
                resp = {
                    "event": "UPDATE_APPLYING",
                    "req_id": req_id,
                    "version": stage_res["version"],
                    "exit_code": self._exit_code,
                }
                await self._send_encrypted_or_plain(ws, OP_UPDATE_TRIGGER, json.dumps(resp).encode("utf-8"), seq=seq)
                if not data.get("dry_run_no_exit"):
                    async def _delayed_stop() -> None:
                        await asyncio.sleep(0.15)
                        self.stop()
                    self._track_task(_delayed_stop())
                return

            await self._send_encrypted_or_plain(
                ws,
                OP_UPDATE_TRIGGER,
                json.dumps({"event": "UPDATE_ERROR", "req_id": req_id, "error": f"Unknown update action: {action}"}).encode("utf-8"),
                seq=seq,
            )
        except Exception as exc:
            await self._send_encrypted_or_plain(
                ws,
                OP_UPDATE_TRIGGER,
                json.dumps({"event": "UPDATE_ERROR", "req_id": req_id, "error": str(exc)}).encode("utf-8"),
                seq=seq,
            )

    def get_status_summary(self) -> Dict[str, Any]:
        """Returns a zero-secret runtime diagnostic snapshot (never includes PINs, tokens, or keys)."""
        eff_port = self._get_effective_ws_port()
        local_ip = self._get_local_ip()
        scheme = "wss" if self._tls_active else "ws"
        cap_backend = self._get_capture_backend_label()
        hw_enc_name, active_codec, codecs = self._get_encoder_telemetry_fields(nonblocking=True)
        jpeg_enc = "turbojpeg" if self.screen_pipeline.turbo is not None else "pillow"
        return {
            "hostname": self._hostname,
            "os": self._os_name,
            "version": AGENT_DISCOVERY_VERSION,
            "app_version": AGENT_DISCOVERY_VERSION,
            "protocol_version": APP_PROTOCOL_VERSION,
            "min_protocol_version": MIN_COMPATIBLE_PROTOCOL_VERSION,
            "min_compatible_client": MIN_COMPATIBLE_CLIENT_VERSION,
            "capabilities": self._get_advertised_capabilities(codecs),
            "is_running": self.is_running,
            "is_paused": self.is_paused,
            "is_locked": bool(self._lock_check_cache[1]),
            "workstation_locked": bool(self._lock_check_cache[1]),
            "local_ip": local_ip,
            "port": eff_port,
            "ws_uri": f"{scheme}://{local_ip}:{eff_port}",
            "tls_enabled": bool(self._tls_active),
            "discovery_udp_port": self._udp_discovery_port_bound,
            "mdns_active": bool(self.zeroconf is not None),
            "connected_clients": len(self.clients),
            "authenticated_clients": len(self.authenticated_clients),
            "capture_fps": self.capture_fps,
            "target_fps": self.target_fps,
            "jpeg_quality": self.screen_pipeline.jpeg_quality,
            "capture_backend": cap_backend,
            "jpeg_encoder": jpeg_enc,
            "hw_encoder": hw_enc_name,
            "active_codec": active_codec,
            "codecs": codecs,
            "active_monitor": self.screen_pipeline.monitor_index,
            "monitors_count": self._cached_monitor_count,
            "security_profile": self.security_profile,
            "view_only_mode": self.view_only_mode,
            "uptime_sec": int(max(0.0, time.time() - self._start_time)),
            "file_transfers": (
                self.file_writer.get_active_transfers_summary()
                if self.file_writer and hasattr(self.file_writer, "get_active_transfers_summary")
                else {"active_count": 0, "finalizing_count": 0, "bytes_written": 0, "bytes_expected": 0}
            ),
            "shield_metrics": self.chaos_shield.get_audit_metrics() if self.chaos_shield else {},
        }

    async def _telemetry_heartbeat_loop(self):
        """Periodically dispatches hardware CPU/RAM/Disk/FPS telemetry with monotonic seq."""
        idle_seconds = 0
        while self.is_running:
            await asyncio.sleep(2.0)
            if not self.authenticated_clients:
                try:
                    cpu_chk = psutil.cpu_percent(interval=None) if psutil else 0.0
                    if cpu_chk < 5.0:
                        idle_seconds += 2
                        if idle_seconds % 300 == 0:
                            logger.info("Smart Power Sentinel: Host idle for %ds (CPU: %.1f%%).", idle_seconds, cpu_chk)
                    else:
                        idle_seconds = 0
                except Exception:
                    pass
                continue

            idle_seconds = 0
            try:
                cpu = psutil.cpu_percent(interval=None) if psutil else 0.0
                cpu_cores = psutil.cpu_count(logical=True) if psutil else (os.cpu_count() or 1)
                if psutil:
                    vm = psutil.virtual_memory()
                    ram = round(float(vm.percent), 1)
                    ram_used_gb = round(float(vm.used) / (1024 ** 3), 2)
                    ram_total_gb = round(float(vm.total) / (1024 ** 3), 2)
                    now_disk_mono = time.monotonic()
                    if (now_disk_mono - self._disk_pct_cache[0]) >= 10.0 or self._disk_pct_cache[0] == 0.0:
                        try:
                            root_disk = os.path.abspath(os.sep)
                            disk_pct = round(float(psutil.disk_usage(root_disk).percent), 1)
                        except Exception:
                            disk_pct = 0.0
                        self._disk_pct_cache = (now_disk_mono, disk_pct)
                    else:
                        disk_pct = self._disk_pct_cache[1]
                else:
                    ram = 0.0
                    ram_used_gb = 0.0
                    ram_total_gb = 0.0
                    disk_pct = 0.0
                cap_backend = self._get_capture_backend_label()
                hw_enc_name, active_codec, codecs = self._get_encoder_telemetry_fields(nonblocking=True)
                jpeg_enc = "turbojpeg" if self.screen_pipeline.turbo is not None else "pillow"
                workstation_locked = bool(self._lock_check_cache[1])
                telemetry = {
                    "hostname": self._hostname,
                    "cpu_percent": round(float(cpu), 1),
                    "cpu_cores": int(cpu_cores or 1),
                    "ram_percent": ram,
                    "ram_used_gb": ram_used_gb,
                    "ram_total_gb": ram_total_gb,
                    "disk_percent": disk_pct,
                    "capture_fps": self.capture_fps,
                    "target_fps": self.target_fps,
                    "jpeg_quality": self.screen_pipeline.jpeg_quality,
                    "capture_backend": cap_backend,
                    "jpeg_encoder": jpeg_enc,
                    "os": self._os_name,
                    "version": AGENT_DISCOVERY_VERSION,
                    "app_version": AGENT_DISCOVERY_VERSION,
                    "protocol": "CST/3.0",
                    "protocol_version": APP_PROTOCOL_VERSION,
                    "min_protocol_version": MIN_COMPATIBLE_PROTOCOL_VERSION,
                    "min_compatible_client": MIN_COMPATIBLE_CLIENT_VERSION,
                    "local_ip": self._get_local_ip(),
                    "mac": self._get_primary_mac(),
                    "port": self._get_effective_ws_port(),
                    "tls_enabled": bool(self._tls_active),
                    "security_profile": self.security_profile,
                    "uptime_sec": int(max(0.0, time.time() - self._start_time)),
                    "view_only_mode": self.view_only_mode,
                    "require_hitl_approval": self.require_hitl_approval,
                    "clipboard_sync_allowed": self.clipboard_sync_allowed,
                    "active_monitor": self.screen_pipeline.monitor_index,
                    "monitors_count": self._cached_monitor_count,
                    "is_locked": workstation_locked,
                    "workstation_locked": workstation_locked,
                    "is_paused": self.is_paused,
                    "connected_clients_count": len(self.authenticated_clients),
                    "capabilities": self._get_advertised_capabilities(codecs),
                    "stream_caps": {
                        "cap_v": PROTOCOL_V2_VERSION,
                        "codecs": codecs,
                        "dirty_rects": True,
                        "chroma_modes": ["auto", "420", "444"],
                        "max_fps": 120,
                        "max_width": 5120,
                        "max_height": 2160,
                        "capture_backend": cap_backend,
                        "hw_encoder": hw_enc_name,
                        "active_codec": active_codec,
                        "workstation_locked": workstation_locked,
                    },
                    "status": "paused" if self.is_paused else "ready",
                }
                payload = json.dumps(telemetry).encode('utf-8')
                clients_snapshot = list(self.authenticated_clients)
                if clients_snapshot:
                    results = await asyncio.gather(
                        *(
                            self._send_encrypted_or_plain(
                                ws, OP_TELEMETRY, payload
                            )
                            for ws in clients_snapshot
                        ),
                        return_exceptions=True
                    )
                    for ws, res in zip(clients_snapshot, results):
                        if isinstance(res, Exception):
                            self.authenticated_clients.discard(ws)
                            self.clients.discard(ws)
                            self._cleanup_client_stream_state(ws)
                            self._schedule_ws_close_safe(ws, code=1001, reason="Telemetry send failed")
            except Exception as e:
                logger.debug("Telemetry error: %s", e)

    async def _send_error(self, ws: WebSocketServerProtocol, msg: str):
        """Sends an OP_ERR frame to a client, encrypting if a vault session is established."""
        try:
            await self._send_encrypted_or_plain(
                ws, OP_ERR, msg.encode('utf-8')
            )
        except Exception:
            pass

    def _stop_tray_sync(self) -> None:
        """Signals system tray thread shutdown without racing icon creation."""
        self._tray_stop_event.set()
        with self._tray_lock:
            icon = self.tray_icon
            self.tray_icon = None
            tray_thread = self._tray_thread
            self._tray_thread = None
        if icon is not None:
            try:
                icon.stop()
            except Exception:
                pass
        if tray_thread is not None and tray_thread.is_alive() and threading.current_thread() is not tray_thread:
            tray_thread.join(timeout=1.0)

    def _close_vaults_and_approvals(self) -> None:
        """Resolves pending approvals and closes all client AEAD vaults safely."""
        for _, entry in list(self.pending_approvals.items()):
            fut = entry.get("future") if isinstance(entry, dict) else entry
            if fut and not fut.done():
                try:
                    fut.set_result(False)
                except Exception:
                    pass
        self.pending_approvals.clear()
        for v in list(self._client_vaults.values()):
            try:
                v.close()
            except Exception:
                pass
        self._client_vaults.clear()
        for pending in self._pending_pairings.values():
            if scrub_memory is not None and isinstance(pending[0], bytearray):
                scrub_memory(pending[0])
        self._pending_pairings.clear()
        self._client_secrets.clear()
        self._client_replay.clear()
        self._client_outbound_seq.clear()
        for task in list(self._client_sender_tasks.values()):
            if task is not None and not task.done():
                try:
                    task.cancel()
                except Exception:
                    pass
        self._client_sender_tasks.clear()
        self._client_mailboxes.clear()
        self._client_mailbox_events.clear()
        self._client_ack_events.clear()
        self._client_stall_since.clear()
        self._ws_crypto_locks.clear()
        self._ws_write_locks.clear()
        self._clients_need_keyframe.clear()
        self._clients_explicit_sync.clear()
        self._client_auth_ts.clear()
        self._client_frame_inflight.clear()
        self._client_frame_timeouts.clear()
        self._client_ack_capable.clear()
        self._client_unacked_frames.clear()
        self._client_last_frame_sent_ts.clear()
        self._client_credit_waiting.clear()
        if self.abr_manager is not None:
            for cid in list(getattr(self.abr_manager, "_profiles", {}).keys()):
                self.abr_manager.remove_client(cid)
        self._latest_abs_move = None
        self._abs_move_drain_task = None
        self._stream_paused_clients.clear()
        self.active_nonces.clear()

    def _close_sync_handles(self) -> None:
        """Releases file writers, executors, held mouse buttons, screen encoder thread pools, monitor handles, and job objects."""
        if self.file_writer:
            try:
                self.file_writer.abort_all()
            except Exception:
                pass
        for attr in ("_crypto_executor", "_input_executor"):
            exec_obj = getattr(self, attr, None)
            if exec_obj is not None:
                setattr(self, attr, None)
                try:
                    exec_obj.shutdown(wait=True, cancel_futures=True)
                except Exception:
                    pass
        # Drain any still-held mouse buttons after _input_executor finishes all in-flight tasks
        self._release_client_held_buttons(None)
        self.screen_pipeline.close()
        if self.multi_monitor:
            try:
                self.multi_monitor.close()
            except Exception:
                pass
        JOB_SUPERVISOR.close()

    async def _close_zeroconf_async(self) -> None:
        """Unregisters any active mDNS service and closes AsyncZeroconf sockets/timers."""
        zc = self.zeroconf
        info = self.service_info
        self.zeroconf = None
        self.service_info = None
        if zc is None:
            return
        if info is not None:
            try:
                await asyncio.wait_for(zc.async_unregister_service(info), timeout=2.0)
            except Exception:
                pass
        try:
            await asyncio.wait_for(zc.async_close(), timeout=2.0)
        except Exception:
            pass

    async def _cleanup_loop_resources_async(self) -> None:
        """Cancels background tasks, closes client sockets, awaits server close, and tears down mDNS/UDP."""
        self._cancel_post_auth_wake_handles()
        await self._close_udp_discovery_async()
        tasks = [
            t for t in (list(self._background_tasks) + list(self._background_task_set))
            if not t.done()
        ]
        self._background_tasks.clear()
        self._background_task_set.clear()
        for t in tasks:
            t.cancel()
        if tasks:
            try:
                await asyncio.wait_for(asyncio.gather(*tasks, return_exceptions=True), timeout=2.0)
            except Exception:
                pass

        clients = list(self.clients)
        self.clients.clear()
        self.authenticated_clients.clear()
        if clients:
            close_coros = [ws.close(code=1001, reason="Daemon shutting down") for ws in clients]
            try:
                await asyncio.wait_for(asyncio.gather(*close_coros, return_exceptions=True), timeout=1.5)
            except Exception:
                pass

        if self.chaos_shield is not None:
            try:
                await self.chaos_shield.shutdown()
            except Exception:
                for cid in list(self.chaos_shield.client_states.keys()):
                    try:
                        await self.chaos_shield.cleanup_and_scrub(cid, reason="Daemon shutting down")
                    except Exception:
                        pass

        self._close_vaults_and_approvals()

        server = self.server
        self.server = None
        if server is not None:
            try:
                server.close()
                await asyncio.wait_for(server.wait_closed(), timeout=2.0)
            except Exception:
                pass

        await self._close_zeroconf_async()

    async def async_stop(self) -> None:
        """Awaitable clean shutdown hook closing tasks, WebSockets, mDNS, tray, and hardware handles."""
        logger.info("Stopping AI NetController Host Agent Daemon (async)...")
        self.is_running = False
        self._wake_stream()
        self._stop_tray_sync()
        await self._cleanup_loop_resources_async()
        self._close_sync_handles()
        if self._owns_loop and self.loop and self.loop.is_running():
            self.loop.stop()

    def stop(self):
        """Clean shutdown hook closing background tasks, WebSockets, vaults, and hardware handles."""
        logger.info("Stopping AI NetController Host Agent Daemon...")
        self.is_running = False
        self._wake_stream()
        self._stop_tray_sync()

        def _cleanup_loop_resources_sync():
            self._cancel_post_auth_wake_handles()
            self._close_udp_discovery()
            for t in list(self._background_tasks) + list(self._background_task_set):
                if not t.done():
                    t.cancel()
            self._background_tasks.clear()
            self._background_task_set.clear()
            has_loop = self._has_running_event_loop()
            for ws in list(self.clients):
                self._schedule_ws_close_safe(ws, code=1001, reason="Daemon shutting down")
            self.clients.clear()
            self.authenticated_clients.clear()
            if self.chaos_shield is not None and hasattr(self.chaos_shield, "cancel_all_watchdogs_sync"):
                try:
                    self.chaos_shield.cancel_all_watchdogs_sync()
                except Exception:
                    pass
            self._close_vaults_and_approvals()
            server = self.server
            self.server = None
            if server:
                try:
                    server.close()
                except Exception:
                    pass
            if self.zeroconf is not None and has_loop:
                try:
                    self._track_task(self._close_zeroconf_async())
                except Exception:
                    pass
            if self._owns_loop and self.loop and self.loop.is_running():
                self.loop.stop()

        if self.loop and self.loop.is_running():
            if threading.get_ident() != self._loop_thread_id:
                try:
                    fut = asyncio.run_coroutine_threadsafe(self._cleanup_loop_resources_async(), self.loop)
                    fut.result(timeout=3.0)
                except Exception:
                    self.loop.call_soon_threadsafe(_cleanup_loop_resources_sync)
                self._close_sync_handles()
                if self._owns_loop and self.loop.is_running():
                    try:
                        self.loop.call_soon_threadsafe(self.loop.stop)
                    except Exception:
                        pass
                return
            _cleanup_loop_resources_sync()
            self._close_sync_handles()
            return

        _cleanup_loop_resources_sync()
        self._close_sync_handles()
        if self.zeroconf is not None:
            try:
                asyncio.get_running_loop()
            except RuntimeError:
                try:
                    asyncio.run(self._close_zeroconf_async())
                except Exception:
                    pass

# =====================================================================
# ENTRY POINT
# =====================================================================
def main():
    import multiprocessing
    multiprocessing.freeze_support()

    # CLI Command Flags: Installer, Uninstaller & Shortcut creation
    if "--install" in sys.argv or "--setup" in sys.argv:
        if show_install_dialog:
            show_install_dialog()
        sys.exit(0)

    if "--uninstall" in sys.argv:
        if show_uninstall_dialog:
            show_uninstall_dialog()
        elif perform_full_uninstall:
            res = perform_full_uninstall(interactive=False)
            print(res.get("message", "Uninstalled successfully."))
        sys.exit(0)

    if "--create-shortcut" in sys.argv:
        if create_desktop_shortcut:
            _, msg1 = create_desktop_shortcut()
            _, msg2 = create_start_menu_shortcut() if create_start_menu_shortcut else (False, "")
            print(f"Desktop shortcut: {msg1}")
            print(f"Start Menu shortcut: {msg2}")
        sys.exit(0)

    cli_host: Optional[str] = None
    cli_port: Optional[int] = None
    cli_health_file: Optional[str] = None
    argv = sys.argv[1:]
    for idx, arg in enumerate(argv):
        if arg == "--host" and idx + 1 < len(argv):
            cli_host = str(argv[idx + 1]).strip() or None
        elif arg == "--port" and idx + 1 < len(argv):
            try:
                p = int(argv[idx + 1])
                if 1 <= p <= 65535:
                    cli_port = p
            except ValueError:
                pass
        elif arg == "--health-file" and idx + 1 < len(argv):
            cli_health_file = str(argv[idx + 1]).strip() or None
        elif arg.startswith("--health-file="):
            cli_health_file = arg.split("=", 1)[1].strip() or None

    guard = None
    if SingleInstanceGuard:
        guard = SingleInstanceGuard()
        if not guard.acquire():
            logger.warning("Another instance of AI NetController Host Agent is already running. Existing window activated.")
            sys.exit(0)

    daemon = HostAgentDaemon(host=cli_host, port=cli_port, health_file=cli_health_file)

    if check_port_available:
        is_avail, port_msg = check_port_available(daemon.port, daemon.host)
        if not is_avail:
            logger.warning("Port pre-flight notice: %s", port_msg)

    try:
        if "--headless" not in sys.argv:
            try:
                from agent_gui import HostDaemonState, HostDaemonDesktopGUI, HAS_TKINTER
                if HAS_TKINTER:
                    gui_state = HostDaemonState(host=daemon.host, port=daemon.port)
                    daemon.gui_state = gui_state
                    daemon._owns_loop = True
                    daemon._sync_gui_state_on_attach()
                    gui_state.on_disconnect_callback = daemon.force_disconnect_client

                    def _run_ws_daemon():
                        loop = asyncio.new_event_loop()
                        asyncio.set_event_loop(loop)
                        try:
                            loop.run_until_complete(daemon.start())
                            loop.run_forever()
                        except Exception as exc:
                            logger.error("Async daemon loop error: %s", exc)
                        finally:
                            loop.close()

                    bg_thread = threading.Thread(target=_run_ws_daemon, daemon=True, name="AI_WsDaemonThread")
                    bg_thread.start()

                    gui = HostDaemonDesktopGUI(
                        state=gui_state,
                        on_disconnect_all=daemon.kill_all_tasks,
                        on_stop_daemon=daemon.stop,
                    )
                    gui.run()
                    return
            except Exception as e:
                logger.info("Desktop GUI fallback to console mode: %s", e)

        try:
            async def _run_headless():
                await daemon.start()
                while daemon.is_running:
                    await asyncio.sleep(1.0)
            asyncio.run(_run_headless())
        except (KeyboardInterrupt, SystemExit):
            daemon.stop()
            logger.info("Agent daemon terminated.")
    finally:
        if guard:
            guard.release()
    if getattr(daemon, "_exit_code", 0):
        sys.exit(int(daemon._exit_code))

if __name__ == "__main__":
    main()
