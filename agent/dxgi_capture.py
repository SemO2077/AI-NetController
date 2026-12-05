"""
AI NetController — High-Speed Windows DXGI Desktop Duplication, Timer Precision & Dirty-Rect Engine
====================================================================================================
Provides in-process, zero-subprocess Windows capture & timing primitives:
  - `WinTimerPeriodGuard`: Ref-counted `winmm.timeBeginPeriod(1)` / `timeEndPeriod(1)`
    so `asyncio.sleep` / `time.sleep` achieves ~1ms precision instead of 15.625ms Windows ticks.
  - `DxgiDesktopDuplicator`: Pure `ctypes`/COM over `dxgi.dll` + `d3d11.dll` enumerating
    all adapters (`EnumAdapters1`) & outputs (`EnumOutputs`) to support hybrid Intel+NVIDIA
    Optimus setups, zero-CPU `DXGI_ERROR_WAIT_TIMEOUT` idle detection, `GetFrameDirtyRects`
    extraction + coalescing, and 1.5s cooldown self-healing on `DXGI_ERROR_ACCESS_LOST`.
  - `compute_numpy_dirty_rects`: Fast SIMD numpy 64x64 block diff + coalescing for MSS fallback.
"""

from dataclasses import dataclass
import ctypes
import logging
import os
import platform
import threading
import time
from typing import Any, List, Optional, Sequence, Tuple
import uuid

try:
    import numpy as np
except ImportError:
    np = None  # type: ignore[assignment]

logger = logging.getLogger("DxgiCapture")

_IS_WINDOWS = platform.system() == "Windows"

# DXGI / D3D11 HRESULT codes
S_OK = 0x00000000
E_ACCESSDENIED = 0x80070005
DXGI_ERROR_INVALID_CALL = 0x887A0001
DXGI_ERROR_NOT_FOUND = 0x887A0002
DXGI_ERROR_MORE_DATA = 0x887A0003
DXGI_ERROR_UNSUPPORTED = 0x887A0004
DXGI_ERROR_DEVICE_REMOVED = 0x887A0005
DXGI_ERROR_ACCESS_LOST = 0x887A0026
DXGI_ERROR_WAIT_TIMEOUT = 0x887A0027
DXGI_ERROR_SESSION_DISCONNECTED = 0x887A0028

# D3D11 constants
D3D_DRIVER_TYPE_UNKNOWN = 0
D3D11_CREATE_DEVICE_BGRA_SUPPORT = 0x20
D3D11_SDK_VERSION = 7
D3D11_USAGE_STAGING = 3
D3D11_CPU_ACCESS_READ = 0x20000
D3D11_MAP_READ = 1
DXGI_FORMAT_B8G8R8A8_UNORM = 87
DXGI_FORMAT_R8G8B8A8_UNORM = 28
DXGI_FORMAT_R16G16B16A16_FLOAT = 10
DXGI_MODE_ROTATION_IDENTITY = 1

DEFAULT_REINIT_COOLDOWN_SEC = 1.5


# ------------------------------------------------------------------------------
# Ref-Counted Windows 1ms Multimedia Timer Guard
# ------------------------------------------------------------------------------
class WinTimerPeriodGuard:
    """
    Process-wide ref-counted `winmm.timeBeginPeriod(period_ms)` / `timeEndPeriod(period_ms)`
    guard. Safe no-op on non-Windows platforms.
    """

    _global_lock = threading.Lock()
    _refcounts: dict = {}
    _winmm: Optional[Any] = None

    def __init__(self, period_ms: int = 1) -> None:
        self.period_ms = max(1, int(period_ms))
        self._acquired = False
        self._inst_lock = threading.Lock()

    @classmethod
    def _get_winmm(cls) -> Optional[Any]:
        if not _IS_WINDOWS:
            return None
        if cls._winmm is None:
            try:
                winmm = ctypes.WinDLL("winmm", use_last_error=True)
                winmm.timeBeginPeriod.argtypes = [ctypes.c_uint]
                winmm.timeBeginPeriod.restype = ctypes.c_uint
                winmm.timeEndPeriod.argtypes = [ctypes.c_uint]
                winmm.timeEndPeriod.restype = ctypes.c_uint
                cls._winmm = winmm
            except Exception:
                cls._winmm = False
        return cls._winmm if cls._winmm is not False else None

    @classmethod
    def acquire_global(cls, period_ms: int = 1) -> bool:
        if not _IS_WINDOWS:
            return False
        p = max(1, int(period_ms))
        with cls._global_lock:
            cnt = cls._refcounts.get(p, 0)
            if cnt == 0:
                winmm = cls._get_winmm()
                if winmm is None:
                    return False
                res = int(winmm.timeBeginPeriod(p))
                if res != 0:
                    return False
            cls._refcounts[p] = cnt + 1
            return True

    @classmethod
    def release_global(cls, period_ms: int = 1) -> None:
        if not _IS_WINDOWS:
            return
        p = max(1, int(period_ms))
        with cls._global_lock:
            cnt = cls._refcounts.get(p, 0)
            if cnt <= 0:
                return
            if cnt == 1:
                cls._refcounts.pop(p, None)
                winmm = cls._get_winmm()
                if winmm is not None:
                    try:
                        winmm.timeEndPeriod(p)
                    except Exception:
                        pass
            else:
                cls._refcounts[p] = cnt - 1

    @classmethod
    def active_refcount(cls, period_ms: int = 1) -> int:
        with cls._global_lock:
            return int(cls._refcounts.get(max(1, int(period_ms)), 0))

    def acquire(self) -> bool:
        with self._inst_lock:
            if self._acquired:
                return True
            ok = self.acquire_global(self.period_ms)
            if ok:
                self._acquired = True
            return ok

    def release(self) -> None:
        with self._inst_lock:
            if not self._acquired:
                return
            self._acquired = False
            self.release_global(self.period_ms)

    def __enter__(self) -> "WinTimerPeriodGuard":
        self.acquire()
        return self

    def __exit__(self, exc_type: Any, exc_val: Any, exc_tb: Any) -> None:
        self.release()

    def __del__(self) -> None:
        try:
            self.release()
        except Exception:
            pass


# ------------------------------------------------------------------------------
# Dirty-Rectangle Coalescing & Numpy SIMD Fallback Diff
# ------------------------------------------------------------------------------
def coalesce_dirty_rects(
    rects: Sequence[Tuple[int, int, int, int]],
    frame_w: int,
    frame_h: int,
    *,
    align: int = 16,
    pad: int = 2,
    max_tiles: int = 32,
    max_area_ratio: float = 0.55,
) -> Optional[List[Tuple[int, int, int, int]]]:
    """
    Normalizes, pads, aligns to `align`-pixel boundaries, and merges overlapping or
    adjacent dirty rectangles `(x, y, w, h)`.

    Returns:
      - `[]` if `rects` is empty (no change)
      - `None` if total dirty area exceeds `max_area_ratio * frame_w * frame_h`
        or cannot fit within `max_tiles` (caller should encode a full frame)
      - Sorted list of non-overlapping/merged `(x, y, w, h)` tuples otherwise.
    """
    if frame_w <= 0 or frame_h <= 0:
        return None
    if not rects:
        return []

    align = max(1, int(align))
    pad = max(0, int(pad))

    boxes: List[List[int]] = []
    for rx, ry, rw, rh in rects:
        if rw <= 0 or rh <= 0:
            continue
        x0 = max(0, int(rx) - pad)
        y0 = max(0, int(ry) - pad)
        x1 = min(frame_w, int(rx) + int(rw) + pad)
        y1 = min(frame_h, int(ry) + int(rh) + pad)
        if align > 1:
            x0 = (x0 // align) * align
            y0 = (y0 // align) * align
            x1 = min(frame_w, ((x1 + align - 1) // align) * align)
            y1 = min(frame_h, ((y1 + align - 1) // align) * align)
        if x1 > x0 and y1 > y0:
            boxes.append([x0, y0, x1, y1])

    if not boxes:
        return []

    # Merge overlapping or nearly touching boxes where union wastes <= 1024 px^2
    slack = align * align * 2
    changed = True
    while changed and len(boxes) > 1:
        changed = False
        boxes.sort(key=lambda b: (b[1], b[0]))
        merged: List[List[int]] = []
        for b in boxes:
            did_merge = False
            b_area = (b[2] - b[0]) * (b[3] - b[1])
            for m in merged:
                ux0 = min(m[0], b[0])
                uy0 = min(m[1], b[1])
                ux1 = max(m[2], b[2])
                uy1 = max(m[3], b[3])
                u_area = (ux1 - ux0) * (uy1 - uy0)
                m_area = (m[2] - m[0]) * (m[3] - m[1])
                if u_area <= m_area + b_area + slack:
                    m[0], m[1], m[2], m[3] = ux0, uy0, ux1, uy1
                    did_merge = True
                    changed = True
                    break
            if not did_merge:
                merged.append(b)
        boxes = merged

    # If still above max_tiles, greedily merge the pair with minimum bounding expansion
    while len(boxes) > max_tiles:
        best_i, best_j = 0, 1
        best_waste = None
        for i in range(len(boxes)):
            bi = boxes[i]
            ai = (bi[2] - bi[0]) * (bi[3] - bi[1])
            for j in range(i + 1, len(boxes)):
                bj = boxes[j]
                aj = (bj[2] - bj[0]) * (bj[3] - bj[1])
                ux0 = min(bi[0], bj[0])
                uy0 = min(bi[1], bj[1])
                ux1 = max(bi[2], bj[2])
                uy1 = max(bi[3], bj[3])
                waste = ((ux1 - ux0) * (uy1 - uy0)) - (ai + aj)
                if best_waste is None or waste < best_waste:
                    best_waste = waste
                    best_i, best_j = i, j
        bi = boxes[best_i]
        bj = boxes.pop(best_j)
        bi[0] = min(bi[0], bj[0])
        bi[1] = min(bi[1], bj[1])
        bi[2] = max(bi[2], bj[2])
        bi[3] = max(bi[3], bj[3])

    frame_area = frame_w * frame_h
    total_dirty_area = sum((b[2] - b[0]) * (b[3] - b[1]) for b in boxes)
    if total_dirty_area > int(frame_area * max_area_ratio):
        return None

    return [(b[0], b[1], b[2] - b[0], b[3] - b[1]) for b in boxes]


def compute_numpy_dirty_rects(
    prev_bgra: Any,
    curr_bgra: Any,
    *,
    tile_size: int = 64,
    max_tiles: int = 32,
    max_area_ratio: float = 0.55,
) -> Optional[List[Tuple[int, int, int, int]]]:
    """
    Fast SIMD numpy 64x64 block diff + coalescing for GDI/MSS fallback capture.

    Returns:
      - `[]` if frames are byte-identical
      - `None` if shapes differ, numpy is unavailable, or dirty area > `max_area_ratio`
      - Coalesced list of `(x, y, w, h)` dirty rectangles otherwise.
    """
    if np is None or prev_bgra is None or curr_bgra is None:
        return None
    if prev_bgra.shape != curr_bgra.shape or prev_bgra.ndim != 3 or prev_bgra.shape[2] != 4:
        return None

    h, w = int(prev_bgra.shape[0]), int(prev_bgra.shape[1])
    if h <= 0 or w <= 0:
        return None

    t = max(16, int(tile_size))
    p_c = prev_bgra if prev_bgra.flags.c_contiguous else np.ascontiguousarray(prev_bgra)
    c_c = curr_bgra if curr_bgra.flags.c_contiguous else np.ascontiguousarray(curr_bgra)

    p32 = p_c.view(np.uint32).reshape((h, w))
    c32 = c_c.view(np.uint32).reshape((h, w))

    full_rows = h // t
    full_cols = w // t
    rem_h = h - (full_rows * t)
    rem_w = w - (full_cols * t)

    raw_rects: List[Tuple[int, int, int, int]] = []

    if full_rows > 0 and full_cols > 0:
        ph = full_rows * t
        pw = full_cols * t
        diff_main = p32[:ph, :pw] != c32[:ph, :pw]
        grid = diff_main.reshape((full_rows, t, full_cols, t)).any(axis=(1, 3))
        if bool(np.any(grid)):
            ys, xs = np.nonzero(grid)
            for gy, gx in zip(ys.tolist(), xs.tolist()):
                raw_rects.append((gx * t, gy * t, t, t))

    # Bottom remainder strip (when height is not a multiple of tile_size, e.g. 1080 % 64 = 56)
    if rem_h > 0 and full_cols > 0:
        pw = full_cols * t
        diff_bot = (p32[full_rows * t : h, :pw] != c32[full_rows * t : h, :pw]).reshape(
            (rem_h, full_cols, t)
        ).any(axis=(0, 2))
        if bool(np.any(diff_bot)):
            xs = np.nonzero(diff_bot)[0]
            for gx in xs.tolist():
                raw_rects.append((gx * t, full_rows * t, t, rem_h))

    # Right remainder strip (when width is not a multiple of tile_size)
    if rem_w > 0 and full_rows > 0:
        ph = full_rows * t
        diff_right = (p32[:ph, full_cols * t : w] != c32[:ph, full_cols * t : w]).reshape(
            (full_rows, t, rem_w)
        ).any(axis=(1, 2))
        if bool(np.any(diff_right)):
            ys = np.nonzero(diff_right)[0]
            for gy in ys.tolist():
                raw_rects.append((full_cols * t, gy * t, rem_w, t))

    # Bottom-right corner block
    if rem_h > 0 and rem_w > 0:
        if bool(np.any(p32[full_rows * t : h, full_cols * t : w] != c32[full_rows * t : h, full_cols * t : w])):
            raw_rects.append((full_cols * t, full_rows * t, rem_w, rem_h))

    if not raw_rects:
        return []

    return coalesce_dirty_rects(
        raw_rects,
        w,
        h,
        align=16,
        pad=0,
        max_tiles=max_tiles,
        max_area_ratio=max_area_ratio,
    )


# ------------------------------------------------------------------------------
# Pure ctypes / COM DXGI Desktop Duplication
# ------------------------------------------------------------------------------
if _IS_WINDOWS:
    import ctypes.wintypes as _wintypes

    class _GUID(ctypes.Structure):
        _fields_ = [
            ("Data1", _wintypes.DWORD),
            ("Data2", _wintypes.WORD),
            ("Data3", _wintypes.WORD),
            ("Data4", ctypes.c_ubyte * 8),
        ]

        @classmethod
        def from_str(cls, text: str) -> "_GUID":
            u = uuid.UUID(text)
            d4 = (ctypes.c_ubyte * 8)(*u.bytes[8:])
            return cls(u.time_low, u.time_mid, u.time_hi_version, d4)

    class _LUID(ctypes.Structure):
        _fields_ = [("LowPart", _wintypes.DWORD), ("HighPart", _wintypes.LONG)]

    class _DXGI_ADAPTER_DESC1(ctypes.Structure):
        _fields_ = [
            ("Description", _wintypes.WCHAR * 128),
            ("VendorId", _wintypes.UINT),
            ("DeviceId", _wintypes.UINT),
            ("SubSysId", _wintypes.UINT),
            ("Revision", _wintypes.UINT),
            ("DedicatedVideoMemory", ctypes.c_size_t),
            ("DedicatedSystemMemory", ctypes.c_size_t),
            ("SharedSystemMemory", ctypes.c_size_t),
            ("AdapterLuid", _LUID),
            ("Flags", _wintypes.UINT),
        ]

    class _DXGI_OUTPUT_DESC(ctypes.Structure):
        _fields_ = [
            ("DeviceName", _wintypes.WCHAR * 32),
            ("DesktopCoordinates", _wintypes.RECT),
            ("AttachedToDesktop", _wintypes.BOOL),
            ("Rotation", _wintypes.UINT),
            ("Monitor", _wintypes.HANDLE),
        ]

    class _DXGI_OUTDUPL_POINTER_POSITION(ctypes.Structure):
        _fields_ = [("Position", _wintypes.POINT), ("Visible", _wintypes.BOOL)]

    class _DXGI_OUTDUPL_FRAME_INFO(ctypes.Structure):
        _fields_ = [
            ("LastPresentTime", ctypes.c_int64),
            ("LastMouseUpdateTime", ctypes.c_int64),
            ("AccumulatedFrames", _wintypes.UINT),
            ("RectsCoalesced", _wintypes.BOOL),
            ("ProtectedContentMaskedOut", _wintypes.BOOL),
            ("PointerPosition", _DXGI_OUTDUPL_POINTER_POSITION),
            ("TotalMetadataBufferSize", _wintypes.UINT),
            ("PointerShapeBufferSize", _wintypes.UINT),
        ]

    class _DXGI_OUTDUPL_MOVE_RECT(ctypes.Structure):
        _fields_ = [("SourcePoint", _wintypes.POINT), ("DestinationRect", _wintypes.RECT)]

    class _DXGI_SAMPLE_DESC(ctypes.Structure):
        _fields_ = [("Count", _wintypes.UINT), ("Quality", _wintypes.UINT)]

    class _D3D11_TEXTURE2D_DESC(ctypes.Structure):
        _fields_ = [
            ("Width", _wintypes.UINT),
            ("Height", _wintypes.UINT),
            ("MipLevels", _wintypes.UINT),
            ("ArraySize", _wintypes.UINT),
            ("Format", _wintypes.UINT),
            ("SampleDesc", _DXGI_SAMPLE_DESC),
            ("Usage", _wintypes.UINT),
            ("BindFlags", _wintypes.UINT),
            ("CPUAccessFlags", _wintypes.UINT),
            ("MiscFlags", _wintypes.UINT),
        ]

    class _D3D11_MAPPED_SUBRESOURCE(ctypes.Structure):
        _fields_ = [
            ("pData", ctypes.c_void_p),
            ("RowPitch", _wintypes.UINT),
            ("DepthPitch", _wintypes.UINT),
        ]

    _IID_IDXGIFactory1 = _GUID.from_str("770aae78-f26f-4dba-a829-253c83d1b387")
    _IID_IDXGIOutput1 = _GUID.from_str("00cddea8-939b-4b83-a340-a685226666cc")
    _IID_ID3D11Texture2D = _GUID.from_str("6f15aaf2-d208-4e89-9ab4-489535d34f9c")


def _com_vcall(ptr: Any, index: int, restype: Any, argtypes: Sequence[Any], *args: Any) -> Any:
    vtbl = ctypes.cast(ptr, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p)))[0]
    fn = ctypes.WINFUNCTYPE(restype, ctypes.c_void_p, *argtypes)(vtbl[index])
    return fn(ptr, *args)


def _com_release(ptr: Optional[ctypes.c_void_p]) -> None:
    if ptr is not None and getattr(ptr, "value", None):
        try:
            _com_vcall(ptr, 2, ctypes.c_ulong, [])
        except Exception:
            pass
        ptr.value = None


@dataclass
class DxgiCaptureResult:
    """Output from a single DxgiDesktopDuplicator.grab() call."""

    frame_bgra: Optional[Any]
    dirty_rects: Optional[List[Tuple[int, int, int, int]]]
    width: int
    height: int
    left: int
    top: int
    unchanged: bool
    pointer_visible: Optional[bool] = None
    pointer_x: int = 0
    pointer_y: int = 0


class DxgiDesktopDuplicator:
    """
    In-process Windows DXGI Desktop Duplication capture backend (`dxgi.dll` + `d3d11.dll`).
    Supports multi-GPU Optimus adapter/output matching, zero-CPU idle timeout detection,
    OS dirty-rect extraction + coalescing, and automatic cooldown self-healing.
    """

    def __init__(self, cooldown_sec: float = DEFAULT_REINIT_COOLDOWN_SEC) -> None:
        self._lock = threading.RLock()
        self._cooldown_sec = max(0.2, float(cooldown_sec))
        self._next_retry_mono: float = 0.0
        self._last_error: str = ""

        self._dxgi_dll: Optional[Any] = None
        self._d3d11_dll: Optional[Any] = None

        self._device: Optional[ctypes.c_void_p] = None
        self._context: Optional[ctypes.c_void_p] = None
        self._dupl: Optional[ctypes.c_void_p] = None
        self._staging_tex: Optional[ctypes.c_void_p] = None
        self._staging_desc: Tuple[int, int, int] = (0, 0, 0)

        self._target_rect: Optional[Tuple[int, int, int, int]] = None
        self._target_monitor_idx: int = 1
        self._output_rect: Tuple[int, int, int, int] = (0, 0, 0, 0)
        self._adapter_name: str = ""
        self._device_name: str = ""
        self._has_first_frame: bool = False
        self._frame_buf: Optional[Any] = None

    @property
    def is_available(self) -> bool:
        return _IS_WINDOWS and np is not None and os.environ.get("AI_HEADLESS") != "1"

    @property
    def active_adapter_name(self) -> str:
        return self._adapter_name

    @property
    def last_error(self) -> str:
        return self._last_error

    def _load_dlls(self) -> bool:
        if not self.is_available:
            return False
        if self._dxgi_dll is not None and self._d3d11_dll is not None:
            return True
        try:
            dxgi = ctypes.WinDLL("dxgi", use_last_error=True)
            dxgi.CreateDXGIFactory1.argtypes = [
                ctypes.POINTER(_GUID),
                ctypes.POINTER(ctypes.c_void_p),
            ]
            dxgi.CreateDXGIFactory1.restype = ctypes.c_long

            d3d11 = ctypes.WinDLL("d3d11", use_last_error=True)
            d3d11.D3D11CreateDevice.argtypes = [
                ctypes.c_void_p,
                ctypes.c_int,
                _wintypes.HMODULE,
                _wintypes.UINT,
                ctypes.POINTER(ctypes.c_int),
                _wintypes.UINT,
                _wintypes.UINT,
                ctypes.POINTER(ctypes.c_void_p),
                ctypes.POINTER(ctypes.c_int),
                ctypes.POINTER(ctypes.c_void_p),
            ]
            d3d11.D3D11CreateDevice.restype = ctypes.c_long

            self._dxgi_dll = dxgi
            self._d3d11_dll = d3d11
            return True
        except Exception as exc:
            self._last_error = f"DXGI/D3D11 DLL load failed: {exc}"
            return False

    def _release_session_locked(self) -> None:
        _com_release(self._staging_tex)
        self._staging_tex = None
        self._staging_desc = (0, 0, 0)
        _com_release(self._dupl)
        self._dupl = None
        _com_release(self._context)
        self._context = None
        _com_release(self._device)
        self._device = None
        self._has_first_frame = False

    def close(self) -> None:
        with self._lock:
            self._release_session_locked()
            self._frame_buf = None

    def _set_cooldown_locked(self, reason: str) -> None:
        self._last_error = reason
        self._release_session_locked()
        self._next_retry_mono = time.monotonic() + self._cooldown_sec

    def _find_matching_adapter_output(
        self,
        factory: ctypes.c_void_p,
        monitor_rect: Optional[Tuple[int, int, int, int]],
        monitor_index: int,
    ) -> Optional[Tuple[ctypes.c_void_p, ctypes.c_void_p, Tuple[int, int, int, int], str, str]]:
        """
        Enumerates all DXGI adapters and outputs, returning `(adapter_ptr, output_ptr, rect, adapter_name, dev_name)`
        for the output matching `monitor_rect` (or `monitor_index` 1-based fallback). Caller owns returned COM ptrs.
        """
        candidates: List[Tuple[ctypes.c_void_p, ctypes.c_void_p, Tuple[int, int, int, int], str, str]] = []
        a_idx = 0
        try:
            while True:
                adapter = ctypes.c_void_p()
                hr_a = _com_vcall(
                    factory,
                    12,  # IDXGIFactory1::EnumAdapters1
                    ctypes.c_long,
                    [_wintypes.UINT, ctypes.POINTER(ctypes.c_void_p)],
                    a_idx,
                    ctypes.byref(adapter),
                )
                if hr_a != 0 or not adapter.value:
                    break

                adesc = _DXGI_ADAPTER_DESC1()
                _com_vcall(
                    adapter,
                    10,  # IDXGIAdapter1::GetDesc1
                    ctypes.c_long,
                    [ctypes.POINTER(_DXGI_ADAPTER_DESC1)],
                    ctypes.byref(adesc),
                )
                adapter_name = str(adesc.Description)

                o_idx = 0
                while True:
                    output = ctypes.c_void_p()
                    hr_o = _com_vcall(
                        adapter,
                        7,  # IDXGIAdapter::EnumOutputs
                        ctypes.c_long,
                        [_wintypes.UINT, ctypes.POINTER(ctypes.c_void_p)],
                        o_idx,
                        ctypes.byref(output),
                    )
                    if hr_o != 0 or not output.value:
                        break

                    odesc = _DXGI_OUTPUT_DESC()
                    hr_gd = _com_vcall(
                        output,
                        7,  # IDXGIOutput::GetDesc
                        ctypes.c_long,
                        [ctypes.POINTER(_DXGI_OUTPUT_DESC)],
                        ctypes.byref(odesc),
                    )
                    r = odesc.DesktopCoordinates
                    rect = (int(r.left), int(r.top), int(r.right), int(r.bottom))
                    if (
                        hr_gd == 0
                        and odesc.AttachedToDesktop
                        and odesc.Rotation == DXGI_MODE_ROTATION_IDENTITY
                        and rect[2] > rect[0]
                        and rect[3] > rect[1]
                    ):
                        # Clone pointer wrapper with AddRef so releasing loop-local `adapter` does not null candidate.value
                        _com_vcall(adapter, 1, ctypes.c_ulong, [])
                        candidates.append(
                            (ctypes.c_void_p(adapter.value), output, rect, adapter_name, str(odesc.DeviceName))
                        )
                    else:
                        _com_release(output)
                    o_idx += 1

                _com_release(adapter)
                a_idx += 1

            if not candidates:
                return None

            chosen_idx = 0
            if monitor_rect is not None:
                for idx, (_, _, crect, _, _) in enumerate(candidates):
                    if crect == monitor_rect:
                        chosen_idx = idx
                        break
                else:
                    # Try matching origin & size if slightly offset
                    ml, mt, mr, mb = monitor_rect
                    mw, mh = mr - ml, mb - mt
                    for idx, (_, _, crect, _, _) in enumerate(candidates):
                        if (crect[2] - crect[0], crect[3] - crect[1]) == (mw, mh) and crect[0] == ml and crect[1] == mt:
                            chosen_idx = idx
                            break
            else:
                idx_0 = max(0, int(monitor_index) - 1)
                if idx_0 < len(candidates):
                    chosen_idx = idx_0

            chosen = candidates[chosen_idx]
            for idx, (adp, out, _, _, _) in enumerate(candidates):
                if idx != chosen_idx:
                    _com_release(out)
                    _com_release(adp)
            return chosen
        except Exception:
            for adp, out, _, _, _ in candidates:
                _com_release(out)
                _com_release(adp)
            raise

    def _init_session_locked(
        self,
        monitor_rect: Optional[Tuple[int, int, int, int]],
        monitor_index: int,
    ) -> bool:
        if not self._load_dlls():
            return False

        factory = ctypes.c_void_p()
        adapter: Optional[ctypes.c_void_p] = None
        output: Optional[ctypes.c_void_p] = None
        output1 = ctypes.c_void_p()
        try:
            hr_f = self._dxgi_dll.CreateDXGIFactory1(
                ctypes.byref(_IID_IDXGIFactory1), ctypes.byref(factory)
            )
            if hr_f != 0 or not factory.value:
                self._set_cooldown_locked(f"CreateDXGIFactory1 failed: 0x{hr_f & 0xFFFFFFFF:08X}")
                return False

            matched = self._find_matching_adapter_output(factory, monitor_rect, monitor_index)
            if matched is None:
                self._set_cooldown_locked("No matching attached DXGI output found")
                return False
            adapter, output, rect, adapter_name, dev_name = matched

            hr_qi = _com_vcall(
                output,
                0,
                ctypes.c_long,
                [ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p)],
                ctypes.byref(_IID_IDXGIOutput1),
                ctypes.byref(output1),
            )
            if hr_qi != 0 or not output1.value:
                self._set_cooldown_locked(f"QI IDXGIOutput1 failed: 0x{hr_qi & 0xFFFFFFFF:08X}")
                return False

            dev = ctypes.c_void_p()
            ctx = ctypes.c_void_p()
            fl = ctypes.c_int()
            hr_dev = self._d3d11_dll.D3D11CreateDevice(
                adapter,
                D3D_DRIVER_TYPE_UNKNOWN,
                None,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                0,
                D3D11_SDK_VERSION,
                ctypes.byref(dev),
                ctypes.byref(fl),
                ctypes.byref(ctx),
            )
            if hr_dev != 0 or not dev.value or not ctx.value:
                _com_release(ctx)
                _com_release(dev)
                self._set_cooldown_locked(f"D3D11CreateDevice failed: 0x{hr_dev & 0xFFFFFFFF:08X}")
                return False

            self._device = dev
            self._context = ctx

            dupl = ctypes.c_void_p()
            hr_dup = _com_vcall(
                output1,
                22,  # IDXGIOutput1::DuplicateOutput
                ctypes.c_long,
                [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)],
                dev,
                ctypes.byref(dupl),
            )
            if hr_dup != 0 or not dupl.value:
                _com_release(dupl)
                self._set_cooldown_locked(f"DuplicateOutput failed: 0x{hr_dup & 0xFFFFFFFF:08X}")
                return False

            self._dupl = dupl
            self._output_rect = rect
            self._target_rect = monitor_rect
            self._target_monitor_idx = monitor_index
            self._adapter_name = adapter_name
            self._device_name = dev_name
            self._has_first_frame = False
            self._last_error = ""
            return True
        except Exception as exc:
            self._set_cooldown_locked(f"DXGI init error: {exc}")
            return False
        finally:
            _com_release(output1)
            _com_release(output)
            _com_release(adapter)
            _com_release(factory)

    def _ensure_staging_texture_locked(self, width: int, height: int, fmt: int) -> bool:
        if self._staging_tex is not None and self._staging_desc == (width, height, fmt):
            return True
        _com_release(self._staging_tex)
        self._staging_tex = None
        self._staging_desc = (0, 0, 0)
        if self._device is None:
            return False

        desc = _D3D11_TEXTURE2D_DESC(
            Width=width,
            Height=height,
            MipLevels=1,
            ArraySize=1,
            Format=fmt,
            SampleDesc=_DXGI_SAMPLE_DESC(1, 0),
            Usage=D3D11_USAGE_STAGING,
            BindFlags=0,
            CPUAccessFlags=D3D11_CPU_ACCESS_READ,
            MiscFlags=0,
        )
        tex = ctypes.c_void_p()
        hr = _com_vcall(
            self._device,
            5,  # ID3D11Device::CreateTexture2D
            ctypes.c_long,
            [
                ctypes.POINTER(_D3D11_TEXTURE2D_DESC),
                ctypes.c_void_p,
                ctypes.POINTER(ctypes.c_void_p),
            ],
            ctypes.byref(desc),
            None,
            ctypes.byref(tex),
        )
        if hr != 0 or not tex.value:
            _com_release(tex)
            return False
        self._staging_tex = tex
        self._staging_desc = (width, height, fmt)
        return True

    def _extract_dirty_rects_locked(
        self,
        total_meta_bytes: int,
        width: int,
        height: int,
    ) -> Optional[List[Tuple[int, int, int, int]]]:
        if total_meta_bytes <= 0 or self._dupl is None:
            return None
        rect_sz = ctypes.sizeof(_wintypes.RECT)
        move_sz = ctypes.sizeof(_DXGI_OUTDUPL_MOVE_RECT)
        raw_rects: List[Tuple[int, int, int, int]] = []

        # 1. Move rects (vtable[10]) — treat both source and destination as dirty
        max_moves = max(1, total_meta_bytes // max(1, move_sz))
        move_buf = (_DXGI_OUTDUPL_MOVE_RECT * max_moves)()
        move_req = _wintypes.UINT()
        hr_mv = _com_vcall(
            self._dupl,
            10,  # IDXGIOutputDuplication::GetFrameMoveRects
            ctypes.c_long,
            [_wintypes.UINT, ctypes.c_void_p, ctypes.POINTER(_wintypes.UINT)],
            ctypes.sizeof(move_buf),
            move_buf,
            ctypes.byref(move_req),
        )
        if hr_mv == 0 and move_req.value > 0:
            n_moves = min(max_moves, int(move_req.value) // move_sz)
            for idx in range(n_moves):
                mr = move_buf[idx]
                dst = mr.DestinationRect
                dw = max(0, int(dst.right) - int(dst.left))
                dh = max(0, int(dst.bottom) - int(dst.top))
                if dw > 0 and dh > 0:
                    raw_rects.append((int(dst.left), int(dst.top), dw, dh))
                    raw_rects.append((int(mr.SourcePoint.x), int(mr.SourcePoint.y), dw, dh))

        # 2. Dirty rects (vtable[9])
        max_dirty = max(1, total_meta_bytes // max(1, rect_sz))
        dirty_buf = (_wintypes.RECT * max_dirty)()
        dirty_req = _wintypes.UINT()
        hr_dr = _com_vcall(
            self._dupl,
            9,  # IDXGIOutputDuplication::GetFrameDirtyRects
            ctypes.c_long,
            [_wintypes.UINT, ctypes.c_void_p, ctypes.POINTER(_wintypes.UINT)],
            ctypes.sizeof(dirty_buf),
            dirty_buf,
            ctypes.byref(dirty_req),
        )
        if hr_dr == 0 and dirty_req.value > 0:
            n_dirty = min(max_dirty, int(dirty_req.value) // rect_sz)
            for idx in range(n_dirty):
                r = dirty_buf[idx]
                rw = max(0, int(r.right) - int(r.left))
                rh = max(0, int(r.bottom) - int(r.top))
                if rw > 0 and rh > 0:
                    raw_rects.append((int(r.left), int(r.top), rw, rh))

        if not raw_rects:
            return None
        return coalesce_dirty_rects(
            raw_rects,
            width,
            height,
            align=16,
            pad=2,
            max_tiles=32,
            max_area_ratio=0.55,
        )

    def grab(
        self,
        timeout_ms: int = 16,
        monitor_rect: Optional[Tuple[int, int, int, int]] = None,
        monitor_index: int = 1,
    ) -> Optional[DxgiCaptureResult]:
        """
        Captures the desktop frame via DXGI Desktop Duplication.
        Returns:
          - `DxgiCaptureResult(unchanged=True, frame_bgra=None)` on `DXGI_ERROR_WAIT_TIMEOUT`
          - `DxgiCaptureResult(frame_bgra=..., dirty_rects=...)` on new frame
          - `None` if DXGI is unavailable or cooling down after an access/device error (caller falls back to MSS).
        """
        with self._lock:
            if not self.is_available:
                return None

            now_mono = time.monotonic()
            if self._dupl is None:
                if now_mono < self._next_retry_mono:
                    return None
                if not self._init_session_locked(monitor_rect, monitor_index):
                    return None
            elif (
                (monitor_rect is not None and monitor_rect != self._target_rect)
                or (monitor_rect is None and monitor_index != self._target_monitor_idx)
            ):
                self._release_session_locked()
                if not self._init_session_locked(monitor_rect, monitor_index):
                    return None

            left, top, right, bottom = self._output_rect
            out_w = max(0, right - left)
            out_h = max(0, bottom - top)

            info = _DXGI_OUTDUPL_FRAME_INFO()
            res = ctypes.c_void_p()
            hr_acq = _com_vcall(
                self._dupl,
                8,  # IDXGIOutputDuplication::AcquireNextFrame
                ctypes.c_long,
                [
                    _wintypes.UINT,
                    ctypes.POINTER(_DXGI_OUTDUPL_FRAME_INFO),
                    ctypes.POINTER(ctypes.c_void_p),
                ],
                max(0, int(timeout_ms)),
                ctypes.byref(info),
                ctypes.byref(res),
            )
            hr_u32 = hr_acq & 0xFFFFFFFF

            if hr_u32 == DXGI_ERROR_WAIT_TIMEOUT:
                if not self._has_first_frame:
                    # Still need an initial keyframe; let caller fall back to MSS on startup timeout
                    return None
                return DxgiCaptureResult(
                    frame_bgra=None,
                    dirty_rects=[],
                    width=out_w,
                    height=out_h,
                    left=left,
                    top=top,
                    unchanged=True,
                    pointer_visible=bool(info.PointerPosition.Visible),
                    pointer_x=int(info.PointerPosition.Position.x),
                    pointer_y=int(info.PointerPosition.Position.y),
                )

            if hr_u32 != 0 or not res.value:
                _com_release(res)
                if hr_u32 in (
                    DXGI_ERROR_ACCESS_LOST,
                    DXGI_ERROR_INVALID_CALL,
                    DXGI_ERROR_DEVICE_REMOVED,
                    DXGI_ERROR_SESSION_DISCONNECTED,
                    E_ACCESSDENIED,
                ):
                    self._set_cooldown_locked(f"AcquireNextFrame lost access: 0x{hr_u32:08X}")
                else:
                    self._set_cooldown_locked(f"AcquireNextFrame failed: 0x{hr_u32:08X}")
                return None

            tex = ctypes.c_void_p()
            mapped_active = False
            try:
                # Before the very first non-black frame, do NOT treat an uninitialized
                # LastPresentTime == 0 / AccumulatedFrames == 0 texture as valid desktop pixels.
                if (
                    not self._has_first_frame
                    and info.LastPresentTime == 0
                    and info.AccumulatedFrames == 0
                ):
                    return None

                # If only pointer moved without desktop pixels presenting, we still inspect metadata
                no_desktop_update = (
                    self._has_first_frame
                    and info.LastPresentTime == 0
                    and info.AccumulatedFrames == 0
                    and info.TotalMetadataBufferSize == 0
                )
                if no_desktop_update:
                    return DxgiCaptureResult(
                        frame_bgra=None,
                        dirty_rects=[],
                        width=out_w,
                        height=out_h,
                        left=left,
                        top=top,
                        unchanged=True,
                        pointer_visible=bool(info.PointerPosition.Visible),
                        pointer_x=int(info.PointerPosition.Position.x),
                        pointer_y=int(info.PointerPosition.Position.y),
                    )

                hr_qi = _com_vcall(
                    res,
                    0,
                    ctypes.c_long,
                    [ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p)],
                    ctypes.byref(_IID_ID3D11Texture2D),
                    ctypes.byref(tex),
                )
                if hr_qi != 0 or not tex.value:
                    self._set_cooldown_locked(f"QI ID3D11Texture2D failed: 0x{hr_qi & 0xFFFFFFFF:08X}")
                    return None

                tdesc = _D3D11_TEXTURE2D_DESC()
                _com_vcall(
                    tex,
                    10,  # ID3D11Texture2D::GetDesc
                    None,
                    [ctypes.POINTER(_D3D11_TEXTURE2D_DESC)],
                    ctypes.byref(tdesc),
                )
                w_shot, h_shot, fmt = int(tdesc.Width), int(tdesc.Height), int(tdesc.Format)
                if fmt not in (DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_R8G8B8A8_UNORM):
                    # 10-bit/16-bit HDR surface -> cooldown/fallback cleanly unless converted
                    self._set_cooldown_locked(f"Unsupported DXGI pixel format {fmt}")
                    return None

                dirty_rects: Optional[List[Tuple[int, int, int, int]]] = None
                if self._has_first_frame and info.TotalMetadataBufferSize > 0:
                    dirty_rects = self._extract_dirty_rects_locked(
                        int(info.TotalMetadataBufferSize), w_shot, h_shot
                    )

                if not self._ensure_staging_texture_locked(w_shot, h_shot, fmt):
                    self._set_cooldown_locked("Failed to create D3D11 staging texture")
                    return None

                _com_vcall(
                    self._context,
                    47,  # ID3D11DeviceContext::CopyResource
                    None,
                    [ctypes.c_void_p, ctypes.c_void_p],
                    self._staging_tex,
                    tex,
                )

                mapped = _D3D11_MAPPED_SUBRESOURCE()
                hr_map = _com_vcall(
                    self._context,
                    14,  # ID3D11DeviceContext::Map
                    ctypes.c_long,
                    [
                        ctypes.c_void_p,
                        _wintypes.UINT,
                        _wintypes.UINT,
                        _wintypes.UINT,
                        ctypes.POINTER(_D3D11_MAPPED_SUBRESOURCE),
                    ],
                    self._staging_tex,
                    0,
                    D3D11_MAP_READ,
                    0,
                    ctypes.byref(mapped),
                )
                if hr_map != 0 or not mapped.pData:
                    self._set_cooldown_locked(f"D3D11 Map failed: 0x{hr_map & 0xFFFFFFFF:08X}")
                    return None
                mapped_active = True

                pitch = int(mapped.RowPitch)
                row_bytes = w_shot * 4
                if self._frame_buf is None or self._frame_buf.shape != (h_shot, w_shot, 4):
                    self._frame_buf = np.empty((h_shot, w_shot, 4), dtype=np.uint8)

                raw_view = (ctypes.c_ubyte * (pitch * h_shot)).from_address(mapped.pData)
                src_2d = np.frombuffer(raw_view, dtype=np.uint8).reshape((h_shot, pitch))
                np.copyto(
                    self._frame_buf,
                    src_2d[:, :row_bytes].reshape((h_shot, w_shot, 4)),
                )
                if fmt == DXGI_FORMAT_R8G8B8A8_UNORM:
                    # Swap R and B in-place to normalize to BGRA
                    self._frame_buf[:, :, [0, 2]] = self._frame_buf[:, :, [2, 0]]

                # Guard against DWM presenting an all-zero black frame on the very first DXGI acquisition
                if not self._has_first_frame:
                    sample_rgb = self._frame_buf[::16, ::16, :3]
                    if not np.any(sample_rgb) and not np.any(self._frame_buf[:, :, :3]):
                        return None

                self._has_first_frame = True
                return DxgiCaptureResult(
                    frame_bgra=self._frame_buf,
                    dirty_rects=dirty_rects,
                    width=w_shot,
                    height=h_shot,
                    left=left,
                    top=top,
                    unchanged=False,
                    pointer_visible=bool(info.PointerPosition.Visible),
                    pointer_x=int(info.PointerPosition.Position.x),
                    pointer_y=int(info.PointerPosition.Position.y),
                )
            finally:
                if mapped_active and self._context is not None and self._staging_tex is not None:
                    try:
                        _com_vcall(
                            self._context,
                            15,  # ID3D11DeviceContext::Unmap
                            None,
                            [ctypes.c_void_p, _wintypes.UINT],
                            self._staging_tex,
                            0,
                        )
                    except Exception:
                        pass
                _com_release(tex)
                _com_release(res)
                if self._dupl is not None:
                    try:
                        hr_rel = _com_vcall(self._dupl, 14, ctypes.c_long, [])
                        if (hr_rel & 0xFFFFFFFF) == DXGI_ERROR_ACCESS_LOST:
                            self._set_cooldown_locked("ReleaseFrame DXGI_ERROR_ACCESS_LOST")
                    except Exception:
                        pass
