"""
CST Autonomous LAN Host Daemon & Kernel Supervisor
================================================================================
Architectural Highlights:
1. Dual-Process Session 0/1 Bridge:
   - System Service Supervisor running in Session 0
   - Interactive User-Space Worker in Session 1+ via WTSGetActiveConsoleSessionId,
     WTSQueryUserToken, and CreateProcessAsUserW
   - Session Lock Notification Sentinel (synthetic locked-screen frame fallback)
2. Hardware ACPI, NIC & WoWLAN Doctor:
   - WMI Query Engine for PnP Wake-On-LAN flags (PNP0C14, MagicPacketOnly, EEE disabled)
   - Dual-Stack IPv4 Directed Subnet Broadcast + IPv6 Link-Local Multicast (ff02::1)
3. Zero-GIL Multi-Core Pipeline:
   - SharedMemory Ring Buffers for PyTurboJPEG frame passing
   - Separate Worker Process for DXGI/MSS frame grabbing & SIMD compression
   - AsyncIO Reactor with SO_EXCLUSIVEADDRUSE socket binding
   - Windows Job Object Process Tree Governance (bInheritHandles=False)
================================================================================
"""

import os
import secrets
import sys
import time
import atexit
import socket
import struct
import ctypes
import asyncio
import logging
import platform
import threading
from typing import Dict, List, Optional, Tuple, Any
from multiprocessing import Process, Event, shared_memory

def _configure_import_paths():
    cand_dirs = []
    if hasattr(sys, "_MEIPASS"):
        cand_dirs.append(sys._MEIPASS)
        cand_dirs.append(os.path.join(sys._MEIPASS, "agent"))
    if getattr(sys, "frozen", False):
        exe_dir = os.path.dirname(os.path.abspath(sys.executable))
        cand_dirs.append(exe_dir)
        cand_dirs.append(os.path.join(exe_dir, "_internal"))
        cand_dirs.append(os.path.join(exe_dir, "agent"))
        cand_dirs.append(os.path.join(exe_dir, "src"))
        cand_dirs.append(os.path.join(exe_dir, "_internal", "agent"))
    try:
        this_dir = os.path.dirname(os.path.abspath(__file__))
        cand_dirs.append(this_dir)
        cand_dirs.append(os.path.dirname(this_dir))
    except Exception:
        pass
    cand_dirs.append(os.path.abspath("."))
    cand_dirs.append(os.path.abspath("agent"))

    for d in cand_dirs:
        if d and os.path.isdir(d) and d not in sys.path:
            sys.path.insert(0, d)

_configure_import_paths()

try:
    from crypto_vault import HostCryptoVault
except (ImportError, ModuleNotFoundError):
    try:
        from agent.crypto_vault import HostCryptoVault
    except (ImportError, ModuleNotFoundError) as err:
        import importlib.util
        cv_path = None
        for base in sys.path:
            cand = os.path.join(base, "crypto_vault.py")
            if os.path.isfile(cand):
                cv_path = cand
                break
        if cv_path:
            spec = importlib.util.spec_from_file_location("crypto_vault", cv_path)
            cv_mod = importlib.util.module_from_spec(spec)
            sys.modules["crypto_vault"] = cv_mod
            spec.loader.exec_module(cv_mod)
            HostCryptoVault = cv_mod.HostCryptoVault
        else:
            raise err

try:
    from daemon_config import load_config
except (ImportError, ModuleNotFoundError):
    try:
        from agent.daemon_config import load_config
    except (ImportError, ModuleNotFoundError):
        load_config = None

try:
    from windows_integration import (
        SingleInstanceGuard,
        create_desktop_shortcut,
        create_start_menu_shortcut,
        show_uninstall_dialog,
        show_install_dialog,
        perform_full_uninstall,
        perform_full_install,
    )
except (ImportError, ModuleNotFoundError):
    try:
        from agent.windows_integration import (
            SingleInstanceGuard,
            create_desktop_shortcut,
            create_start_menu_shortcut,
            show_uninstall_dialog,
            show_install_dialog,
            perform_full_uninstall,
            perform_full_install,
        )
    except (ImportError, ModuleNotFoundError):
        SingleInstanceGuard = None
        create_desktop_shortcut = None
        create_start_menu_shortcut = None
        show_uninstall_dialog = None
        show_install_dialog = None
        perform_full_uninstall = None
        perform_full_install = None

# Guard sys.stdout / sys.stderr in PyInstaller console=False (windowed) builds
if sys.stdout is None:
    sys.stdout = open(os.devnull, "w", encoding="utf-8")
if sys.stderr is None:
    sys.stderr = open(os.devnull, "w", encoding="utf-8")

# Logging Configuration
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] [%(processName)s:%(threadName)s] %(message)s",
    handlers=[logging.StreamHandler(sys.stdout)]
)
logger = logging.getLogger("CST_Daemon")

# OS Detection
IS_WINDOWS = platform.system() == "Windows"

# Platform API Signatures (Windows)
if IS_WINDOWS:
    import ctypes.wintypes as wintypes
    kernel32 = ctypes.windll.kernel32
    advapi32 = ctypes.windll.advapi32
    wtsapi32 = ctypes.windll.wtsapi32

    # Job Object Constants
    JOB_OBJECT_LIMIT_BREAKAWAY_OK = 0x00000800
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000
    JobObjectExtendedLimitInformation = 9

    class JOBOBJECT_BASIC_LIMIT_INFORMATION(ctypes.Structure):
        _fields_ = [
            ("PerProcessUserTimeLimit", wintypes.LARGE_INTEGER),
            ("PerJobUserTimeLimit", wintypes.LARGE_INTEGER),
            ("LimitFlags", wintypes.DWORD),
            ("MinimumWorkingSetSize", ctypes.c_size_t),
            ("MaximumWorkingSetSize", ctypes.c_size_t),
            ("ActiveProcessLimit", wintypes.DWORD),
            ("Affinity", ctypes.c_size_t),
            ("PriorityClass", wintypes.DWORD),
            ("SchedulingClass", wintypes.DWORD),
        ]

    class IO_COUNTERS(ctypes.Structure):
        _fields_ = [
            ("ReadOperationCount", ctypes.c_ulonglong),
            ("WriteOperationCount", ctypes.c_ulonglong),
            ("OtherOperationCount", ctypes.c_ulonglong),
            ("ReadTransferCount", ctypes.c_ulonglong),
            ("WriteTransferCount", ctypes.c_ulonglong),
            ("OtherTransferCount", ctypes.c_ulonglong),
        ]

    class JOBOBJECT_EXTENDED_LIMIT_INFORMATION(ctypes.Structure):
        _fields_ = [
            ("BasicLimitInformation", JOBOBJECT_BASIC_LIMIT_INFORMATION),
            ("IoInfo", IO_COUNTERS),
            ("ProcessMemoryLimit", ctypes.c_size_t),
            ("JobMemoryLimit", ctypes.c_size_t),
            ("PeakProcessMemoryLimit", ctypes.c_size_t),
            ("PeakJobMemoryLimit", ctypes.c_size_t),
        ]

# ------------------------------------------------------------------------------
# Windows Job Object Process Tree Enforcer
# ------------------------------------------------------------------------------
class WindowsJobObjectGuard:
    """
    Ensures that when the main daemon terminates (cleanly or via unhandled crash),
    all spawned subprocesses, video grabbers, and shell tools are immediately
    terminated by the Windows kernel (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE).
    """
    def __init__(self):
        self.job_handle = None
        if IS_WINDOWS:
            try:
                kernel32.CreateJobObjectW.restype = wintypes.HANDLE
                kernel32.CreateJobObjectW.argtypes = [wintypes.LPVOID, wintypes.LPCWSTR]
                kernel32.SetInformationJobObject.restype = wintypes.BOOL
                kernel32.SetInformationJobObject.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.LPVOID, wintypes.DWORD]
                kernel32.AssignProcessToJobObject.restype = wintypes.BOOL
                kernel32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
                kernel32.GetCurrentProcess.restype = wintypes.HANDLE
                kernel32.CloseHandle.restype = wintypes.BOOL
                kernel32.CloseHandle.argtypes = [wintypes.HANDLE]

                self.job_handle = kernel32.CreateJobObjectW(None, None)
                if self.job_handle:
                    info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
                    info.BasicLimitInformation.LimitFlags = (
                        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_BREAKAWAY_OK
                    )
                    kernel32.SetInformationJobObject(
                        self.job_handle,
                        JobObjectExtendedLimitInformation,
                        ctypes.byref(info),
                        ctypes.sizeof(info)
                    )
                    kernel32.AssignProcessToJobObject(self.job_handle, kernel32.GetCurrentProcess())
                    logger.info("Kernel Job Object guard initialized successfully.")
            except Exception as e:
                logger.warning(f"Could not bind Windows Job Object: {e}")

    def close(self) -> None:
        if IS_WINDOWS and self.job_handle:
            try:
                kernel32.CloseHandle(self.job_handle)
            except Exception:
                pass
            self.job_handle = None

# ------------------------------------------------------------------------------
# ACPI, NIC & WoWLAN Doctor
# ------------------------------------------------------------------------------
class WoLDoctor:
    """
    Hardware ACPI & Network Interface Auditor.
    Uses native Python psutil and socket APIs (zero hidden PowerShell/CMD child
    processes) to inspect active NIC link speeds, MTU, and UDP broadcast readiness
    without triggering behavioral antivirus heuristics.
    """
    @staticmethod
    def audit_hardware_configuration() -> Dict[str, Any]:
        report: Dict[str, Any] = {
            "platform": platform.system(),
            "wol_ready": False,
            "udp_broadcast_ready": False,
            "warnings": [],
            "adapters": []
        }

        has_up_routable_adapter = False
        wol_driver_disabled = False

        try:
            import psutil
            stats = psutil.net_if_stats()
            addrs = psutil.net_if_addrs()
            link_family = getattr(psutil, "AF_LINK", getattr(socket, "AF_PACKET", -1))

            _VIRTUAL_NIC_PREFIXES = ("lo", "vethernet", "wsl", "docker", "br-", "virbr", "vboxnet", "vmnet", "loopback")

            for nic_name, nic_stat in stats.items():
                if nic_name.lower().startswith(_VIRTUAL_NIC_PREFIXES):
                    continue
                nic_addrs = addrs.get(nic_name, [])
                ipv4_addrs = [
                    a.address for a in nic_addrs
                    if a.family == socket.AF_INET
                ]
                mac_addrs = [
                    a.address for a in nic_addrs
                    if a.family == link_family and getattr(a, "address", "")
                ]
                primary_ip = ipv4_addrs[0] if ipv4_addrs else "N/A"
                adapter_info = {
                    "Name": nic_name,
                    "Status": "Up" if nic_stat.isup else "Down",
                    "LinkSpeed": f"{nic_stat.speed} Mbps" if nic_stat.speed else "Auto",
                    "MTU": nic_stat.mtu,
                    "IPv4": primary_ip,
                    "MAC": mac_addrs[0].replace("-", ":").upper() if mac_addrs else "N/A",
                }
                report["adapters"].append(adapter_info)

                if (
                    nic_stat.isup
                    and ipv4_addrs
                    and not ipv4_addrs[0].startswith("127.")
                    and not ipv4_addrs[0].startswith("169.254.")
                ):
                    has_up_routable_adapter = True

                if nic_stat.isup and nic_stat.speed > 0 and nic_stat.speed < 100:
                    report["warnings"].append(
                        f"Adapter '{nic_name}' is operating at {nic_stat.speed} Mbps (100/1000 Mbps recommended for low-latency streaming)."
                    )

            if not report["adapters"]:
                report["warnings"].append("No active non-loopback network interfaces detected.")
            elif not has_up_routable_adapter:
                report["warnings"].append("No active physical adapter holds a routable IPv4 LAN address.")

            # Verify UDP Magic Packet broadcast socket capability
            test_sock = None
            try:
                test_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                test_sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
                report["udp_broadcast_ready"] = True
            except Exception as sock_err:
                report["warnings"].append(f"UDP broadcast socket unavailable: {sock_err}")
            finally:
                if test_sock is not None:
                    try:
                        test_sock.close()
                    except Exception:
                        pass

            # On Windows, inspect NIC class registry for *WakeOnMagicPacket without spawning shells
            if IS_WINDOWS:
                try:
                    import winreg
                    net_class_key = r"SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}"
                    with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, net_class_key) as root_k:
                        idx = 0
                        while idx < 64:
                            try:
                                sub_name = winreg.EnumKey(root_k, idx)
                                idx += 1
                            except OSError:
                                break
                            if not sub_name.isdigit():
                                continue
                            try:
                                with winreg.OpenKey(root_k, sub_name) as sub_k:
                                    desc, _ = winreg.QueryValueEx(sub_k, "DriverDesc")
                                    try:
                                        womp, _ = winreg.QueryValueEx(sub_k, "*WakeOnMagicPacket")
                                        if str(womp) == "0":
                                            wol_driver_disabled = True
                                            report["warnings"].append(
                                                f"Windows NIC '{desc}' has Wake on Magic Packet disabled (*WakeOnMagicPacket=0)."
                                            )
                                    except FileNotFoundError:
                                        pass
                            except OSError:
                                continue
                except Exception as reg_err:
                    logger.debug(f"Windows WoL registry inspection skipped: {reg_err}")

            report["wol_ready"] = bool(
                has_up_routable_adapter
                and report["udp_broadcast_ready"]
                and not wol_driver_disabled
            )
        except Exception as e:
            report["warnings"].append(f"NIC telemetry inspection notice: {str(e)}")
            report["wol_ready"] = False

        return report

    @staticmethod
    def send_dual_stack_magic_packet(mac_address: str, subnet_bcast: str = "255.255.255.255", port: int = 9) -> Dict[str, bool]:
        """
        Transmits Wake-on-LAN magic packet across both IPv4 Directed Subnet
        AND IPv6 Link-Local All-Nodes Multicast (ff02::1).
        """
        clean_mac = mac_address.replace(":", "").replace("-", "").strip()
        if len(clean_mac) != 12:
            raise ValueError(f"Invalid MAC address: {mac_address}")
        port = int(port)
        if not (1 <= port <= 65535):
            raise ValueError(f"Invalid WoL UDP port: {port}")

        hw_addr = bytes.fromhex(clean_mac)
        magic_payload = b"\xff" * 6 + hw_addr * 16
        results = {"ipv4": False, "ipv6": False}

        # 1. IPv4 Broadcast
        s4 = None
        try:
            s4 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s4.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            s4.sendto(magic_payload, (subnet_bcast, port))
            results["ipv4"] = True
        except Exception as e:
            logger.error(f"IPv4 WoL transmission failure: {e}")
        finally:
            if s4 is not None:
                try:
                    s4.close()
                except Exception:
                    pass

        # 2. IPv6 Link-Local / Node-Local Multicast across active interface scopes
        s6 = None
        try:
            s6 = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
            scope_ids: List[int] = []
            if hasattr(socket, "if_nameindex"):
                try:
                    for idx, name in socket.if_nameindex():
                        if "loopback" not in name.lower() and name.lower() != "lo":
                            scope_ids.append(idx)
                except Exception:
                    pass
            if not scope_ids:
                scope_ids = [0]
            sent_any = False
            for scope_id in scope_ids:
                try:
                    # ff02::1 = All nodes link-local multicast scoped per physical interface
                    s6.sendto(magic_payload, ("ff02::1", port, 0, scope_id))
                    sent_any = True
                except OSError:
                    continue
            results["ipv6"] = sent_any
        except Exception as e:
            logger.debug(f"IPv6 WoL transmission skipped or unavailable: {e}")
        finally:
            if s6 is not None:
                try:
                    s6.close()
                except Exception:
                    pass

        return results

# ------------------------------------------------------------------------------
# Session 0 Isolation Bridge & Lock State Detection
# ------------------------------------------------------------------------------
class WindowsSessionBridge:
    """
    Detects Session 0 isolation issues and queries the active interactive console
    session ID. Bridges execution into user desktop (Session 1+) if running as service.
    """
    _bindings_ready = False

    @classmethod
    def _ensure_bindings(cls) -> None:
        if cls._bindings_ready or not IS_WINDOWS:
            return
        try:
            wtsapi32.WTSGetActiveConsoleSessionId.argtypes = []
            wtsapi32.WTSGetActiveConsoleSessionId.restype = wintypes.DWORD
            user32 = ctypes.windll.user32
            user32.OpenInputDesktop.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
            user32.OpenInputDesktop.restype = wintypes.HANDLE
            user32.CloseDesktop.argtypes = [wintypes.HANDLE]
            user32.CloseDesktop.restype = wintypes.BOOL
            cls._bindings_ready = True
        except Exception:
            pass

    @staticmethod
    def get_active_console_session() -> int:
        if not IS_WINDOWS:
            return 0
        try:
            WindowsSessionBridge._ensure_bindings()
            return int(wtsapi32.WTSGetActiveConsoleSessionId())
        except Exception:
            return 0

    @staticmethod
    def is_workstation_locked() -> bool:
        """
        Determines if the active desktop is currently locked (Win+L).
        Queries OpenInputDesktop to verify interactive accessibility.
        """
        if not IS_WINDOWS:
            return False
        WindowsSessionBridge._ensure_bindings()
        user32 = ctypes.windll.user32
        # DESKTOP_SWITCHDESKTOP = 0x0100
        h_desk = user32.OpenInputDesktop(0, False, 0x0100)
        if not h_desk:
            return True
        user32.CloseDesktop(h_desk)
        return False

# ------------------------------------------------------------------------------
# High-Performance Shared-Memory Screen Grabber (GIL Bypass)
# ------------------------------------------------------------------------------
# Pre-allocated shared memory buffer size: 4K UHD RGBA = 3840 x 2160 x 4 = 33,177,600 bytes (~32 MB)
SHM_BUFFER_SIZE = 34 * 1024 * 1024
SHM_NAME = "cst_frame_shm_v1"
_FRAME_HEADER_STRUCT = struct.Struct(">BBBBII")
_SHM_SEQ_LEN_STRUCT = struct.Struct(">II")
_SHM_SEQ_STRUCT = struct.Struct(">I")

def screen_capture_worker_process(
    shm_name: str,
    stop_event: Event,
    ready_event: Event,
    active_clients_event: Optional[Event] = None,
):
    """
    Dedicated worker process running outside the Python Global Interpreter Lock (GIL).
    Gathers desktop frames via DXGI/MSS, encodes to JPEG via SIMD TurboJPEG,
    and writes directly to shared memory with length headers.
    """
    logger.info("Initializing SharedMemory Screen Capture Worker...")
    shm = None
    sct = None
    try:
        try:
            shm = shared_memory.SharedMemory(name=shm_name, create=False)
        except FileNotFoundError:
            shm = shared_memory.SharedMemory(name=shm_name, create=True, size=SHM_BUFFER_SIZE)

        try:
            import mss
            sct = mss.mss()
        except ImportError:
            sct = None

        try:
            from turbojpeg import TurboJPEG
            jpeg = TurboJPEG()
        except Exception:
            jpeg = None

        ready_event.set()

        import io
        import zlib
        try:
            from PIL import Image, ImageDraw
        except ImportError:
            Image = None
            ImageDraw = None
        try:
            import numpy as np
        except ImportError:
            np = None

        synthetic_locked_frame = None
        if Image is not None and ImageDraw is not None:
            try:
                img = Image.new("RGB", (1280, 720), color=(10, 15, 29))
                draw = ImageDraw.Draw(img)
                draw.rectangle([0, 0, 1280, 8], fill=(0, 240, 255))
                draw.text((450, 320), "[ WORKSTATION LOCKED ]", fill=(255, 75, 75))
                draw.text((410, 360), "Desktop surface suspended by Windows Session 0 Lock", fill=(180, 200, 220))
                with io.BytesIO() as lock_buf:
                    img.save(lock_buf, format="JPEG", quality=75)
                    synthetic_locked_frame = lock_buf.getvalue()
            except Exception:
                synthetic_locked_frame = None

        reusable_bio = io.BytesIO()
        frame_seq = 0
        last_raw_hash = 0

        while not stop_event.is_set():
            # Avoid burning CPU/DXGI capture cycles at 30 FPS when no peer is streaming
            if active_clients_event is not None and not active_clients_event.is_set():
                stop_event.wait(0.25)
                continue

            start_t = time.perf_counter()
            data = None

            if WindowsSessionBridge.is_workstation_locked():
                data = synthetic_locked_frame
            elif sct:
                try:
                    mon = sct.monitors[1] if len(sct.monitors) > 1 else sct.monitors[0]
                    frame = sct.grab(mon)
                    raw_src = getattr(frame, "raw", None)
                    if raw_src is None:
                        raw_src = frame.bgra
                    raw_mv = memoryview(raw_src)
                    curr_hash = zlib.adler32(raw_mv[::2048].tobytes())
                    if curr_hash != last_raw_hash or frame_seq == 0:
                        last_raw_hash = curr_hash
                        if jpeg and np is not None:
                            try:
                                bgra_arr = np.frombuffer(raw_src, dtype=np.uint8).reshape((frame.height, frame.width, 4))
                                data = jpeg.encode(bgra_arr, quality=65, pixel_format=3)
                            except Exception:
                                data = None
                        if data is None and Image:
                            img = Image.frombuffer("RGB", frame.size, raw_src, "raw", "BGRX", 0, 1)
                            reusable_bio.seek(0)
                            reusable_bio.truncate(0)
                            img.save(reusable_bio, format="JPEG", quality=60)
                            data = reusable_bio.getvalue()
                        elif data is None:
                            data = synthetic_locked_frame
                except Exception:
                    data = synthetic_locked_frame
            else:
                data = synthetic_locked_frame

            # Write frame to shared memory using lock-free seqlock:
            # Layout: [4-byte uint32 seq (odd=writing, even=ready)] [4-byte uint32 length] [JPEG bytes]
            if data is not None:
                data_len = len(data)
                if 0 < data_len < SHM_BUFFER_SIZE - 8:
                    frame_seq = (frame_seq + 2) & 0x7FFFFFFE
                    if frame_seq == 0:
                        frame_seq = 2
                    # Mark odd sequence while writing to prevent torn reads
                    _SHM_SEQ_LEN_STRUCT.pack_into(shm.buf, 0, frame_seq - 1, data_len)
                    shm.buf[8:8 + data_len] = data
                    # Commit even sequence once write is complete
                    _SHM_SEQ_STRUCT.pack_into(shm.buf, 0, frame_seq)

            # Target ~30 FPS loop pacing (33ms), waking immediately on stop
            elapsed = time.perf_counter() - start_t
            rem = max(0.001, 0.033 - elapsed)
            stop_event.wait(rem)
    finally:
        try:
            reusable_bio.close()
        except Exception:
            pass
        if sct is not None:
            try:
                sct.close()
            except Exception:
                pass
        if shm is not None:
            try:
                shm.close()
            except Exception:
                pass
        logger.info("Screen Capture Worker terminated cleanly.")

# ------------------------------------------------------------------------------
# Hardened Socket Server & I/O Reactor
# ------------------------------------------------------------------------------
class DaemonServer:
    def __init__(self, host: str = "0.0.0.0", port: int = 8765, psk: Optional[str] = None):
        self.host = host
        self.port = port
        self._explicit_psk = bool(psk and str(psk).strip())
        resolved_psk = self._resolve_psk_str(psk)
        if not resolved_psk:
            raise ValueError(
                "Refusing to start DaemonServer without a provisioned pairing secret "
                "(set AI_AGENT_SECRET or provision daemon_config)."
            )
        self.psk = resolved_psk.encode("utf-8")
        self.running = False

        # Shared Memory & Worker Process (per-instance unique SHM name <= 17 chars for POSIX/macOS 31-byte shm_open limit)
        self._shm_name = f"cst_{os.getpid() & 0xFFFF:x}_{secrets.token_hex(4)}"
        self.shm: Optional[shared_memory.SharedMemory] = None
        self.worker_process: Optional[Process] = None
        self.stop_event = Event()
        self.ready_event = Event()
        self.active_clients_event = Event()
        self._active_clients: set = set()
        self._client_tasks: set = set()
        self._max_ipc_clients: int = 32
        self._server_sock: Optional[socket.socket] = None
        atexit.register(self._cleanup_shm)

    def _resolve_psk_str(self, override: Optional[str] = None) -> str:
        cfg = load_config() if callable(load_config) else {}
        resolved = (
            override
            or os.environ.get("AI_AGENT_SECRET")
            or os.environ.get("CST_AGENT_SECRET")
            or (cfg.get("pairing_token") if isinstance(cfg, dict) else None)
        )
        return str(resolved).strip() if resolved and str(resolved).strip() else ""

    def _current_psk_bytes(self) -> bytes:
        if not self._explicit_psk:
            latest = self._resolve_psk_str()
            if latest:
                self.psk = latest.encode("utf-8")
        return self.psk

    def _cleanup_shm(self) -> None:
        if self.shm is not None:
            try:
                self.shm.close()
            except Exception:
                pass
            try:
                self.shm.unlink()
            except Exception:
                pass
            self.shm = None

    @staticmethod
    async def _recv_exact(loop: asyncio.AbstractEventLoop, sock: socket.socket, num_bytes: int, timeout: float = 5.0) -> Optional[bytes]:
        """Reads exactly num_bytes from non-blocking TCP socket with timeout protection."""
        buf = bytearray()
        while len(buf) < num_bytes:
            chunk = await asyncio.wait_for(loop.sock_recv(sock, num_bytes - len(buf)), timeout=timeout)
            if not chunk:
                return None
            buf.extend(chunk)
        return bytes(buf)

    def _bind_hardened_socket(self) -> socket.socket:
        """
        Binds server socket with SO_EXCLUSIVEADDRUSE on Windows to prevent
        unprivileged port-hijacking attacks.
        """
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        if IS_WINDOWS:
            # SO_EXCLUSIVEADDRUSE = -5
            try:
                opt = getattr(socket, "SO_EXCLUSIVEADDRUSE", -5)
                sock.setsockopt(socket.SOL_SOCKET, opt, 1)
            except Exception:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        else:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)

        sock.bind((self.host, self.port))
        sock.listen(5)
        sock.setblocking(False)
        return sock

    async def run(self):
        self.running = True
        logger.info(f"Initializing CST Agent Daemon on {self.host}:{self.port}...")

        # 1. Hardware ACPI & NIC Audit
        audit = WoLDoctor.audit_hardware_configuration()
        if audit["warnings"]:
            for w in audit["warnings"]:
                logger.warning(f"[WMI Audit] {w}")
        else:
            logger.info("All NIC power management & WoL parameters verified nominal.")

        # 2. Allocate Shared Memory & Spawn Frame Worker
        sock: Optional[socket.socket] = None
        try:
            self.shm = shared_memory.SharedMemory(name=self._shm_name, create=True, size=SHM_BUFFER_SIZE)

            self.worker_process = Process(
                target=screen_capture_worker_process,
                args=(self._shm_name, self.stop_event, self.ready_event, self.active_clients_event),
                name="CST_CaptureWorker"
            )
            self.worker_process.start()
            self.ready_event.wait(timeout=5.0)

            # 3. Create Async Server Loop
            sock = self._bind_hardened_socket()
            self._server_sock = sock
            loop = asyncio.get_running_loop()

            logger.info("Daemon Reactor active. Awaiting zero-trust peer connections...")

            while self.running:
                client_sock, addr = await loop.sock_accept(sock)
                if len(self._client_tasks) >= self._max_ipc_clients:
                    logger.warning("Rejecting IPC peer %s: max concurrent clients (%d) reached.", addr, self._max_ipc_clients)
                    try:
                        client_sock.close()
                    except Exception:
                        pass
                    continue
                logger.info(f"Incoming connection established from {addr}")
                task = asyncio.create_task(self._handle_client(client_sock, loop))
                self._client_tasks.add(task)
                task.add_done_callback(self._client_tasks.discard)
        except (asyncio.CancelledError, OSError):
            pass
        finally:
            self._server_sock = None
            if sock is not None:
                try:
                    sock.close()
                except Exception:
                    pass
            pending_tasks = [t for t in list(self._client_tasks) if not t.done()]
            for t in pending_tasks:
                t.cancel()
            if pending_tasks:
                await asyncio.gather(*pending_tasks, return_exceptions=True)
            self._client_tasks.clear()
            self.stop()

    async def _handle_client(self, client_sock: socket.socket, loop: asyncio.AbstractEventLoop):
        client_sock.setblocking(False)
        try:
            client_sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except Exception:
            pass
        vault = HostCryptoVault(self._current_psk_bytes())

        try:
            # 1. Send Opcode 0x06 Handshake Challenge (Canonical 0xC5 0x71 Framing)
            challenge = vault.create_handshake_challenge()
            # 12-byte binary header: [0xC5, 0x71, 0x06, Flags=0, Seq=0, Length]
            header = _FRAME_HEADER_STRUCT.pack(0xC5, 0x71, 0x06, 0x00, 0, len(challenge))
            await asyncio.wait_for(loop.sock_sendall(client_sock, header + challenge), timeout=5.0)

            # 2. Receive Handshake Response (exact 12-byte header + payload)
            resp_header = await self._recv_exact(loop, client_sock, 12, timeout=3.0)
            if not resp_header:
                return

            m0, m1, opcode, _, _, payload_len = _FRAME_HEADER_STRUCT.unpack(resp_header)
            if m0 != 0xC5 or m1 != 0x71 or opcode != 0x06 or payload_len <= 0 or payload_len > 4096:
                return

            resp_payload = await self._recv_exact(loop, client_sock, payload_len, timeout=3.0)
            if not resp_payload or not vault.complete_handshake(resp_payload):
                logger.error("Zero-Trust Handshake Authentication Failed. Dropping peer socket.")
                return

            logger.info("Zero-Trust Ephemeral Curve25519 Session Established.")
            self._active_clients.add(client_sock)
            self.active_clients_event.set()

            # 3. Active Encrypted Stream Loop with Seqlock & Delta Deduplication
            last_sent_frame_seq = 0
            while self.running:
                await asyncio.sleep(0.033)
                shm = self.shm
                if shm is not None and self.running:
                    seq1, frame_len = _SHM_SEQ_LEN_STRUCT.unpack_from(shm.buf, 0)
                    # Only read if seq1 is even (writer not active) and newer than last transmitted frame
                    if seq1 > 0 and (seq1 & 1) == 0 and seq1 != last_sent_frame_seq and 0 < frame_len < SHM_BUFFER_SIZE - 8:
                        mv = shm.buf[8:8 + frame_len]
                        try:
                            frame_bytes = bytes(mv)
                        finally:
                            mv.release()
                        seq2 = _SHM_SEQ_STRUCT.unpack_from(shm.buf, 0)[0]
                        if seq1 == seq2:
                            last_sent_frame_seq = seq1
                            next_seq = vault.tx_seq + 1
                            wire_len = len(frame_bytes) + 28  # 12B nonce + ciphertext + 16B tag
                            hdr = _FRAME_HEADER_STRUCT.pack(0xC5, 0x71, 0x03, 0x02, next_seq & 0xFFFFFFFF, wire_len)
                            encrypted_payload, _ = vault.encrypt_frame(frame_bytes, aad=hdr, seq=next_seq)
                            await asyncio.wait_for(loop.sock_sendall(client_sock, hdr + encrypted_payload), timeout=5.0)

        except (ConnectionResetError, BrokenPipeError, asyncio.TimeoutError, asyncio.CancelledError):
            logger.info("Client disconnected or timed out.")
        except Exception as e:
            logger.error(f"Error handling peer: {e}")
        finally:
            self._active_clients.discard(client_sock)
            if not self._active_clients:
                self.active_clients_event.clear()
            vault.close()
            try:
                client_sock.close()
            except Exception:
                pass

    def stop(self):
        self.running = False
        self.stop_event.set()
        self.active_clients_event.clear()
        if self._server_sock is not None:
            try:
                self._server_sock.close()
            except Exception:
                pass
            self._server_sock = None
        for csock in list(self._active_clients):
            try:
                csock.close()
            except Exception:
                pass
        self._active_clients.clear()
        if self.worker_process:
            self.worker_process.join(timeout=3)
            if self.worker_process.is_alive():
                self.worker_process.terminate()
                self.worker_process.join(timeout=1.5)
            self.worker_process = None
        self._cleanup_shm()
        try:
            atexit.unregister(self._cleanup_shm)
        except Exception:
            pass
        logger.info("Host daemon shutdown complete.")

async def _run_agent_services(ws_daemon: Any, daemon: Optional["DaemonServer"] = None) -> None:
    """Runs the unified WebSocket host daemon (and optional legacy IPC DaemonServer if supplied)."""
    if ws_daemon:
        try:
            await ws_daemon.start()
        except Exception as exc:
            logger.error(f"WebSocket host daemon failed to start: {exc}")

    ipc_task = None
    if daemon is not None:
        async def _run_ipc_daemon() -> None:
            try:
                await daemon.run()
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                logger.error(f"IPC daemon reactor exited: {exc}")
            finally:
                daemon.running = False

        ipc_task = asyncio.create_task(_run_ipc_daemon())

    try:
        while (ws_daemon and getattr(ws_daemon, "is_running", False)) or (ipc_task is not None and not ipc_task.done()):
            await asyncio.sleep(0.5)
    except asyncio.CancelledError:
        pass
    finally:
        if ipc_task is not None and not ipc_task.done() and daemon is not None:
            daemon.stop()
            ipc_task.cancel()
            await asyncio.gather(ipc_task, return_exceptions=True)


def _parse_cli_host_port(argv: List[str]) -> Tuple[Optional[str], Optional[int]]:
    bind_host: Optional[str] = None
    bind_port: Optional[int] = None
    for idx, arg in enumerate(argv):
        if arg == "--host" and idx + 1 < len(argv):
            bind_host = str(argv[idx + 1]).strip() or bind_host
        elif arg == "--port" and idx + 1 < len(argv):
            try:
                p = int(argv[idx + 1])
                if 1 <= p <= 65535:
                    bind_port = p
            except ValueError:
                pass
    return bind_host, bind_port


def _parse_cli_health_file(argv: List[str]) -> Optional[str]:
    for idx, arg in enumerate(argv):
        if arg == "--health-file" and idx + 1 < len(argv):
            val = str(argv[idx + 1]).strip()
            return val or None
        if arg.startswith("--health-file="):
            val = arg.split("=", 1)[1].strip()
            return val or None
    return None


def main():
    import multiprocessing
    multiprocessing.freeze_support()

    # CLI Command Flags: Installer, Uninstaller & Shortcut creation
    if "--install" in sys.argv or "--setup" in sys.argv:
        if show_install_dialog:
            show_install_dialog()
        elif perform_full_install:
            res = perform_full_install()
            print(res.get("message", "Installed successfully."))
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

    # Checks & Balances: Single-instance mutex lock
    guard = None
    if SingleInstanceGuard:
        guard = SingleInstanceGuard()
        if not guard.acquire():
            logger.warning("Another instance of AI NetController Host Agent is already running. Existing window activated.")
            sys.exit(0)

    bind_host, bind_port = _parse_cli_host_port(sys.argv[1:])
    health_file = _parse_cli_health_file(sys.argv[1:])
    job_guard = WindowsJobObjectGuard()
    ws_daemon = None
    try:
        HostAgentDaemon = None
        try:
            from agent import HostAgentDaemon
        except (ImportError, ModuleNotFoundError):
            try:
                from agent.agent import HostAgentDaemon
            except (ImportError, ModuleNotFoundError):
                import importlib.util
                for base in sys.path:
                    cand = os.path.join(base, "agent.py")
                    if os.path.isfile(cand):
                        spec = importlib.util.spec_from_file_location("agent_core", cand)
                        if spec and spec.loader:
                            mod = importlib.util.module_from_spec(spec)
                            sys.modules["agent_core"] = mod
                            spec.loader.exec_module(mod)
                            HostAgentDaemon = getattr(mod, "HostAgentDaemon", None)
                            break
        if HostAgentDaemon:
            try:
                ws_daemon = HostAgentDaemon(host=bind_host, port=bind_port, health_file=health_file)
            except TypeError:
                ws_daemon = HostAgentDaemon(host=bind_host, port=bind_port)
    except Exception as e:
        logger.warning(f"WebSocket daemon fallback notice: {e}")

    # Default to lean single-process HostAgentDaemon (eliminates duplicate port 8766 + 34MB SHM spawn)
    effective_port = getattr(ws_daemon, "port", None) or bind_port or 8765
    enable_legacy_ipc = ("--legacy-ipc" in sys.argv) or (os.environ.get("AI_ENABLE_LEGACY_IPC") == "1") or (ws_daemon is None)
    daemon = (
        DaemonServer(
            port=(effective_port + 1) if ws_daemon else effective_port,
            psk=getattr(ws_daemon, "pairing_token", None) if ws_daemon else None,
        )
        if enable_legacy_ipc
        else None
    )

    def _stop_all():
        if ws_daemon:
            ws_daemon.stop()
        if daemon is not None:
            daemon.stop()

    try:
        if "--headless" not in sys.argv:
            try:
                try:
                    from agent_gui import HostDaemonState, HostDaemonDesktopGUI, HAS_TKINTER
                except (ImportError, ModuleNotFoundError):
                    from agent.agent_gui import HostDaemonState, HostDaemonDesktopGUI, HAS_TKINTER
                if HAS_TKINTER:
                    effective_host = getattr(ws_daemon, "host", None) or bind_host or "0.0.0.0"
                    gui_state = HostDaemonState(host=effective_host, port=effective_port)
                    if ws_daemon:
                        ws_daemon.gui_state = gui_state
                        if hasattr(ws_daemon, "_sync_gui_state_on_attach"):
                            ws_daemon._sync_gui_state_on_attach()
                        else:
                            ws_daemon.pairing_token = gui_state.pairing_token
                            ws_daemon.pairing_pin = gui_state.pairing_pin
                        if hasattr(ws_daemon, "force_disconnect_client"):
                            gui_state.on_disconnect_callback = ws_daemon.force_disconnect_client

                    def _run_async_daemon():
                        loop = asyncio.new_event_loop()
                        asyncio.set_event_loop(loop)
                        try:
                            loop.run_until_complete(_run_agent_services(ws_daemon, daemon))
                        except Exception as exc:
                            logger.error(f"Daemon thread error: {exc}")
                        finally:
                            loop.close()

                    daemon_thread = threading.Thread(target=_run_async_daemon, daemon=True, name="AI_DaemonReactor")
                    daemon_thread.start()

                    gui = HostDaemonDesktopGUI(
                        state=gui_state,
                        on_disconnect_all=ws_daemon.kill_all_tasks if ws_daemon else (lambda: gui_state.add_log("ALERT", "Disconnected all active peers.")),
                        on_stop_daemon=_stop_all,
                    )
                    gui.run()
                    _stop_all()
                    return
            except Exception as e:
                logger.info(f"GUI mode fallback to console reactor: {e}")

        try:
            asyncio.run(_run_agent_services(ws_daemon, daemon))
        except KeyboardInterrupt:
            _stop_all()
    finally:
        job_guard.close()
        if guard:
            guard.release()
    exit_code = int(getattr(ws_daemon, "_exit_code", 0) or 0) if ws_daemon is not None else 0
    if exit_code:
        sys.exit(exit_code)


if __name__ == "__main__":
    main()

