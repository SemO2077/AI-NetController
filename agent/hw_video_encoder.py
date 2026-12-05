"""
AI NetController — In-Process Windows Media Foundation H.264 Encoder
====================================================================
Pure `ctypes`/COM H.264 encoder over `mfplat.dll` + `ole32.dll` (zero external pip
packages, zero child processes):
  - Enumerates hardware MFTs (`MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_ASYNCMFT`)
    for Intel Quick Sync / NVIDIA NVENC / AMD AMF, with automatic fallback to
    Windows built-in `H264 Encoder MFT` (`MFT_ENUM_FLAG_SYNCMFT`).
  - Uses `CLSID_VideoProcessorMFT` for ~2.4ms SIMD `ARGB32 -> NV12` conversion
    (and optional hardware scaling), with vectorized numpy `bgra_to_nv12` fallback.
  - Enforces ultra-low-latency 0-B-frame encoding (`CODECAPI_AVLowLatencyMode`,
    `CODECAPI_AVEncMPVDefaultBPictureCount=0`), dynamic bitrate (`set_bitrate`),
    and instant IDR keyframes (`CODECAPI_AVEncVideoForceKeyFrame` / flush fallback).
  - Caches `SPS (nal_type=7)` and `PPS (nal_type=8)` and guarantees every IDR
    keyframe starts with `00 00 00 01 <SPS> 00 00 00 01 <PPS> ... <IDR>`.
"""

from collections import deque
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

logger = logging.getLogger("HwVideoEncoder")

_IS_WINDOWS = platform.system() == "Windows"

_ANNEXB_SC4 = b"\x00\x00\x00\x01"
_ANNEXB_SC3 = b"\x00\x00\x01"

# Media Foundation HRESULTs & constants
MF_VERSION = 0x00020070
S_OK = 0x00000000
S_FALSE = 0x00000001
RPC_E_CHANGED_MODE = 0x80010106
MF_E_TRANSFORM_NEED_MORE_INPUT = 0xC00D6D72
MF_E_TRANSFORM_STREAM_CHANGE = 0xC00D6D61
MF_E_NO_EVENTS_AVAILABLE = 0xC00D3E80

MFT_ENUM_FLAG_SYNCMFT = 0x00000001
MFT_ENUM_FLAG_ASYNCMFT = 0x00000002
MFT_ENUM_FLAG_HARDWARE = 0x00000004
MFT_ENUM_FLAG_SORTANDFILTER = 0x00000040

MFT_OUTPUT_STREAM_PROVIDES_SAMPLES = 0x00000100
MF_EVENT_FLAG_NO_WAIT = 0x00000001
ME_TRANSFORM_NEED_INPUT = 601
ME_TRANSFORM_HAVE_OUTPUT = 602

MFT_MESSAGE_COMMAND_FLUSH = 0x00000000
MFT_MESSAGE_NOTIFY_BEGIN_STREAMING = 0x10000000
MFT_MESSAGE_NOTIFY_END_STREAMING = 0x10000001
MFT_MESSAGE_NOTIFY_START_OF_STREAM = 0x10000003


def split_annexb_nalus(data: bytes) -> List[bytes]:
    """Splits an Annex-B byte stream (3-byte or 4-byte start codes) into raw NAL units."""
    if not data:
        return []
    starts: List[Tuple[int, int]] = []
    i = 0
    n = len(data)
    while i < n - 2:
        if data[i] == 0 and data[i + 1] == 0:
            if i + 3 < n and data[i + 2] == 0 and data[i + 3] == 1:
                starts.append((i, 4))
                i += 4
                continue
            if data[i + 2] == 1:
                starts.append((i, 3))
                i += 3
                continue
        i += 1
    nalus: List[bytes] = []
    for idx, (pos, sc_len) in enumerate(starts):
        end = starts[idx + 1][0] if idx + 1 < len(starts) else n
        nal = data[pos + sc_len : end]
        if nal:
            nalus.append(nal)
    return nalus


def normalize_h264_access_unit(
    raw_annexb: bytes,
    cached_sps: Optional[bytes] = None,
    cached_pps: Optional[bytes] = None,
) -> Tuple[bytes, bool, Optional[bytes], Optional[bytes]]:
    """
    Normalizes an encoded H.264 Annex-B access unit:
      - Updates `cached_sps` (NAL type 7) and `cached_pps` (NAL type 8).
      - Detects IDR keyframes (NAL type 5).
      - Strips AUD (type 9) so decoders see clean NAL sequence.
      - Guarantees every IDR keyframe begins with `00000001 <SPS> 00000001 <PPS>`
        followed by the remaining slices (SEI/IDR).
    Returns: `(normalized_bytes, is_keyframe, sps, pps)`.
    """
    nalus = split_annexb_nalus(raw_annexb)
    if not nalus:
        return raw_annexb, False, cached_sps, cached_pps

    sps = cached_sps
    pps = cached_pps
    is_keyframe = False
    other_nalus: List[bytes] = []

    for nal in nalus:
        nal_type = nal[0] & 0x1F
        if nal_type == 7:
            sps = nal
        elif nal_type == 8:
            pps = nal
        elif nal_type == 9:
            # Strip Access Unit Delimiter (AUD)
            continue
        else:
            if nal_type == 5:
                is_keyframe = True
            other_nalus.append(nal)

    parts: List[bytes] = []
    if is_keyframe:
        if sps is not None:
            parts.append(_ANNEXB_SC4)
            parts.append(sps)
        if pps is not None:
            parts.append(_ANNEXB_SC4)
            parts.append(pps)
    for nal in other_nalus:
        parts.append(_ANNEXB_SC4)
        parts.append(nal)

    if not parts:
        # Frame only contained SPS/PPS metadata
        if sps is not None:
            parts.extend((_ANNEXB_SC4, sps))
        if pps is not None:
            parts.extend((_ANNEXB_SC4, pps))

    return b"".join(parts), is_keyframe, sps, pps


def bgra_to_nv12(
    bgra: Any,
    out_nv12: Optional[Any] = None,
    scratch: Optional[Tuple[Any, Any, Any, Any, Any]] = None,
) -> Any:
    """
    Vectorized BT.601 studio-swing BGRA `(H, W, 4)` -> NV12 `(H * 3 // 2, W)` converter.
    Requires even width and height.
    """
    if np is None:
        raise RuntimeError("numpy is required for bgra_to_nv12")
    h, w = int(bgra.shape[0]), int(bgra.shape[1])
    h_even = h & ~1
    w_even = w & ~1
    if h_even <= 0 or w_even <= 0:
        raise ValueError(f"Invalid frame dimensions for NV12: {w}x{h}")
    src = bgra[:h_even, :w_even]

    if out_nv12 is None or out_nv12.shape != (h_even * 3 // 2, w_even):
        out_nv12 = np.empty((h_even * 3 // 2, w_even), dtype=np.uint8)

    if scratch is not None and scratch[0].shape == (h_even, w_even):
        y16, t16, u16, v16, s16 = scratch
    else:
        y16 = np.empty((h_even, w_even), dtype=np.uint16)
        t16 = np.empty((h_even, w_even), dtype=np.uint16)
        u16 = np.empty((h_even // 2, w_even // 2), dtype=np.int16)
        v16 = np.empty((h_even // 2, w_even // 2), dtype=np.int16)
        s16 = np.empty((h_even // 2, w_even // 2), dtype=np.int16)

    b = src[:, :, 0]
    g = src[:, :, 1]
    r = src[:, :, 2]

    np.multiply(r, np.uint16(66), out=y16)
    np.multiply(g, np.uint16(129), out=t16)
    y16 += t16
    np.multiply(b, np.uint16(25), out=t16)
    y16 += t16
    y16 += np.uint16(128)
    y16 >>= np.uint16(8)
    y16 += np.uint16(16)
    out_nv12[:h_even, :] = y16

    b2 = b[0:h_even:2, 0:w_even:2]
    g2 = g[0:h_even:2, 0:w_even:2]
    r2 = r[0:h_even:2, 0:w_even:2]

    np.multiply(b2, np.int16(112), out=u16, casting="unsafe")
    np.multiply(r2, np.int16(38), out=s16, casting="unsafe")
    u16 -= s16
    np.multiply(g2, np.int16(74), out=s16, casting="unsafe")
    u16 -= s16
    u16 += np.int16(128)
    u16 >>= np.int16(8)
    u16 += np.int16(128)

    np.multiply(r2, np.int16(112), out=v16, casting="unsafe")
    np.multiply(g2, np.int16(94), out=s16, casting="unsafe")
    v16 -= s16
    np.multiply(b2, np.int16(18), out=s16, casting="unsafe")
    v16 -= s16
    v16 += np.int16(128)
    v16 >>= np.int16(8)
    v16 += np.int16(128)

    uv = out_nv12[h_even:, :].reshape((h_even // 2, w_even // 2, 2))
    uv[:, :, 0] = u16
    uv[:, :, 1] = v16
    return out_nv12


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

    class _MFT_REGISTER_TYPE_INFO(ctypes.Structure):
        _fields_ = [("guidMajorType", _GUID), ("guidSubtype", _GUID)]

    class _MFT_OUTPUT_STREAM_INFO(ctypes.Structure):
        _fields_ = [
            ("dwFlags", _wintypes.DWORD),
            ("cbSize", _wintypes.DWORD),
            ("cbAlignment", _wintypes.DWORD),
        ]

    class _MFT_OUTPUT_DATA_BUFFER(ctypes.Structure):
        _fields_ = [
            ("dwStreamID", _wintypes.DWORD),
            ("pSample", ctypes.c_void_p),
            ("dwStatus", _wintypes.DWORD),
            ("pEvents", ctypes.c_void_p),
        ]

    class _PROPVARIANT(ctypes.Structure):
        _fields_ = [
            ("vt", _wintypes.WORD),
            ("wReserved1", _wintypes.WORD),
            ("wReserved2", _wintypes.WORD),
            ("wReserved3", _wintypes.WORD),
            ("val", ctypes.c_uint64),
            # 64-bit Windows PROPVARIANT is 24 bytes (8B header + 16B union).
            *([("pad", ctypes.c_uint64)] if ctypes.sizeof(ctypes.c_void_p) == 8 else []),
        ]

    _MFT_CATEGORY_VIDEO_ENCODER = _GUID.from_str("f79eac7d-e545-4387-bdee-d647d7bde42a")
    _CLSID_VideoProcessorMFT = _GUID.from_str("88753b26-5b24-49bd-b2e7-0c445c78c982")

    _MFMediaType_Video = _GUID.from_str("73646976-0000-0010-8000-00aa00389b71")
    _MFVideoFormat_H264 = _GUID.from_str("34363248-0000-0010-8000-00aa00389b71")
    _MFVideoFormat_NV12 = _GUID.from_str("3231564E-0000-0010-8000-00aa00389b71")
    _MFVideoFormat_ARGB32 = _GUID.from_str("00000015-0000-0010-8000-00aa00389b71")

    _MFT_FRIENDLY_NAME_Attribute = _GUID.from_str("314ffbae-5b41-4c95-9c19-4e7d586face3")
    _MF_TRANSFORM_ASYNC = _GUID.from_str("f81a699a-649a-497d-8c73-29f8fed6ad7a")
    _MF_TRANSFORM_ASYNC_UNLOCK = _GUID.from_str("e5666d6b-3422-4eb6-a421-da7db1f8e207")

    _MF_MT_MAJOR_TYPE = _GUID.from_str("48eba18e-f8c9-4687-bf11-0a74c9f96a8f")
    _MF_MT_SUBTYPE = _GUID.from_str("f7e34c9a-42e8-4714-b74b-cb29d72c35e5")
    _MF_MT_AVG_BITRATE = _GUID.from_str("20332624-fb0d-4d9e-bd0d-cbf6786c102e")
    _MF_MT_INTERLACE_MODE = _GUID.from_str("e2724bb8-e676-4806-b4b2-a8d6efb44ccd")
    _MF_MT_FRAME_SIZE = _GUID.from_str("1652c33d-d6b2-4012-b834-72030849a37d")
    _MF_MT_FRAME_RATE = _GUID.from_str("c459a2e8-3d2c-4e44-b132-fee5156c7bb0")
    _MF_MT_MPEG2_PROFILE = _GUID.from_str("ad76a80b-2d5c-4e0b-b375-64e520137036")
    _MF_MT_DEFAULT_STRIDE = _GUID.from_str("644b4e48-1e02-4516-b0eb-c01ca9d49ac6")

    _IID_IMFTransform = _GUID.from_str("bf94c121-5b05-4e6f-8000-ba598961414d")
    _IID_IMFMediaEventGenerator = _GUID.from_str("2cd0bd52-bcd5-4b89-b62c-eadc0c031e7d")
    _IID_ICodecAPI = _GUID.from_str("901db4c7-31ce-41a2-85dc-8fa0bf41b8da")

    _CODECAPI_AVLowLatencyMode = _GUID.from_str("9c27891a-ed7a-40e1-88e8-b22727a024ee")
    _CODECAPI_AVEncCommonRateControlMode = _GUID.from_str("1c0608e9-370c-4710-8a58-cb6181c42423")
    _CODECAPI_AVEncCommonMeanBitRate = _GUID.from_str("f7222374-2144-4815-b550-a37f8e12ee52")
    _CODECAPI_AVEncMPVGOPSize = _GUID.from_str("95f31b26-95a4-41aa-9303-246a7fc6eef1")
    _CODECAPI_AVEncMPVDefaultBPictureCount = _GUID.from_str("8d390aac-dc5c-4200-b57f-814d04babab2")
    _CODECAPI_AVEncVideoForceKeyFrame = _GUID.from_str("398c1b98-8353-475a-9ef2-8f265d260345")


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


def _pack_u32_pair(hi: int, lo: int) -> int:
    return ((int(hi) & 0xFFFFFFFF) << 32) | (int(lo) & 0xFFFFFFFF)


class MediaFoundationH264Encoder:
    """
    Low-latency in-process H.264 Annex-B encoder backed by Windows Media Foundation.
    Gracefully sets `available = False` on non-Windows or when MF H.264 MFTs cannot initialize.
    """

    def __init__(
        self,
        width: int = 1920,
        height: int = 1080,
        fps: int = 60,
        bitrate_bps: int = 8_000_000,
        prefer_hardware: bool = True,
    ) -> None:
        self._lock = threading.RLock()
        self.width = max(160, min(4096, int(width) & ~1))
        self.height = max(90, min(2160, int(height) & ~1))
        self.fps = max(5, min(120, int(fps)))
        self.bitrate_bps = max(500_000, min(50_000_000, int(bitrate_bps)))
        self.prefer_hardware = bool(prefer_hardware)

        self.available: bool = False
        self.is_hardware: bool = False
        self.backend_name: str = ""
        self.last_error: str = ""
        self.sps: Optional[bytes] = None
        self.pps: Optional[bytes] = None

        self._ole32: Optional[Any] = None
        self._mfplat: Optional[Any] = None
        self._mf_started: bool = False
        self._mft: Optional[ctypes.c_void_p] = None
        self._activate: Optional[ctypes.c_void_p] = None
        self._codec_api: Optional[ctypes.c_void_p] = None
        self._event_gen: Optional[ctypes.c_void_p] = None
        self._is_async: bool = False
        self._mft_provides_samples: bool = False
        self._out_min_buf_size: int = 1024 * 1024
        self._need_input_credits: int = 0
        self._force_kf_supported: Optional[bool] = None
        self._pending_force_kf: bool = False
        self._frame_index: int = 0
        self._pending_outputs: deque = deque(maxlen=8)
        self._com_tls = threading.local()

        # VideoProcessorMFT for ~2.4ms SIMD ARGB32 -> NV12 + scaling
        self._vp_mft: Optional[ctypes.c_void_p] = None
        self._vp_src_dims: Tuple[int, int] = (0, 0)
        self._vp_in_sample: Optional[ctypes.c_void_p] = None
        self._vp_in_buf: Optional[ctypes.c_void_p] = None
        self._vp_out_sample: Optional[ctypes.c_void_p] = None
        self._vp_out_buf: Optional[ctypes.c_void_p] = None

        # Reusable NV12 numpy fallback buffers
        self._nv12_buf: Optional[Any] = None
        self._nv12_scratch: Optional[Tuple[Any, Any, Any, Any, Any]] = None

        if _IS_WINDOWS and np is not None and os.environ.get("AI_DISABLE_MF_H264") != "1":
            self._initialize()

    def _load_mf(self) -> bool:
        if not _IS_WINDOWS or np is None:
            return False
        if self._mf_started:
            return True
        try:
            ole32 = ctypes.WinDLL("ole32", use_last_error=True)
            ole32.CoInitializeEx.argtypes = [ctypes.c_void_p, _wintypes.DWORD]
            ole32.CoInitializeEx.restype = ctypes.c_long
            ole32.CoCreateInstance.argtypes = [
                ctypes.POINTER(_GUID),
                ctypes.c_void_p,
                _wintypes.DWORD,
                ctypes.POINTER(_GUID),
                ctypes.POINTER(ctypes.c_void_p),
            ]
            ole32.CoCreateInstance.restype = ctypes.c_long
            ole32.CoTaskMemFree.argtypes = [ctypes.c_void_p]
            ole32.CoTaskMemFree.restype = None

            hr_co = ole32.CoInitializeEx(None, 0)  # COINIT_MULTITHREADED
            if hr_co not in (0, 1) and (hr_co & 0xFFFFFFFF) != RPC_E_CHANGED_MODE:
                self.last_error = f"CoInitializeEx failed: 0x{hr_co & 0xFFFFFFFF:08X}"
                return False

            mfplat = ctypes.WinDLL("mfplat", use_last_error=True)
            mfplat.MFStartup.argtypes = [_wintypes.ULONG, _wintypes.DWORD]
            mfplat.MFStartup.restype = ctypes.c_long
            mfplat.MFShutdown.argtypes = []
            mfplat.MFShutdown.restype = ctypes.c_long
            mfplat.MFTEnumEx.argtypes = [
                _GUID,
                _wintypes.UINT,
                ctypes.POINTER(_MFT_REGISTER_TYPE_INFO),
                ctypes.POINTER(_MFT_REGISTER_TYPE_INFO),
                ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p)),
                ctypes.POINTER(_wintypes.UINT),
            ]
            mfplat.MFTEnumEx.restype = ctypes.c_long
            mfplat.MFCreateMediaType.argtypes = [ctypes.POINTER(ctypes.c_void_p)]
            mfplat.MFCreateMediaType.restype = ctypes.c_long
            mfplat.MFCreateSample.argtypes = [ctypes.POINTER(ctypes.c_void_p)]
            mfplat.MFCreateSample.restype = ctypes.c_long
            mfplat.MFCreateMemoryBuffer.argtypes = [_wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p)]
            mfplat.MFCreateMemoryBuffer.restype = ctypes.c_long

            hr_mf = mfplat.MFStartup(MF_VERSION, 0)
            if hr_mf != 0:
                self.last_error = f"MFStartup failed: 0x{hr_mf & 0xFFFFFFFF:08X}"
                return False

            self._ole32 = ole32
            self._mfplat = mfplat
            self._mf_started = True
            self._com_tls.initialized = True
            return True
        except Exception as exc:
            self.last_error = f"Media Foundation load failed: {exc}"
            return False

    def _ensure_thread_com_init(self) -> None:
        """Ensures COM is initialized on the calling worker thread before touching MF/COM objects."""
        if not _IS_WINDOWS or self._ole32 is None:
            return
        if getattr(self._com_tls, "initialized", False):
            return
        try:
            hr_co = self._ole32.CoInitializeEx(None, 0)  # COINIT_MULTITHREADED
            if hr_co in (0, 1) or (hr_co & 0xFFFFFFFF) == RPC_E_CHANGED_MODE:
                self._com_tls.initialized = True
        except Exception as exc:
            logger.debug("Worker thread CoInitializeEx notice: %s", exc)
    def _create_h264_output_type(self) -> ctypes.c_void_p:
        mt = ctypes.c_void_p()
        self._mfplat.MFCreateMediaType(ctypes.byref(mt))
        _com_vcall(mt, 24, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.POINTER(_GUID)], ctypes.byref(_MF_MT_MAJOR_TYPE), ctypes.byref(_MFMediaType_Video))
        _com_vcall(mt, 24, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.POINTER(_GUID)], ctypes.byref(_MF_MT_SUBTYPE), ctypes.byref(_MFVideoFormat_H264))
        _com_vcall(mt, 21, ctypes.c_long, [ctypes.POINTER(_GUID), _wintypes.UINT], ctypes.byref(_MF_MT_AVG_BITRATE), self.bitrate_bps)
        _com_vcall(mt, 21, ctypes.c_long, [ctypes.POINTER(_GUID), _wintypes.UINT], ctypes.byref(_MF_MT_INTERLACE_MODE), 2)
        _com_vcall(mt, 22, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.c_uint64], ctypes.byref(_MF_MT_FRAME_SIZE), _pack_u32_pair(self.width, self.height))
        _com_vcall(mt, 22, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.c_uint64], ctypes.byref(_MF_MT_FRAME_RATE), _pack_u32_pair(self.fps, 1))
        # Constrained Baseline profile (66) ensures zero B-frames & broadest WebCodecs/MediaCodec compatibility
        _com_vcall(mt, 21, ctypes.c_long, [ctypes.POINTER(_GUID), _wintypes.UINT], ctypes.byref(_MF_MT_MPEG2_PROFILE), 66)
        return mt

    def _create_nv12_input_type(self) -> ctypes.c_void_p:
        mt = ctypes.c_void_p()
        self._mfplat.MFCreateMediaType(ctypes.byref(mt))
        _com_vcall(mt, 24, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.POINTER(_GUID)], ctypes.byref(_MF_MT_MAJOR_TYPE), ctypes.byref(_MFMediaType_Video))
        _com_vcall(mt, 24, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.POINTER(_GUID)], ctypes.byref(_MF_MT_SUBTYPE), ctypes.byref(_MFVideoFormat_NV12))
        _com_vcall(mt, 21, ctypes.c_long, [ctypes.POINTER(_GUID), _wintypes.UINT], ctypes.byref(_MF_MT_INTERLACE_MODE), 2)
        _com_vcall(mt, 22, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.c_uint64], ctypes.byref(_MF_MT_FRAME_SIZE), _pack_u32_pair(self.width, self.height))
        _com_vcall(mt, 22, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.c_uint64], ctypes.byref(_MF_MT_FRAME_RATE), _pack_u32_pair(self.fps, 1))
        return mt

    def _try_activate_mft(self, enum_flags: int, is_hw: bool) -> bool:
        out_info = _MFT_REGISTER_TYPE_INFO(_MFMediaType_Video, _MFVideoFormat_H264)
        pp_act = ctypes.POINTER(ctypes.c_void_p)()
        cnt = _wintypes.UINT(0)
        hr_e = self._mfplat.MFTEnumEx(
            _MFT_CATEGORY_VIDEO_ENCODER,
            enum_flags,
            None,
            ctypes.byref(out_info),
            ctypes.byref(pp_act),
            ctypes.byref(cnt),
        )
        if hr_e != 0 or cnt.value == 0:
            return False

        try:
            for idx in range(cnt.value):
                act = ctypes.c_void_p(pp_act[idx])
                mft = ctypes.c_void_p()
                hr_act = _com_vcall(
                    act,
                    33,  # IMFActivate::ActivateObject
                    ctypes.c_long,
                    [ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p)],
                    ctypes.byref(_IID_IMFTransform),
                    ctypes.byref(mft),
                )
                if hr_act != 0 or not mft.value:
                    _com_release(act)
                    continue

                friendly = "Hardware H.264 MFT" if is_hw else "Software H.264 MFT"
                name_ptr = _wintypes.LPWSTR()
                name_len = _wintypes.UINT(0)
                if (
                    _com_vcall(
                        act,
                        13,  # IMFAttributes::GetAllocatedString
                        ctypes.c_long,
                        [ctypes.POINTER(_GUID), ctypes.POINTER(_wintypes.LPWSTR), ctypes.POINTER(_wintypes.UINT)],
                        ctypes.byref(_MFT_FRIENDLY_NAME_Attribute),
                        ctypes.byref(name_ptr),
                        ctypes.byref(name_len),
                    )
                    == 0
                    and name_ptr.value
                ):
                    friendly = str(name_ptr.value)
                    self._ole32.CoTaskMemFree(name_ptr)

                attrs = ctypes.c_void_p()
                is_async = _wintypes.UINT(0)
                if (
                    _com_vcall(
                        mft,
                        8,  # IMFTransform::GetAttributes
                        ctypes.c_long,
                        [ctypes.POINTER(ctypes.c_void_p)],
                        ctypes.byref(attrs),
                    )
                    == 0
                    and attrs.value
                ):
                    _com_vcall(
                        attrs,
                        7,
                        ctypes.c_long,
                        [ctypes.POINTER(_GUID), ctypes.POINTER(_wintypes.UINT)],
                        ctypes.byref(_MF_TRANSFORM_ASYNC),
                        ctypes.byref(is_async),
                    )
                    if is_async.value:
                        _com_vcall(
                            attrs,
                            21,
                            ctypes.c_long,
                            [ctypes.POINTER(_GUID), _wintypes.UINT],
                            ctypes.byref(_MF_TRANSFORM_ASYNC_UNLOCK),
                            1,
                        )
                    _com_release(attrs)

                codec_api = ctypes.c_void_p()
                if (
                    _com_vcall(
                        mft,
                        0,
                        ctypes.c_long,
                        [ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p)],
                        ctypes.byref(_IID_ICodecAPI),
                        ctypes.byref(codec_api),
                    )
                    == 0
                    and codec_api.value
                ):
                    for g, vt, val in (
                        (_CODECAPI_AVLowLatencyMode, 11, 0xFFFF),
                        (_CODECAPI_AVEncMPVDefaultBPictureCount, 19, 0),
                        (_CODECAPI_AVEncMPVGOPSize, 19, max(30, self.fps * 2)),
                        (_CODECAPI_AVEncCommonRateControlMode, 19, 0),  # CBR
                    ):
                        pv = _PROPVARIANT(vt=vt, val=val)
                        _com_vcall(
                            codec_api,
                            9,  # ICodecAPI::SetValue
                            ctypes.c_long,
                            [ctypes.POINTER(_GUID), ctypes.POINTER(_PROPVARIANT)],
                            ctypes.byref(g),
                            ctypes.byref(pv),
                        )

                out_mt = self._create_h264_output_type()
                hr_so = _com_vcall(
                    mft, 16, ctypes.c_long, [_wintypes.DWORD, ctypes.c_void_p, _wintypes.DWORD], 0, out_mt, 0
                )
                _com_release(out_mt)

                in_mt = self._create_nv12_input_type()
                hr_si = _com_vcall(
                    mft, 15, ctypes.c_long, [_wintypes.DWORD, ctypes.c_void_p, _wintypes.DWORD], 0, in_mt, 0
                )
                _com_release(in_mt)

                if hr_so != 0 or hr_si != 0:
                    _com_release(codec_api)
                    _com_release(mft)
                    try:
                        _com_vcall(act, 34, ctypes.c_long, [])  # ShutdownObject
                    except Exception:
                        pass
                    _com_release(act)
                    continue

                osi = _MFT_OUTPUT_STREAM_INFO()
                _com_vcall(
                    mft,
                    7,  # GetOutputStreamInfo
                    ctypes.c_long,
                    [_wintypes.DWORD, ctypes.POINTER(_MFT_OUTPUT_STREAM_INFO)],
                    0,
                    ctypes.byref(osi),
                )

                eg = ctypes.c_void_p()
                if is_async.value:
                    hr_eg = _com_vcall(
                        mft,
                        0,
                        ctypes.c_long,
                        [ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p)],
                        ctypes.byref(_IID_IMFMediaEventGenerator),
                        ctypes.byref(eg),
                    )
                    if hr_eg != 0 or not eg.value:
                        _com_release(eg)
                        _com_release(codec_api)
                        _com_release(mft)
                        _com_release(act)
                        continue

                _com_vcall(mft, 23, ctypes.c_long, [_wintypes.DWORD, ctypes.c_size_t], MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)
                _com_vcall(mft, 23, ctypes.c_long, [_wintypes.DWORD, ctypes.c_size_t], MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)

                self._mft = mft
                self._activate = act
                self._codec_api = codec_api if codec_api.value else None
                self._event_gen = eg if eg.value else None
                self._is_async = bool(is_async.value)
                self._mft_provides_samples = bool(osi.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES)
                self._out_min_buf_size = max(int(osi.cbSize), 1024 * 1024)
                self._need_input_credits = 0
                self._force_kf_supported = None
                self._frame_index = 0
                self.is_hardware = is_hw
                self.backend_name = friendly
                self.available = True
                self.last_error = ""

                # Release remaining unchosen activate objects
                for rem_idx in range(idx + 1, cnt.value):
                    _com_release(ctypes.c_void_p(pp_act[rem_idx]))
                return True
        finally:
            if pp_act:
                self._ole32.CoTaskMemFree(pp_act)
        return False

    def _release_encoder_only_locked(self) -> None:
        self.available = False
        if self._mft is not None and getattr(self._mft, "value", None):
            try:
                _com_vcall(self._mft, 23, ctypes.c_long, [_wintypes.DWORD, ctypes.c_size_t], MFT_MESSAGE_NOTIFY_END_STREAMING, 0)
            except Exception:
                pass
        _com_release(self._event_gen)
        self._event_gen = None
        _com_release(self._codec_api)
        self._codec_api = None
        _com_release(self._mft)
        self._mft = None
        if self._activate is not None and getattr(self._activate, "value", None):
            try:
                _com_vcall(self._activate, 34, ctypes.c_long, [])
            except Exception:
                pass
            _com_release(self._activate)
        self._activate = None
        self._release_vp_locked()
        self.sps = None
        self.pps = None
        self._pending_outputs.clear()

    def _release_vp_locked(self) -> None:
        _com_release(self._vp_in_buf)
        self._vp_in_buf = None
        _com_release(self._vp_in_sample)
        self._vp_in_sample = None
        _com_release(self._vp_out_buf)
        self._vp_out_buf = None
        _com_release(self._vp_out_sample)
        self._vp_out_sample = None
        _com_release(self._vp_mft)
        self._vp_mft = None
        self._vp_src_dims = (0, 0)

    def _ensure_video_processor_locked(self, src_w: int, src_h: int) -> bool:
        if (
            self._vp_mft is not None
            and self._vp_src_dims == (src_w, src_h)
            and self._vp_in_sample is not None
            and getattr(self._vp_in_sample, "value", None)
            and self._vp_out_sample is not None
            and getattr(self._vp_out_sample, "value", None)
        ):
            return True
        self._release_vp_locked()
        try:
            vp = ctypes.c_void_p()
            hr = self._ole32.CoCreateInstance(
                ctypes.byref(_CLSID_VideoProcessorMFT),
                None,
                1,  # CLSCTX_INPROC_SERVER
                ctypes.byref(_IID_IMFTransform),
                ctypes.byref(vp),
            )
            if hr != 0 or not vp.value:
                _com_release(vp)
                return False

            in_mt = ctypes.c_void_p()
            self._mfplat.MFCreateMediaType(ctypes.byref(in_mt))
            _com_vcall(in_mt, 24, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.POINTER(_GUID)], ctypes.byref(_MF_MT_MAJOR_TYPE), ctypes.byref(_MFMediaType_Video))
            _com_vcall(in_mt, 24, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.POINTER(_GUID)], ctypes.byref(_MF_MT_SUBTYPE), ctypes.byref(_MFVideoFormat_ARGB32))
            _com_vcall(in_mt, 21, ctypes.c_long, [ctypes.POINTER(_GUID), _wintypes.UINT], ctypes.byref(_MF_MT_INTERLACE_MODE), 2)
            _com_vcall(in_mt, 22, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.c_uint64], ctypes.byref(_MF_MT_FRAME_SIZE), _pack_u32_pair(src_w, src_h))
            # MFVideoFormat_ARGB32 defaults to bottom-up BMP orientation unless positive top-down stride is specified
            _com_vcall(in_mt, 21, ctypes.c_long, [ctypes.POINTER(_GUID), _wintypes.UINT], ctypes.byref(_MF_MT_DEFAULT_STRIDE), src_w * 4)
            hr_si = _com_vcall(vp, 15, ctypes.c_long, [_wintypes.DWORD, ctypes.c_void_p, _wintypes.DWORD], 0, in_mt, 0)
            _com_release(in_mt)

            out_mt = ctypes.c_void_p()
            self._mfplat.MFCreateMediaType(ctypes.byref(out_mt))
            _com_vcall(out_mt, 24, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.POINTER(_GUID)], ctypes.byref(_MF_MT_MAJOR_TYPE), ctypes.byref(_MFMediaType_Video))
            _com_vcall(out_mt, 24, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.POINTER(_GUID)], ctypes.byref(_MF_MT_SUBTYPE), ctypes.byref(_MFVideoFormat_NV12))
            _com_vcall(out_mt, 21, ctypes.c_long, [ctypes.POINTER(_GUID), _wintypes.UINT], ctypes.byref(_MF_MT_INTERLACE_MODE), 2)
            _com_vcall(out_mt, 22, ctypes.c_long, [ctypes.POINTER(_GUID), ctypes.c_uint64], ctypes.byref(_MF_MT_FRAME_SIZE), _pack_u32_pair(self.width, self.height))
            _com_vcall(out_mt, 21, ctypes.c_long, [ctypes.POINTER(_GUID), _wintypes.UINT], ctypes.byref(_MF_MT_DEFAULT_STRIDE), self.width)
            hr_so = _com_vcall(vp, 16, ctypes.c_long, [_wintypes.DWORD, ctypes.c_void_p, _wintypes.DWORD], 0, out_mt, 0)
            _com_release(out_mt)

            if hr_si != 0 or hr_so != 0:
                _com_release(vp)
                return False

            _com_vcall(vp, 23, ctypes.c_long, [_wintypes.DWORD, ctypes.c_size_t], MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)
            _com_vcall(vp, 23, ctypes.c_long, [_wintypes.DWORD, ctypes.c_size_t], MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)

            in_samp = ctypes.c_void_p()
            in_buf = ctypes.c_void_p()
            self._mfplat.MFCreateSample(ctypes.byref(in_samp))
            self._mfplat.MFCreateMemoryBuffer(src_w * src_h * 4, ctypes.byref(in_buf))
            _com_vcall(in_samp, 42, ctypes.c_long, [ctypes.c_void_p], in_buf)

            out_samp = ctypes.c_void_p()
            out_buf = ctypes.c_void_p()
            self._mfplat.MFCreateSample(ctypes.byref(out_samp))
            self._mfplat.MFCreateMemoryBuffer(self.width * self.height * 3 // 2, ctypes.byref(out_buf))
            _com_vcall(out_samp, 42, ctypes.c_long, [ctypes.c_void_p], out_buf)

            self._vp_mft = vp
            self._vp_src_dims = (src_w, src_h)
            self._vp_in_sample = in_samp
            self._vp_in_buf = in_buf
            self._vp_out_sample = out_samp
            self._vp_out_buf = out_buf
            return True
        except Exception:
            self._release_vp_locked()
            return False

    def _initialize(self) -> bool:
        with self._lock:
            self._release_encoder_only_locked()
            if not self._load_mf():
                return False
            if self.prefer_hardware:
                if self._try_activate_mft(
                    MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_ASYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
                    is_hw=True,
                ):
                    return True
            if self._try_activate_mft(
                MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
                is_hw=False,
            ):
                return True
            self.last_error = "No Media Foundation H.264 encoder MFT available"
            return False

    def reconfigure(
        self,
        width: int,
        height: int,
        fps: Optional[int] = None,
        bitrate_bps: Optional[int] = None,
    ) -> bool:
        with self._lock:
            self._ensure_thread_com_init()
            new_w = max(160, min(4096, int(width) & ~1))
            new_h = max(90, min(2160, int(height) & ~1))
            new_fps = max(5, min(120, int(fps))) if fps is not None else self.fps
            new_bps = max(500_000, min(50_000_000, int(bitrate_bps))) if bitrate_bps is not None else self.bitrate_bps
            if (new_w, new_h, new_fps) == (self.width, self.height, self.fps) and self.available:
                if new_bps != self.bitrate_bps:
                    self.set_bitrate(new_bps)
                return True
            self.width = new_w
            self.height = new_h
            self.fps = new_fps
            self.bitrate_bps = new_bps
            return self._initialize()

    def set_bitrate(self, bitrate_bps: int) -> bool:
        with self._lock:
            self._ensure_thread_com_init()
            clamped = max(500_000, min(50_000_000, int(bitrate_bps)))
            self.bitrate_bps = clamped
            if not self.available or self._codec_api is None:
                return False
            pv = _PROPVARIANT(vt=19, val=clamped)
            hr = _com_vcall(
                self._codec_api,
                9,
                ctypes.c_long,
                [ctypes.POINTER(_GUID), ctypes.POINTER(_PROPVARIANT)],
                ctypes.byref(_CODECAPI_AVEncCommonMeanBitRate),
                ctypes.byref(pv),
            )
            return hr == S_OK or hr == S_FALSE

    def request_keyframe(self) -> None:
        with self._lock:
            self._pending_force_kf = True

    def _trigger_force_keyframe_locked(self) -> None:
        if self._codec_api is not None and self._force_kf_supported is not False:
            pv = _PROPVARIANT(vt=19, val=1)
            hr = _com_vcall(
                self._codec_api,
                9,
                ctypes.c_long,
                [ctypes.POINTER(_GUID), ctypes.POINTER(_PROPVARIANT)],
                ctypes.byref(_CODECAPI_AVEncVideoForceKeyFrame),
                ctypes.byref(pv),
            )
            if hr == S_OK:
                self._force_kf_supported = True
                return
            self._force_kf_supported = False
        # Fallback (e.g. Microsoft Sync H264 MFT): flush + restart stream emits immediate IDR
        if not self._is_async and self._mft is not None:
            _com_vcall(self._mft, 23, ctypes.c_long, [_wintypes.DWORD, ctypes.c_size_t], MFT_MESSAGE_COMMAND_FLUSH, 0)
            _com_vcall(self._mft, 23, ctypes.c_long, [_wintypes.DWORD, ctypes.c_size_t], MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)

    def _convert_bgra_to_nv12_sample_locked(self, bgra: Any, pts_100ns: int, dur_100ns: int) -> Optional[ctypes.c_void_p]:
        """Produces an IMFSample containing NV12 bytes ready for the H.264 MFT."""
        if not hasattr(bgra, "ndim") or bgra.ndim != 3 or int(bgra.shape[2]) != 4:
            raise ValueError(f"Expected 4-channel (H, W, 4) BGRA frame, got shape {getattr(bgra, 'shape', None)}")
        src_h, src_w = int(bgra.shape[0]), int(bgra.shape[1])
        if src_h <= 0 or src_w <= 0:
            raise ValueError(f"Invalid BGRA dimensions: {src_w}x{src_h}")
        if np is not None and getattr(bgra, "dtype", None) != np.uint8:
            bgra = np.ascontiguousarray(bgra, dtype=np.uint8)
        src_c = bgra if bgra.flags.c_contiguous else np.ascontiguousarray(bgra)

        # Fast path: CLSID_VideoProcessorMFT (~2.4ms @ 1080p, handles arbitrary src->dst scaling too)
        if self._ensure_video_processor_locked(src_w, src_h):
            ptr = ctypes.c_void_p()
            hr_lk = _com_vcall(
                self._vp_in_buf,
                3,
                ctypes.c_long,
                [ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(_wintypes.DWORD), ctypes.POINTER(_wintypes.DWORD)],
                ctypes.byref(ptr),
                None,
                None,
            )
            if hr_lk == 0 and ptr.value:
                in_bytes = src_w * src_h * 4
                ctypes.memmove(ptr.value, src_c.ctypes.data, in_bytes)
                _com_vcall(self._vp_in_buf, 4, ctypes.c_long, [])
                _com_vcall(self._vp_in_buf, 6, ctypes.c_long, [_wintypes.DWORD], in_bytes)
                _com_vcall(self._vp_in_sample, 36, ctypes.c_long, [ctypes.c_int64], pts_100ns)
                _com_vcall(self._vp_in_sample, 38, ctypes.c_long, [ctypes.c_int64], dur_100ns)
                _com_vcall(self._vp_out_buf, 6, ctypes.c_long, [_wintypes.DWORD], 0)
                hr_pi = _com_vcall(
                    self._vp_mft, 24, ctypes.c_long, [_wintypes.DWORD, ctypes.c_void_p, _wintypes.DWORD], 0, self._vp_in_sample, 0
                )
                odb = _MFT_OUTPUT_DATA_BUFFER(0, self._vp_out_sample.value, 0, None)
                st = _wintypes.DWORD(0)
                hr_po = _com_vcall(
                    self._vp_mft,
                    25,
                    ctypes.c_long,
                    [_wintypes.DWORD, _wintypes.DWORD, ctypes.POINTER(_MFT_OUTPUT_DATA_BUFFER), ctypes.POINTER(_wintypes.DWORD)],
                    0,
                    1,
                    ctypes.byref(odb),
                    ctypes.byref(st),
                )
                if hr_pi == 0 and hr_po == 0 and self._vp_out_sample is not None and self._vp_out_sample.value:
                    _com_vcall(self._vp_out_sample, 36, ctypes.c_long, [ctypes.c_int64], pts_100ns)
                    _com_vcall(self._vp_out_sample, 38, ctypes.c_long, [ctypes.c_int64], dur_100ns)
                    _com_vcall(self._vp_out_sample, 1, ctypes.c_ulong, [])  # AddRef
                    # Return a fresh c_void_p copy so _com_release(samp) zeroes only the
                    # temporary wrapper and never wipes self._vp_out_sample.value.
                    return ctypes.c_void_p(self._vp_out_sample.value)

        # Numpy fallback (requires matching dims or center/stride slice)
        if src_w != self.width or src_h != self.height:
            yi = ((np.arange(self.height, dtype=np.intp) * src_h) // self.height)[:, None]
            xi = (np.arange(self.width, dtype=np.intp) * src_w) // self.width
            src_c = np.ascontiguousarray(src_c[yi, xi])

        if self._nv12_scratch is None or self._nv12_scratch[0].shape != (self.height, self.width):
            self._nv12_scratch = (
                np.empty((self.height, self.width), dtype=np.uint16),
                np.empty((self.height, self.width), dtype=np.uint16),
                np.empty((self.height // 2, self.width // 2), dtype=np.int16),
                np.empty((self.height // 2, self.width // 2), dtype=np.int16),
                np.empty((self.height // 2, self.width // 2), dtype=np.int16),
            )
        nv12 = bgra_to_nv12(src_c, out_nv12=self._nv12_buf, scratch=self._nv12_scratch)
        self._nv12_buf = nv12

        nv12_size = self.width * self.height * 3 // 2
        samp = ctypes.c_void_p()
        mbuf = ctypes.c_void_p()
        self._mfplat.MFCreateSample(ctypes.byref(samp))
        self._mfplat.MFCreateMemoryBuffer(nv12_size, ctypes.byref(mbuf))
        ptr = ctypes.c_void_p()
        _com_vcall(
            mbuf,
            3,
            ctypes.c_long,
            [ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(_wintypes.DWORD), ctypes.POINTER(_wintypes.DWORD)],
            ctypes.byref(ptr),
            None,
            None,
        )
        ctypes.memmove(ptr.value, nv12.ctypes.data, nv12_size)
        _com_vcall(mbuf, 4, ctypes.c_long, [])
        _com_vcall(mbuf, 6, ctypes.c_long, [_wintypes.DWORD], nv12_size)
        _com_vcall(samp, 42, ctypes.c_long, [ctypes.c_void_p], mbuf)
        _com_vcall(samp, 36, ctypes.c_long, [ctypes.c_int64], pts_100ns)
        _com_vcall(samp, 38, ctypes.c_long, [ctypes.c_int64], dur_100ns)
        _com_release(mbuf)
        return samp

    def _read_sample_bytes_locked(self, sample_ptr: ctypes.c_void_p) -> bytes:
        cb = ctypes.c_void_p()
        hr_cb = _com_vcall(
            sample_ptr,
            41,  # IMFSample::ConvertToContiguousBuffer
            ctypes.c_long,
            [ctypes.POINTER(ctypes.c_void_p)],
            ctypes.byref(cb),
        )
        if hr_cb != 0 or not cb.value:
            _com_release(cb)
            return b""
        try:
            optr = ctypes.c_void_p()
            olen = _wintypes.DWORD(0)
            hr_lk = _com_vcall(
                cb,
                3,
                ctypes.c_long,
                [ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(_wintypes.DWORD), ctypes.POINTER(_wintypes.DWORD)],
                ctypes.byref(optr),
                None,
                ctypes.byref(olen),
            )
            if hr_lk != 0 or not optr.value or olen.value == 0:
                return b""
            data = ctypes.string_at(optr.value, olen.value)
            _com_vcall(cb, 4, ctypes.c_long, [])
            return data
        finally:
            _com_release(cb)

    def _pull_mft_output_locked(self) -> Optional[bytes]:
        odb = _MFT_OUTPUT_DATA_BUFFER(0, None, 0, None)
        osamp = ctypes.c_void_p()
        ombuf = ctypes.c_void_p()
        try:
            if not self._mft_provides_samples:
                self._mfplat.MFCreateSample(ctypes.byref(osamp))
                self._mfplat.MFCreateMemoryBuffer(self._out_min_buf_size, ctypes.byref(ombuf))
                _com_vcall(osamp, 42, ctypes.c_long, [ctypes.c_void_p], ombuf)
                odb.pSample = osamp.value

            st = _wintypes.DWORD(0)
            hr_po = _com_vcall(
                self._mft,
                25,  # ProcessOutput
                ctypes.c_long,
                [_wintypes.DWORD, _wintypes.DWORD, ctypes.POINTER(_MFT_OUTPUT_DATA_BUFFER), ctypes.POINTER(_wintypes.DWORD)],
                0,
                1,
                ctypes.byref(odb),
                ctypes.byref(st),
            )
            if (hr_po & 0xFFFFFFFF) == MF_E_TRANSFORM_STREAM_CHANGE:
                new_mt = ctypes.c_void_p()
                if (
                    _com_vcall(
                        self._mft,
                        14,  # GetOutputAvailableType
                        ctypes.c_long,
                        [_wintypes.DWORD, _wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p)],
                        0,
                        0,
                        ctypes.byref(new_mt),
                    )
                    == 0
                    and new_mt.value
                ):
                    _com_vcall(
                        self._mft, 16, ctypes.c_long, [_wintypes.DWORD, ctypes.c_void_p, _wintypes.DWORD], 0, new_mt, 0
                    )
                    _com_release(new_mt)
                hr_po = _com_vcall(
                    self._mft,
                    25,
                    ctypes.c_long,
                    [_wintypes.DWORD, _wintypes.DWORD, ctypes.POINTER(_MFT_OUTPUT_DATA_BUFFER), ctypes.POINTER(_wintypes.DWORD)],
                    0,
                    1,
                    ctypes.byref(odb),
                    ctypes.byref(st),
                )

            if hr_po != 0 or not odb.pSample:
                return None

            s_ptr = ctypes.c_void_p(odb.pSample)
            out_bytes = self._read_sample_bytes_locked(s_ptr)
            if self._mft_provides_samples:
                _com_release(s_ptr)
            return out_bytes
        finally:
            _com_release(ombuf)
            _com_release(osamp)

    def _poll_async_event_locked(self, timeout_sec: float = 0.25) -> Optional[int]:
        deadline = time.perf_counter() + timeout_sec
        while time.perf_counter() < deadline:
            ev = ctypes.c_void_p()
            hr = _com_vcall(
                self._event_gen,
                3,  # IMFMediaEventGenerator::GetEvent
                ctypes.c_long,
                [_wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p)],
                MF_EVENT_FLAG_NO_WAIT,
                ctypes.byref(ev),
            )
            if hr == 0 and ev.value:
                et = _wintypes.DWORD(0)
                _com_vcall(ev, 33, ctypes.c_long, [ctypes.POINTER(_wintypes.DWORD)], ctypes.byref(et))
                _com_release(ev)
                return int(et.value)
            if (hr & 0xFFFFFFFF) != MF_E_NO_EVENTS_AVAILABLE:
                break
            time.sleep(0.0005)
        return None

    def encode_bgra(
        self,
        bgra: Any,
        force_keyframe: bool = False,
        timestamp_us: Optional[int] = None,
    ) -> Optional[Tuple[bytes, bool]]:
        """
        Encodes a `(H, W, 4)` uint8 BGRA numpy frame into H.264 Annex-B bytes.
        Returns `(annexb_bytes, is_keyframe)` or `None` if unavailable or encoder buffered.
        """
        with self._lock:
            if not self.available or self._mft is None or bgra is None or np is None:
                return None
            self._ensure_thread_com_init()

            dur_100ns = max(1, int(round(10_000_000 / self.fps)))
            if timestamp_us is not None:
                pts_100ns = max(0, int(timestamp_us) * 10)
            else:
                pts_100ns = self._frame_index * dur_100ns

            try:
                samp = self._convert_bgra_to_nv12_sample_locked(bgra, pts_100ns, dur_100ns)
            except ValueError as exc:
                self.last_error = str(exc)
                return None
            if samp is None:
                return None

            try:
                if self._is_async:
                    # Wait for an input credit while preserving any pending outputs in FIFO order
                    wait_deadline = time.perf_counter() + 0.25
                    while self._need_input_credits <= 0 and time.perf_counter() < wait_deadline:
                        et = self._poll_async_event_locked(timeout_sec=0.05)
                        if et == ME_TRANSFORM_NEED_INPUT:
                            self._need_input_credits += 1
                        elif et == ME_TRANSFORM_HAVE_OUTPUT:
                            pulled = self._pull_mft_output_locked()
                            if pulled:
                                self._pending_outputs.append(pulled)
                        elif et is None:
                            break
                    if self._need_input_credits <= 0:
                        if self._pending_outputs:
                            raw_delayed = self._pending_outputs.popleft()
                            norm_d, is_kf_d, sps_d, pps_d = normalize_h264_access_unit(raw_delayed, self.sps, self.pps)
                            self.sps = sps_d
                            self.pps = pps_d
                            return norm_d, is_kf_d
                        return None

                if force_keyframe or self._pending_force_kf or self._frame_index == 0:
                    self._pending_force_kf = False
                    self._trigger_force_keyframe_locked()

                hr_pi = _com_vcall(
                    self._mft,
                    24,  # IMFTransform::ProcessInput
                    ctypes.c_long,
                    [_wintypes.DWORD, ctypes.c_void_p, _wintypes.DWORD],
                    0,
                    samp,
                    0,
                )
                if hr_pi != 0:
                    self.last_error = f"ProcessInput failed: 0x{hr_pi & 0xFFFFFFFF:08X}"
                    return None
                self._frame_index += 1
                if self._is_async:
                    self._need_input_credits = max(0, self._need_input_credits - 1)
            finally:
                _com_release(samp)

            raw_out: Optional[bytes] = None
            if self._is_async:
                out_deadline = time.perf_counter() + 0.35
                while time.perf_counter() < out_deadline:
                    et = self._poll_async_event_locked(timeout_sec=0.05)
                    if et == ME_TRANSFORM_NEED_INPUT:
                        self._need_input_credits += 1
                    elif et == ME_TRANSFORM_HAVE_OUTPUT:
                        raw_out = self._pull_mft_output_locked()
                        if raw_out:
                            break
                    elif et is None:
                        break
            else:
                raw_out = self._pull_mft_output_locked()

            if raw_out:
                self._pending_outputs.append(raw_out)

            if not self._pending_outputs:
                return None

            out_chunks: List[bytes] = []
            any_kf = False
            while self._pending_outputs:
                au_raw = self._pending_outputs.popleft()
                norm, is_kf, sps, pps = normalize_h264_access_unit(au_raw, self.sps, self.pps)
                self.sps = sps
                self.pps = pps
                if norm:
                    out_chunks.append(norm)
                if is_kf:
                    any_kf = True
            if not out_chunks:
                return None
            return b"".join(out_chunks), any_kf

    def close(self) -> None:
        with self._lock:
            self._release_encoder_only_locked()
            if self._mf_started and self._mfplat is not None:
                try:
                    self._mfplat.MFShutdown()
                except Exception:
                    pass
                self._mf_started = False

    def __del__(self) -> None:
        try:
            self.close()
        except Exception:
            pass
