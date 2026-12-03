"""
AI NetController — Per-Client Stream Profile, Congestion Control & Multi-Client ABR
===================================================================================
Maintains isolated per-client viewport/quality/codec preferences and closed-loop
adaptive bitrate (ABR) state so:
  - Snapshot-only / paused preview clients NEVER downgrade active live streams.
  - Transient Wi-Fi stalls degrade gracefully (4:4:4 -> 4:2:0, quality steps
    88 -> 74 -> 60 -> 45, FPS, and scale) with hysteresis recovery rather than
    disconnecting the peer.
  - Dynamic OP_FRAME_ACK credit window (`2..4`) scales with RTT and target FPS,
    tracking `acked_seq` high-water mark accurately.
"""

from dataclasses import dataclass, field
import time
from typing import Any, Dict, Iterable, List, Optional, Tuple

from protocol_v2 import (
    CODEC_H264_ANNEXB,
    CODEC_JPEG,
    CODEC_NAME_TO_ID,
    CODEC_WEBP,
    FrameAckV2,
    MAX_FPS,
    MAX_HEIGHT,
    MAX_QUALITY,
    MAX_WIDTH,
    MIN_FPS,
    MIN_HEIGHT,
    MIN_QUALITY,
    MIN_WIDTH,
    NormalizedClientCaps,
)

QUALITY_LADDER: Tuple[int, ...] = (88, 74, 60, 45)
SCALE_LADDER: Tuple[float, ...] = (1.0, 0.85, 0.70, 0.55)
_DEFAULT_RES = (1920, 1080)
_DEFAULT_QUALITY = 80
_DEFAULT_FPS = 60


@dataclass
class ClientStreamProfile:
    """Tracks requested streaming parameters and capabilities for a single peer."""

    client_id: Any
    target_width: int = _DEFAULT_RES[0]
    target_height: int = _DEFAULT_RES[1]
    target_quality: int = _DEFAULT_QUALITY
    target_fps: int = _DEFAULT_FPS
    stream_enabled: bool = True
    is_snapshot_only: bool = False
    ack_capable: bool = False
    cap_v: int = 1
    frame_envelope: bool = False
    dirty_rects: bool = False
    codecs: Tuple[str, ...] = ("jpeg",)
    chroma: str = "auto"
    quality_mode: str = "balanced"
    preferred_monitor: Optional[int] = None

    def apply_caps(self, caps: NormalizedClientCaps) -> None:
        """Applies validated OP_VIEWPORT_RESIZE settings without letting snapshots mutate live stream config."""
        if caps.frame_ack is not None:
            self.ack_capable = caps.frame_ack
        if caps.stream_enabled is not None:
            self.stream_enabled = caps.stream_enabled
            if caps.stream_enabled:
                self.is_snapshot_only = False

        # Snapshot requests with stream_enabled=False (or never enabled) must not
        # overwrite live streaming target dimensions/quality.
        if caps.snapshot and not self.stream_enabled:
            self.is_snapshot_only = True
            return

        self.cap_v = caps.cap_v
        self.frame_envelope = caps.frame_envelope
        self.dirty_rects = caps.dirty_rects
        self.codecs = caps.codecs
        self.chroma = caps.chroma
        self.quality_mode = caps.quality_mode

        if caps.width is not None and caps.height is not None:
            self.target_width = max(MIN_WIDTH, min(MAX_WIDTH, caps.width))
            self.target_height = max(MIN_HEIGHT, min(MAX_HEIGHT, caps.height))
        else:
            if caps.max_width is not None:
                self.target_width = min(self.target_width, max(MIN_WIDTH, caps.max_width))
            if caps.max_height is not None:
                self.target_height = min(self.target_height, max(MIN_HEIGHT, caps.max_height))

        if caps.quality is not None:
            self.target_quality = max(MIN_QUALITY, min(MAX_QUALITY, caps.quality))
        if caps.fps is not None:
            self.target_fps = max(MIN_FPS, min(MAX_FPS, caps.fps))
        if caps.monitor is not None:
            self.preferred_monitor = caps.monitor


@dataclass
class EffectiveStreamTarget:
    """Resolved capture/encode parameters across active streaming clients."""

    width: int
    height: int
    quality: int
    fps: int
    chroma_444: bool
    codec_id: int
    use_frame_envelope: bool
    use_dirty_rects: bool
    active_client_count: int
    h264_bitrate_bps: int


class ClientCongestionController:
    """
    Closed-loop per-client congestion & ABR controller with hysteresis.
    Tracks EWMA send duration, ACK RTT, client decode time, write buffer depth,
    high-water `acked_seq`, and dynamic credit window (`2..4`).
    """

    def __init__(
        self,
        initial_quality: int = _DEFAULT_QUALITY,
        initial_fps: int = _DEFAULT_FPS,
    ) -> None:
        self.ewma_send_ms: float = 4.0
        self.ewma_ack_rtt_ms: float = 12.0
        self.ewma_decode_ms: float = 4.0
        self.last_write_buffer_bytes: int = 0
        self.last_queue_depth: int = 0

        self.last_sent_seq: int = 0
        self.acked_seq_hwm: int = 0
        self.unacked_count: int = 0
        self._sent_ts_by_seq: Dict[int, float] = {}
        self.last_frame_sent_ts: float = 0.0

        self._base_quality: int = max(MIN_QUALITY, min(MAX_QUALITY, int(initial_quality)))
        self._base_fps: int = max(MIN_FPS, min(MAX_FPS, int(initial_fps)))
        self._quality_tier_idx: int = 0
        self._scale_idx: int = 0
        self._fps_cap: int = self._base_fps
        self._allow_chroma_444: bool = True

        self._congestion_streak: int = 0
        self._healthy_streak: int = 0
        self._drop_streak: int = 0
        self._last_step_ts: float = 0.0
        self.total_drops: int = 0

    def set_requested_targets(self, quality: int, fps: int) -> None:
        self._base_quality = max(MIN_QUALITY, min(MAX_QUALITY, int(quality)))
        self._base_fps = max(MIN_FPS, min(MAX_FPS, int(fps)))
        if self._congestion_streak == 0:
            self._fps_cap = self._base_fps

    @property
    def effective_quality(self) -> int:
        if self._quality_tier_idx == 0:
            return self._base_quality
        return min(self._base_quality, QUALITY_LADDER[self._quality_tier_idx])

    @property
    def effective_scale(self) -> float:
        return SCALE_LADDER[self._scale_idx]

    @property
    def effective_fps(self) -> int:
        return max(MIN_FPS, min(self._base_fps, self._fps_cap))

    @property
    def allow_chroma_444(self) -> bool:
        return self._allow_chroma_444

    def credit_window(self, target_fps: Optional[int] = None) -> int:
        """
        Dynamic in-flight credit window (`2..4`):
        - Healthy LAN (`ack_rtt_ms <= 28ms`, high FPS >= 45): 4 credits for smooth pipelining
        - Moderate latency (`<= 55ms`): 3 credits
        - Congested / slow decode: 2 credits to cap bufferbloat
        """
        fps = target_fps if target_fps is not None else self.effective_fps
        if self._congestion_streak >= 2 or self.ewma_ack_rtt_ms > 55.0 or self.last_queue_depth >= 3:
            return 2
        if fps >= 45 and self.ewma_ack_rtt_ms <= 28.0 and self.ewma_decode_ms <= 16.0:
            return 4
        if fps >= 25 and self.ewma_ack_rtt_ms <= 45.0:
            return 3
        return 2

    def can_send_frame(self, now_mono: Optional[float] = None, stall_timeout_sec: float = 0.35) -> bool:
        """Checks dynamic credit window with self-healing stall recovery."""
        now = time.monotonic() if now_mono is None else now_mono
        win = self.credit_window()
        if self.unacked_count < win:
            return True
        if (now - self.last_frame_sent_ts) >= stall_timeout_sec:
            # Stall recovery: reset unacked counter so stream never deadlocks on dropped ACKs
            self.unacked_count = 0
            return True
        return False

    def on_frame_dispatched(
        self,
        seq: int,
        send_dt_ms: float = 0.0,
        write_buffer_bytes: int = 0,
        now_mono: Optional[float] = None,
    ) -> None:
        now = time.monotonic() if now_mono is None else now_mono
        if seq > self.last_sent_seq:
            self.last_sent_seq = seq
        self._sent_ts_by_seq[seq] = now
        if len(self._sent_ts_by_seq) > 32:
            oldest = min(self._sent_ts_by_seq)
            self._sent_ts_by_seq.pop(oldest, None)
        self.last_frame_sent_ts = now
        self.unacked_count += 1
        self.last_write_buffer_bytes = max(0, int(write_buffer_bytes))
        if send_dt_ms > 0.0:
            self.ewma_send_ms = (0.75 * self.ewma_send_ms) + (0.25 * float(send_dt_ms))
        self._evaluate_network_health(now)

    def on_frame_dropped(self, reason: str = "backpressure", now_mono: Optional[float] = None) -> None:
        now = time.monotonic() if now_mono is None else now_mono
        self.total_drops += 1
        self._drop_streak += 1
        self._healthy_streak = 0
        self._congestion_streak += 1
        if reason == "timeout" and self.unacked_count > 0:
            self.unacked_count = max(0, self.unacked_count - 1)
        self._maybe_step_down(now, severe=(reason == "timeout" or self._drop_streak >= 3))

    def on_frame_ack(self, ack: FrameAckV2, now_mono: Optional[float] = None) -> bool:
        """
        Processes OP_FRAME_ACK (0x0E) using `acked_seq` high-water mark so coalesced
        or out-of-order ACKs release the right number of credits cleanly.
        Returns True if stream should be woken immediately.
        """
        now = time.monotonic() if now_mono is None else now_mono
        prev_unacked = self.unacked_count

        if ack.ack_seq > self.acked_seq_hwm:
            # Compute how many frames were retired up to ack_seq
            self.acked_seq_hwm = ack.ack_seq
            outstanding_newer = sum(1 for s in self._sent_ts_by_seq if s > ack.ack_seq)
            sent_ts = self._sent_ts_by_seq.get(ack.ack_seq)
            for s in [k for k in self._sent_ts_by_seq if k <= ack.ack_seq]:
                self._sent_ts_by_seq.pop(s, None)
            if sent_ts is not None:
                rtt_ms = max(0.2, (now - sent_ts) * 1000.0)
                self.ewma_ack_rtt_ms = (0.70 * self.ewma_ack_rtt_ms) + (0.30 * rtt_ms)
            self.unacked_count = min(max(0, prev_unacked - 1), outstanding_newer)
        else:
            # Duplicate / older ACK still decrements by at most 1 if unacked > 0
            self.unacked_count = max(0, prev_unacked - 1)

        if ack.is_v2:
            if ack.decode_time_us > 0:
                dec_ms = ack.decode_time_us / 1000.0
                self.ewma_decode_ms = (0.75 * self.ewma_decode_ms) + (0.25 * dec_ms)
            self.last_queue_depth = ack.queue_depth
            if ack.dropped_delta > 0:
                self._drop_streak += ack.dropped_delta
                self._healthy_streak = 0
                self._congestion_streak += 1
            else:
                self._drop_streak = 0

        self._evaluate_network_health(now)
        return prev_unacked >= self.credit_window() or self.unacked_count == 0

    def _evaluate_network_health(self, now: float) -> None:
        frame_budget_ms = 1000.0 / max(MIN_FPS, self.effective_fps)
        congested = (
            self.ewma_ack_rtt_ms > max(65.0, frame_budget_ms * 2.5)
            or self.ewma_send_ms > max(25.0, frame_budget_ms * 1.1)
            or self.last_write_buffer_bytes > 524_288
            or self.last_queue_depth >= 3
        )
        healthy = (
            self.ewma_ack_rtt_ms < 35.0
            and self.ewma_send_ms < max(12.0, frame_budget_ms * 0.65)
            and self.last_write_buffer_bytes < 131_072
            and self.last_queue_depth <= 1
            and self._drop_streak == 0
        )

        if congested:
            self._congestion_streak += 1
            self._healthy_streak = 0
            if self._congestion_streak >= 3:
                self._maybe_step_down(now, severe=False)
        elif healthy:
            self._healthy_streak += 1
            self._congestion_streak = max(0, self._congestion_streak - 1)
            if self._healthy_streak >= 12:
                self._maybe_step_up(now)

    def _maybe_step_down(self, now: float, severe: bool = False) -> None:
        min_interval = 0.25 if severe else 0.60
        if (now - self._last_step_ts) < min_interval:
            return
        self._last_step_ts = now
        self._congestion_streak = 0

        # Step 1: Drop 4:4:4 chroma first (~25-30% smaller frames with minimal motion impact)
        if self._allow_chroma_444:
            self._allow_chroma_444 = False
            return
        # Step 2: Step down JPEG/WebP quality ladder (88 -> 74 -> 60 -> 45)
        if self._quality_tier_idx < len(QUALITY_LADDER) - 1:
            self._quality_tier_idx += 1
            return
        # Step 3: Reduce FPS smoothly before sacrificing spatial resolution
        if self._fps_cap > 30:
            self._fps_cap = max(30, self._fps_cap // 2)
            return
        if self._fps_cap > 15:
            self._fps_cap = 15
            return
        # Step 4: Last resort spatial scale step-down
        if self._scale_idx < len(SCALE_LADDER) - 1:
            self._scale_idx += 1

    def _maybe_step_up(self, now: float) -> None:
        if (now - self._last_step_ts) < 2.0:
            return
        self._last_step_ts = now
        self._healthy_streak = 0

        # Recover in reverse priority: scale -> fps -> quality -> chroma 4:4:4
        if self._scale_idx > 0:
            self._scale_idx -= 1
            return
        if self._fps_cap < self._base_fps:
            self._fps_cap = min(self._base_fps, self._fps_cap + 15)
            return
        if self._quality_tier_idx > 0:
            self._quality_tier_idx -= 1
            return
        if not self._allow_chroma_444:
            self._allow_chroma_444 = True


class StreamAbrManager:
    """
    Coordinates per-client profiles & congestion controllers across all connected peers,
    computing effective capture/encode targets from ACTIVE live-streaming peers only.
    """

    def __init__(
        self,
        default_width: int = _DEFAULT_RES[0],
        default_height: int = _DEFAULT_RES[1],
        default_quality: int = _DEFAULT_QUALITY,
        default_fps: int = _DEFAULT_FPS,
    ) -> None:
        self.default_width = max(MIN_WIDTH, min(MAX_WIDTH, int(default_width)))
        self.default_height = max(MIN_HEIGHT, min(MAX_HEIGHT, int(default_height)))
        self.default_quality = max(MIN_QUALITY, min(MAX_QUALITY, int(default_quality)))
        self.default_fps = max(MIN_FPS, min(MAX_FPS, int(default_fps)))
        self._profiles: Dict[Any, ClientStreamProfile] = {}
        self._controllers: Dict[Any, ClientCongestionController] = {}

    def register_client(self, client_id: Any) -> ClientStreamProfile:
        profile = self._profiles.get(client_id)
        if profile is None:
            profile = ClientStreamProfile(
                client_id=client_id,
                target_width=self.default_width,
                target_height=self.default_height,
                target_quality=self.default_quality,
                target_fps=self.default_fps,
            )
            self._profiles[client_id] = profile
            self._controllers[client_id] = ClientCongestionController(
                initial_quality=self.default_quality,
                initial_fps=self.default_fps,
            )
        return profile

    def remove_client(self, client_id: Any) -> None:
        self._profiles.pop(client_id, None)
        self._controllers.pop(client_id, None)

    def get_profile(self, client_id: Any) -> ClientStreamProfile:
        return self.register_client(client_id)

    def get_controller(self, client_id: Any) -> ClientCongestionController:
        self.register_client(client_id)
        return self._controllers[client_id]

    def apply_viewport_caps(self, client_id: Any, caps: NormalizedClientCaps) -> ClientStreamProfile:
        profile = self.register_client(client_id)
        profile.apply_caps(caps)
        ctrl = self._controllers[client_id]
        if not (caps.snapshot and not profile.stream_enabled):
            ctrl.set_requested_targets(profile.target_quality, profile.target_fps)
        return profile

    def get_active_live_profiles(self, ready_clients: Optional[Iterable[Any]] = None) -> List[ClientStreamProfile]:
        if ready_clients is not None:
            out: List[ClientStreamProfile] = []
            for cid in ready_clients:
                prof = self.register_client(cid)
                if prof.stream_enabled and not prof.is_snapshot_only:
                    out.append(prof)
            return out
        return [
            p for p in self._profiles.values()
            if p.stream_enabled and not p.is_snapshot_only
        ]

    def compute_effective_target(
        self,
        ready_clients: Optional[Iterable[Any]] = None,
        *,
        h264_available: bool = False,
        webp_available: bool = True,
        is_settling: bool = False,
    ) -> EffectiveStreamTarget:
        """
        Computes the effective stream target across active live-streaming clients.
        - Never allows paused/snapshot clients to downgrade live streams.
        - Preserves highest active requested resolution so desktop clarity isn't
          clipped by a smaller secondary viewer.
        - Applies ABR scale/quality/FPS/chroma from active client controllers.
        """
        live_profiles = self.get_active_live_profiles(ready_clients)
        if not live_profiles:
            return EffectiveStreamTarget(
                width=self.default_width,
                height=self.default_height,
                quality=self.default_quality,
                fps=self.default_fps,
                chroma_444=True,
                codec_id=CODEC_JPEG,
                use_frame_envelope=False,
                use_dirty_rects=False,
                active_client_count=0,
                h264_bitrate_bps=8_000_000,
            )

        req_w = max(p.target_width for p in live_profiles)
        req_h = max(p.target_height for p in live_profiles)
        req_fps = max(p.target_fps for p in live_profiles)

        # Apply the mildest ABR scale/quality across active live clients, or single client directly
        scales = [self._controllers[p.client_id].effective_scale for p in live_profiles]
        eff_scale = min(scales) if len(scales) == 1 else max(scales)
        eff_w = max(MIN_WIDTH, int(round(req_w * eff_scale)) & ~1)
        eff_h = max(MIN_HEIGHT, int(round(req_h * eff_scale)) & ~1)

        eff_qualities = [self._controllers[p.client_id].effective_quality for p in live_profiles]
        eff_q = min(eff_qualities) if len(eff_qualities) == 1 else max(eff_qualities)

        eff_fps_list = [self._controllers[p.client_id].effective_fps for p in live_profiles]
        eff_fps = min(req_fps, max(eff_fps_list))

        use_envelope = all(p.frame_envelope for p in live_profiles)
        use_dirty_rects = use_envelope and all(p.dirty_rects for p in live_profiles)

        # Chroma 4:4:4 decision
        abr_allows_444 = all(self._controllers[p.client_id].allow_chroma_444 for p in live_profiles)
        any_forced_420 = any(p.chroma == "420" for p in live_profiles)
        any_sharp = any(p.chroma == "444" or p.quality_mode == "sharp" for p in live_profiles)
        if any_forced_420:
            chroma_444 = False
        elif any_sharp:
            chroma_444 = abr_allows_444 or is_settling
        else:
            chroma_444 = abr_allows_444 and (is_settling or eff_q >= 78)

        # Codec negotiation (common intersection across active v2 clients)
        codec_id = CODEC_JPEG
        if use_envelope:
            common_codecs = set(live_profiles[0].codecs)
            for p in live_profiles[1:]:
                common_codecs &= set(p.codecs)
            all_smooth_or_auto = not any(p.quality_mode == "sharp" and p.chroma == "444" for p in live_profiles)
            if h264_available and "h264" in common_codecs and all_smooth_or_auto and not is_settling:
                codec_id = CODEC_H264_ANNEXB
            elif webp_available and "webp" in common_codecs and is_settling:
                codec_id = CODEC_WEBP
            elif "jpeg" in common_codecs:
                codec_id = CODEC_JPEG
            else:
                first = next(iter(common_codecs), "jpeg")
                codec_id = CODEC_NAME_TO_ID.get(first, CODEC_JPEG)

        # Compute target H.264 bitrate scaled by pixel count, FPS, and ABR quality
        pixels = eff_w * eff_h
        base_bps = max(2_500_000, min(35_000_000, int((pixels * eff_fps * 0.12) * (eff_q / 80.0))))

        return EffectiveStreamTarget(
            width=eff_w,
            height=eff_h,
            quality=eff_q,
            fps=eff_fps,
            chroma_444=chroma_444,
            codec_id=codec_id,
            use_frame_envelope=use_envelope,
            use_dirty_rects=use_dirty_rects,
            active_client_count=len(live_profiles),
            h264_bitrate_bps=base_bps,
        )
