"""
AI NetController — Wire Protocol v2 Framing, Envelopes & Capabilities
===================================================================
Implements the locked Protocol v2 wire contract layered cleanly onto the
canonical 12-byte (`!2sBBII`) header without breaking legacy v1 clients:

- `FLAG_FRAME_META = 0x10` in the 12-byte outer header indicates an 18-byte
  `FrameEnvelope` (`!BBHHQHBB`) prefix inside `OP_FRAME (0x03)` plaintext.
- Supports full-frame JPEG / WebP / H.264 Annex-B / HEVC Annex-B as well as
  12-byte (`!HHHHI`) dirty-rect tile batches (`1..64` tiles per frame).
- Extended `OP_FRAME_ACK (0x0E)` parser supporting legacy 4-byte `!I`, JSON
  `{"ack_seq": ...}`, and 12-byte `!IIHH` (`ack_seq`, `decode_time_us`,
  `queue_depth`, `dropped_delta`).
- Strict `OP_VIEWPORT_RESIZE (0x0A)` capability normalization.
"""

from dataclasses import dataclass
import json
import math
import struct
from typing import Any, Dict, List, Optional, Sequence, Tuple

# Outer 12-byte wire header constants (mirrors agent.py / network_fuzzer_shield.py)
MAGIC = b"\xC5\x71"
OUTER_HEADER_STRUCT = struct.Struct("!2sBBII")
OUTER_HEADER_SIZE = OUTER_HEADER_STRUCT.size
MAX_PAYLOAD_SIZE = 10 * 1024 * 1024  # 10 MiB

# Outer header flags bitmask
FLAG_NONE = 0x00
FLAG_COMPRESSED = 0x01
FLAG_ENCRYPTED = 0x02
FLAG_IS_FRAGMENTED = 0x04
FLAG_IS_LAST_FRAGMENT = 0x08
FLAG_FRAME_META = 0x10

# Frame Envelope v1 (18 bytes Big-Endian)
ENVELOPE_VERSION = 1
FRAME_ENVELOPE_STRUCT = struct.Struct("!BBHHQHBB")
FRAME_ENVELOPE_SIZE = FRAME_ENVELOPE_STRUCT.size  # 18 bytes

# Codec IDs (lower 4 bits of ver_codec)
CODEC_JPEG = 0
CODEC_WEBP = 1
CODEC_H264_ANNEXB = 2
CODEC_HEVC_ANNEXB = 3

CODEC_NAME_TO_ID: Dict[str, int] = {
    "jpeg": CODEC_JPEG,
    "jpg": CODEC_JPEG,
    "webp": CODEC_WEBP,
    "h264": CODEC_H264_ANNEXB,
    "h264_annexb": CODEC_H264_ANNEXB,
    "avc": CODEC_H264_ANNEXB,
    "hevc": CODEC_HEVC_ANNEXB,
    "h265": CODEC_HEVC_ANNEXB,
    "hevc_annexb": CODEC_HEVC_ANNEXB,
}

CODEC_ID_TO_NAME: Dict[int, str] = {
    CODEC_JPEG: "jpeg",
    CODEC_WEBP: "webp",
    CODEC_H264_ANNEXB: "h264",
    CODEC_HEVC_ANNEXB: "hevc",
}

# Frame Metadata Flags
FRAME_FLAG_KEYFRAME = 0x01
FRAME_FLAG_DIRTY_RECTS = 0x02
FRAME_FLAG_CHROMA_444 = 0x04
FRAME_FLAG_SETTLING = 0x08
VALID_FRAME_FLAGS_MASK = (
    FRAME_FLAG_KEYFRAME
    | FRAME_FLAG_DIRTY_RECTS
    | FRAME_FLAG_CHROMA_444
    | FRAME_FLAG_SETTLING
)

# Dirty-rect tile header (12 bytes Big-Endian): x, y, tile_w, tile_h, tile_len
TILE_HEADER_STRUCT = struct.Struct("!HHHHI")
TILE_HEADER_SIZE = TILE_HEADER_STRUCT.size
MAX_DIRTY_RECT_TILES = 64

# Extended OP_FRAME_ACK (0x0E) structs
FRAME_ACK_V1_STRUCT = struct.Struct("!I")
FRAME_ACK_V2_STRUCT = struct.Struct("!IIHH")
FRAME_ACK_V2_SIZE = FRAME_ACK_V2_STRUCT.size  # 12 bytes

# Bounds for OP_VIEWPORT_RESIZE (0x0A) normalization
MIN_WIDTH = 160
MAX_WIDTH = 7680
MIN_HEIGHT = 90
MAX_HEIGHT = 4320
MIN_QUALITY = 10
MAX_QUALITY = 100
MIN_FPS = 5
MAX_FPS = 120
VALID_CHROMA_MODES = ("auto", "444", "420")
VALID_QUALITY_MODES = ("sharp", "balanced", "smooth")


@dataclass(frozen=True)
class FrameEnvelope:
    """Decoded 18-byte Protocol v2 OP_FRAME metadata header."""

    version: int
    codec_id: int
    frame_flags: int
    width: int
    height: int
    capture_ts_us: int
    rect_count: int
    quality: int
    reserved: int = 0

    @property
    def is_keyframe(self) -> bool:
        return bool(self.frame_flags & FRAME_FLAG_KEYFRAME)

    @property
    def is_dirty_rects(self) -> bool:
        return bool(self.frame_flags & FRAME_FLAG_DIRTY_RECTS)

    @property
    def is_chroma_444(self) -> bool:
        return bool(self.frame_flags & FRAME_FLAG_CHROMA_444)

    @property
    def is_settling(self) -> bool:
        return bool(self.frame_flags & FRAME_FLAG_SETTLING)

    @property
    def codec_name(self) -> str:
        return CODEC_ID_TO_NAME.get(self.codec_id, f"unknown({self.codec_id})")


@dataclass(frozen=True)
class DirtyRectTile:
    """Single dirty-rectangle encoded tile within a DIRTY_RECTS OP_FRAME."""

    x: int
    y: int
    width: int
    height: int
    data: bytes


@dataclass(frozen=True)
class FrameAckV2:
    """Parsed OP_FRAME_ACK (0x0E) feedback from client."""

    ack_seq: int
    decode_time_us: int = 0
    queue_depth: int = 0
    dropped_delta: int = 0
    is_v2: bool = False


@dataclass(frozen=True)
class NormalizedClientCaps:
    """Validated streaming preferences & v2 capabilities from OP_VIEWPORT_RESIZE."""

    cap_v: int
    frame_envelope: bool
    dirty_rects: bool
    codecs: Tuple[str, ...]
    chroma: str
    quality_mode: str
    width: Optional[int] = None
    height: Optional[int] = None
    max_width: Optional[int] = None
    max_height: Optional[int] = None
    quality: Optional[int] = None
    fps: Optional[int] = None
    stream_enabled: Optional[bool] = None
    frame_ack: Optional[bool] = None
    monitor: Optional[int] = None
    snapshot: bool = False


def _validate_envelope_fields(
    codec_id: int,
    frame_flags: int,
    width: int,
    height: int,
    capture_ts_us: int,
    rect_count: int,
    quality: int,
    reserved: int,
) -> None:
    if codec_id not in CODEC_ID_TO_NAME:
        raise ValueError(f"Unsupported codec_id: {codec_id}")
    if frame_flags < 0 or frame_flags > 0xFF:
        raise ValueError(f"Invalid frame_flags: {frame_flags}")
    if not (1 <= width <= 0xFFFF) or not (1 <= height <= 0xFFFF):
        raise ValueError(f"Invalid frame dimensions: {width}x{height}")
    if width > MAX_WIDTH or height > MAX_HEIGHT:
        raise ValueError(f"Frame dimensions exceed max {MAX_WIDTH}x{MAX_HEIGHT}: {width}x{height}")
    if capture_ts_us < 0 or capture_ts_us > 0xFFFFFFFFFFFFFFFF:
        raise ValueError(f"Invalid capture_ts_us: {capture_ts_us}")
    if not (0 <= rect_count <= 0xFFFF):
        raise ValueError(f"Invalid rect_count: {rect_count}")
    if frame_flags & FRAME_FLAG_DIRTY_RECTS:
        if not (1 <= rect_count <= MAX_DIRTY_RECT_TILES):
            raise ValueError(
                f"DIRTY_RECTS frame requires 1..{MAX_DIRTY_RECT_TILES} rects, got {rect_count}"
            )
        if codec_id not in (CODEC_JPEG, CODEC_WEBP):
            raise ValueError("DIRTY_RECTS frames only support JPEG or WebP tile payloads")
    elif rect_count != 0:
        raise ValueError(f"Non-dirty-rect frame must have rect_count == 0, got {rect_count}")
    if not (0 <= quality <= 100):
        raise ValueError(f"Invalid quality: {quality}")
    if not (0 <= reserved <= 0xFF):
        raise ValueError(f"Invalid reserved byte: {reserved}")


def pack_frame_envelope(
    codec_id: int,
    frame_flags: int,
    width: int,
    height: int,
    capture_ts_us: int,
    payload: bytes,
    *,
    rect_count: int = 0,
    quality: int = 80,
    version: int = ENVELOPE_VERSION,
    reserved: int = 0,
) -> bytes:
    """Packs an 18-byte FrameEnvelope header + media payload (or packed tiles)."""
    if version != ENVELOPE_VERSION:
        raise ValueError(f"Unsupported envelope version: {version}")
    if not isinstance(payload, (bytes, bytearray, memoryview)):
        raise TypeError("payload must be bytes-like")
    _validate_envelope_fields(
        codec_id, frame_flags, width, height, capture_ts_us, rect_count, quality, reserved
    )
    payload_bytes = bytes(payload)
    if not payload_bytes:
        raise ValueError("FrameEnvelope payload must not be empty")
    if FRAME_ENVELOPE_SIZE + len(payload_bytes) > MAX_PAYLOAD_SIZE:
        raise ValueError("FrameEnvelope + payload exceeds MAX_PAYLOAD_SIZE (10 MiB)")

    ver_codec = ((version & 0x0F) << 4) | (codec_id & 0x0F)
    hdr = FRAME_ENVELOPE_STRUCT.pack(
        ver_codec,
        frame_flags,
        width,
        height,
        capture_ts_us,
        rect_count,
        quality,
        reserved,
    )
    return hdr + payload_bytes


def unpack_frame_envelope(data: bytes) -> Tuple[FrameEnvelope, bytes]:
    """Unpacks and strictly validates an 18-byte FrameEnvelope header and remaining body."""
    if not isinstance(data, (bytes, bytearray, memoryview)):
        raise TypeError("data must be bytes-like")
    mv = memoryview(data)
    if len(mv) < FRAME_ENVELOPE_SIZE:
        raise ValueError(
            f"Truncated FrameEnvelope: expected >= {FRAME_ENVELOPE_SIZE} bytes, got {len(mv)}"
        )
    if len(mv) > MAX_PAYLOAD_SIZE:
        raise ValueError(f"FrameEnvelope exceeds MAX_PAYLOAD_SIZE ({len(mv)} > {MAX_PAYLOAD_SIZE})")

    (
        ver_codec,
        frame_flags,
        width,
        height,
        capture_ts_us,
        rect_count,
        quality,
        reserved,
    ) = FRAME_ENVELOPE_STRUCT.unpack_from(mv, 0)

    version = (ver_codec >> 4) & 0x0F
    codec_id = ver_codec & 0x0F
    if version != ENVELOPE_VERSION:
        raise ValueError(f"Unsupported FrameEnvelope version: {version}")

    _validate_envelope_fields(
        codec_id, frame_flags, width, height, capture_ts_us, rect_count, quality, reserved
    )
    body = bytes(mv[FRAME_ENVELOPE_SIZE:])
    if not body:
        raise ValueError("FrameEnvelope body is empty")

    env = FrameEnvelope(
        version=version,
        codec_id=codec_id,
        frame_flags=frame_flags,
        width=width,
        height=height,
        capture_ts_us=capture_ts_us,
        rect_count=rect_count,
        quality=quality,
        reserved=reserved,
    )
    return env, body


def pack_dirty_rect_tiles(
    tiles: Sequence[DirtyRectTile],
    frame_width: int,
    frame_height: int,
) -> bytes:
    """Serializes 1..64 DirtyRectTile records with strict frame-bounds validation."""
    if not tiles:
        raise ValueError("At least 1 DirtyRectTile is required")
    if len(tiles) > MAX_DIRTY_RECT_TILES:
        raise ValueError(f"Too many dirty rect tiles: {len(tiles)} > {MAX_DIRTY_RECT_TILES}")
    if not (1 <= frame_width <= MAX_WIDTH) or not (1 <= frame_height <= MAX_HEIGHT):
        raise ValueError(f"Invalid frame bounds: {frame_width}x{frame_height}")

    parts: List[bytes] = []
    total_len = 0
    for tile in tiles:
        if not isinstance(tile.data, (bytes, bytearray, memoryview)) or len(tile.data) == 0:
            raise ValueError("DirtyRectTile data must be non-empty bytes")
        if tile.x < 0 or tile.y < 0 or tile.width <= 0 or tile.height <= 0:
            raise ValueError(
                f"Invalid tile geometry: ({tile.x}, {tile.y}, {tile.width}, {tile.height})"
            )
        if tile.x + tile.width > frame_width or tile.y + tile.height > frame_height:
            raise ValueError(
                f"Tile ({tile.x}, {tile.y}, {tile.width}x{tile.height}) exceeds frame {frame_width}x{frame_height}"
            )
        tile_bytes = bytes(tile.data)
        tlen = len(tile_bytes)
        parts.append(TILE_HEADER_STRUCT.pack(tile.x, tile.y, tile.width, tile.height, tlen))
        parts.append(tile_bytes)
        total_len += TILE_HEADER_SIZE + tlen
        if FRAME_ENVELOPE_SIZE + total_len > MAX_PAYLOAD_SIZE:
            raise ValueError("Packed dirty-rect tiles exceed MAX_PAYLOAD_SIZE")

    return b"".join(parts)


def unpack_dirty_rect_tiles(body: bytes, envelope: FrameEnvelope) -> List[DirtyRectTile]:
    """Unpacks and validates all dirty-rect tile records against the FrameEnvelope."""
    if not envelope.is_dirty_rects:
        raise ValueError("Envelope does not have FRAME_FLAG_DIRTY_RECTS set")
    if not (1 <= envelope.rect_count <= MAX_DIRTY_RECT_TILES):
        raise ValueError(f"Invalid envelope rect_count: {envelope.rect_count}")

    mv = memoryview(body)
    offset = 0
    total = len(mv)
    tiles: List[DirtyRectTile] = []

    for idx in range(envelope.rect_count):
        if offset + TILE_HEADER_SIZE > total:
            raise ValueError(f"Truncated tile header at tile index {idx}")
        x, y, tw, th, tlen = TILE_HEADER_STRUCT.unpack_from(mv, offset)
        offset += TILE_HEADER_SIZE
        if tw <= 0 or th <= 0:
            raise ValueError(f"Zero-sized tile at index {idx}: {tw}x{th}")
        if x + tw > envelope.width or y + th > envelope.height:
            raise ValueError(
                f"Tile {idx} ({x},{y} {tw}x{th}) out of frame bounds {envelope.width}x{envelope.height}"
            )
        if tlen == 0 or offset + tlen > total:
            raise ValueError(f"Invalid or truncated tile payload length {tlen} at index {idx}")
        tile_bytes = bytes(mv[offset : offset + tlen])
        offset += tlen
        tiles.append(DirtyRectTile(x=x, y=y, width=tw, height=th, data=tile_bytes))

    if offset != total:
        raise ValueError(f"Trailing bytes after dirty-rect tiles: {total - offset} unparsed bytes")
    return tiles


def pack_frame_ack_v2(
    ack_seq: int,
    decode_time_us: int = 0,
    queue_depth: int = 0,
    dropped_delta: int = 0,
) -> bytes:
    """Packs the 12-byte OP_FRAME_ACK (0x0E) v2 payload (`!IIHH`)."""
    seq_u32 = max(0, min(0xFFFFFFFF, int(ack_seq)))
    dec_u32 = max(0, min(0xFFFFFFFF, int(decode_time_us)))
    q_u16 = max(0, min(0xFFFF, int(queue_depth)))
    drop_u16 = max(0, min(0xFFFF, int(dropped_delta)))
    return FRAME_ACK_V2_STRUCT.pack(seq_u32, dec_u32, q_u16, drop_u16)


def parse_frame_ack(payload: bytes) -> Optional[FrameAckV2]:
    """
    Parses OP_FRAME_ACK (0x0E) in any supported encoding:
      1. Legacy 4-byte `!I` (`ack_seq`)
      2. Extended 12-byte `!IIHH` (`ack_seq`, `decode_time_us`, `queue_depth`, `dropped_delta`)
      3. JSON object with `"ack_seq"` and optional v2 telemetry keys
    Returns None if malformed.
    """
    if not isinstance(payload, (bytes, bytearray, memoryview)):
        return None
    raw = bytes(payload)
    if not raw:
        return None
    stripped = raw.lstrip()

    if len(raw) == FRAME_ACK_V2_SIZE and not stripped.startswith(b"{"):
        ack_seq, decode_us, q_depth, dropped = FRAME_ACK_V2_STRUCT.unpack(raw)
        return FrameAckV2(
            ack_seq=ack_seq,
            decode_time_us=decode_us,
            queue_depth=q_depth,
            dropped_delta=dropped,
            is_v2=True,
        )

    if len(raw) == FRAME_ACK_V1_STRUCT.size and not stripped.startswith(b"{"):
        (ack_seq,) = FRAME_ACK_V1_STRUCT.unpack(raw)
        return FrameAckV2(ack_seq=ack_seq, is_v2=False)

    if stripped.startswith(b"{"):
        try:
            data = json.loads(stripped.decode("utf-8"))
        except Exception:
            return None
        if not isinstance(data, dict) or "ack_seq" not in data:
            return None
        ack_seq = _safe_bounded_int(data.get("ack_seq"), 0, 0xFFFFFFFF)
        if ack_seq is None:
            return None
        dec_us = _safe_bounded_int(data.get("decode_time_us"), 0, 0xFFFFFFFF) or 0
        q_depth = _safe_bounded_int(data.get("queue_depth"), 0, 0xFFFF) or 0
        dropped = _safe_bounded_int(data.get("dropped_delta"), 0, 0xFFFF) or 0
        is_v2 = any(k in data for k in ("decode_time_us", "queue_depth", "dropped_delta"))
        return FrameAckV2(
            ack_seq=ack_seq,
            decode_time_us=dec_us,
            queue_depth=q_depth,
            dropped_delta=dropped,
            is_v2=is_v2,
        )

    return None


def _safe_bounded_int(val: Any, lo: int, hi: int) -> Optional[int]:
    if val is None or isinstance(val, bool):
        return None
    try:
        f = float(val)
        if not math.isfinite(f):
            return None
        return max(lo, min(hi, int(round(f))))
    except (TypeError, ValueError):
        return None


def _normalize_codecs(raw_codecs: Any) -> Tuple[str, ...]:
    if not isinstance(raw_codecs, (list, tuple)):
        return ("jpeg",)
    out: List[str] = []
    seen = set()
    for item in raw_codecs:
        if not isinstance(item, str):
            continue
        cid = CODEC_NAME_TO_ID.get(item.strip().lower())
        if cid is None:
            continue
        canonical = CODEC_ID_TO_NAME[cid]
        if canonical not in seen:
            seen.add(canonical)
            out.append(canonical)
    if "jpeg" not in seen:
        out.append("jpeg")
    return tuple(out)


def normalize_client_caps(data: Dict[str, Any]) -> NormalizedClientCaps:
    """
    Validates and clamps OP_VIEWPORT_RESIZE (0x0A) JSON payloads, preserving full
    backwards compatibility with v1 clients omitting `cap_v` or `frame_envelope`.
    """
    if not isinstance(data, dict):
        raise TypeError("OP_VIEWPORT_RESIZE payload must be a dict")

    cap_v = _safe_bounded_int(data.get("cap_v"), 1, 16) or 1
    raw_env = data.get("frame_envelope")
    frame_envelope = bool(raw_env) if raw_env is not None else (cap_v >= 2)
    if cap_v < 2 and raw_env is not True:
        frame_envelope = False

    raw_dirty = data.get("dirty_rects")
    dirty_rects = bool(raw_dirty) if raw_dirty is not None else (cap_v >= 2 and frame_envelope)
    if not frame_envelope:
        dirty_rects = False

    codecs = _normalize_codecs(data.get("codecs")) if frame_envelope else ("jpeg",)

    raw_chroma = str(data.get("chroma") or "auto").strip().lower()
    chroma = raw_chroma if raw_chroma in VALID_CHROMA_MODES else "auto"

    raw_qmode = str(data.get("quality_mode") or "balanced").strip().lower()
    quality_mode = raw_qmode if raw_qmode in VALID_QUALITY_MODES else "balanced"

    width = _safe_bounded_int(data.get("width"), MIN_WIDTH, MAX_WIDTH)
    height = _safe_bounded_int(data.get("height"), MIN_HEIGHT, MAX_HEIGHT)
    max_width = _safe_bounded_int(data.get("max_width"), MIN_WIDTH, MAX_WIDTH)
    max_height = _safe_bounded_int(data.get("max_height"), MIN_HEIGHT, MAX_HEIGHT)

    if width is not None and max_width is not None:
        width = min(width, max_width)
    if height is not None and max_height is not None:
        height = min(height, max_height)

    quality = _safe_bounded_int(data.get("quality"), MIN_QUALITY, MAX_QUALITY)
    fps = _safe_bounded_int(data.get("fps"), MIN_FPS, MAX_FPS)
    stream_enabled = bool(data["stream_enabled"]) if "stream_enabled" in data else None
    frame_ack = bool(data["frame_ack"]) if "frame_ack" in data else None
    monitor = _safe_bounded_int(data.get("monitor"), 1, 64)
    snapshot = bool(data.get("snapshot", False))

    return NormalizedClientCaps(
        cap_v=cap_v,
        frame_envelope=frame_envelope,
        dirty_rects=dirty_rects,
        codecs=codecs,
        chroma=chroma,
        quality_mode=quality_mode,
        width=width,
        height=height,
        max_width=max_width,
        max_height=max_height,
        quality=quality,
        fps=fps,
        stream_enabled=stream_enabled,
        frame_ack=frame_ack,
        monitor=monitor,
        snapshot=snapshot,
    )
