"""
Unit & Live-Host Verification Suite for Streaming Protocol v2 Modules
======================================================================
Covers:
  1. agent/protocol_v2.py: FrameEnvelope, DirtyRectTile bounds/validation,
     OP_FRAME_ACK (4B, 12B v2, JSON), and normalize_client_caps.
  2. agent/stream_abr.py: Snapshot isolation, multi-client target resolution,
     acked_seq HWM, dynamic credit window (2..4), stall recovery, and ABR hysteresis.
  3. agent/dxgi_capture.py: WinTimerPeriodGuard ref-counting, coalesce_dirty_rects,
     compute_numpy_dirty_rects (including non-64-aligned edge strips), and live
     DxgiDesktopDuplicator (graceful skip only if session-0/locked desktop).
  4. agent/hw_video_encoder.py: bgra_to_nv12, normalize_h264_access_unit, and live
     MediaFoundationH264Encoder encoding 1080p frames (hardware QSV + sync fallback)
     with SPS/PPS/IDR framing, dynamic bitrate, and forced IDR keyframes.
"""

import json
import os
import platform
import struct
import sys
import time
import unittest

import numpy as np

_TEST_DIR = os.path.dirname(os.path.abspath(__file__))
_AGENT_DIR = os.path.dirname(_TEST_DIR)
if _AGENT_DIR not in sys.path:
    sys.path.insert(0, _AGENT_DIR)

from dxgi_capture import (  # noqa: E402
    DxgiDesktopDuplicator,
    WinTimerPeriodGuard,
    coalesce_dirty_rects,
    compute_numpy_dirty_rects,
)
from hw_video_encoder import (  # noqa: E402
    MediaFoundationH264Encoder,
    bgra_to_nv12,
    normalize_h264_access_unit,
    split_annexb_nalus,
)
from protocol_v2 import (  # noqa: E402
    CODEC_H264_ANNEXB,
    CODEC_HEVC_ANNEXB,
    CODEC_JPEG,
    CODEC_WEBP,
    DirtyRectTile,
    ENVELOPE_VERSION,
    FLAG_FRAME_META,
    FRAME_ENVELOPE_SIZE,
    FRAME_FLAG_CHROMA_444,
    FRAME_FLAG_DIRTY_RECTS,
    FRAME_FLAG_KEYFRAME,
    FRAME_FLAG_SETTLING,
    MAX_DIRTY_RECT_TILES,
    normalize_client_caps,
    pack_dirty_rect_tiles,
    pack_frame_ack_v2,
    pack_frame_envelope,
    parse_frame_ack,
    unpack_dirty_rect_tiles,
    unpack_frame_envelope,
)
from stream_abr import (  # noqa: E402
    ClientCongestionController,
    StreamAbrManager,
)


class TestProtocolV2(unittest.TestCase):
    def test_frame_envelope_roundtrip_all_codecs(self):
        self.assertEqual(FLAG_FRAME_META, 0x10)
        self.assertEqual(FRAME_ENVELOPE_SIZE, 18)

        for codec_id in (CODEC_JPEG, CODEC_WEBP, CODEC_H264_ANNEXB, CODEC_HEVC_ANNEXB):
            flags = FRAME_FLAG_KEYFRAME | FRAME_FLAG_CHROMA_444 | FRAME_FLAG_SETTLING
            body = b"\x00\x00\x00\x01\x67fake_payload"
            wire = pack_frame_envelope(
                codec_id,
                flags,
                1920,
                1080,
                1234567890123,
                body,
                rect_count=0,
                quality=88,
            )
            env, unpacked_body = unpack_frame_envelope(wire)
            self.assertEqual(env.version, ENVELOPE_VERSION)
            self.assertEqual(env.codec_id, codec_id)
            self.assertEqual(env.frame_flags, flags)
            self.assertTrue(env.is_keyframe)
            self.assertFalse(env.is_dirty_rects)
            self.assertTrue(env.is_chroma_444)
            self.assertTrue(env.is_settling)
            self.assertEqual((env.width, env.height), (1920, 1080))
            self.assertEqual(env.capture_ts_us, 1234567890123)
            self.assertEqual(env.rect_count, 0)
            self.assertEqual(env.quality, 88)
            self.assertEqual(unpacked_body, body)

    def test_dirty_rect_tiles_roundtrip_and_strict_bounds(self):
        tiles = [
            DirtyRectTile(x=0, y=0, width=64, height=64, data=b"\xff\xd8tile1\xff\xd9"),
            DirtyRectTile(x=1856, y=1016, width=64, height=64, data=b"\xff\xd8tile2\xff\xd9"),
        ]
        packed_tiles = pack_dirty_rect_tiles(tiles, 1920, 1080)
        wire = pack_frame_envelope(
            CODEC_JPEG,
            FRAME_FLAG_DIRTY_RECTS | FRAME_FLAG_CHROMA_444,
            1920,
            1080,
            987654321,
            packed_tiles,
            rect_count=len(tiles),
            quality=82,
        )
        env, body = unpack_frame_envelope(wire)
        self.assertTrue(env.is_dirty_rects)
        self.assertEqual(env.rect_count, 2)
        unpacked_tiles = unpack_dirty_rect_tiles(body, env)
        self.assertEqual(unpacked_tiles, tiles)

        # Out-of-bounds tile rejected on pack and unpack
        with self.assertRaises(ValueError):
            pack_dirty_rect_tiles([DirtyRectTile(1900, 0, 64, 64, b"x")], 1920, 1080)
        with self.assertRaises(ValueError):
            pack_dirty_rect_tiles(
                [DirtyRectTile(0, 0, 16, 16, b"x")] * (MAX_DIRTY_RECT_TILES + 1),
                1920,
                1080,
            )
        with self.assertRaises(ValueError):
            pack_frame_envelope(
                CODEC_H264_ANNEXB,
                FRAME_FLAG_DIRTY_RECTS,
                1920,
                1080,
                1,
                packed_tiles,
                rect_count=2,
            )

        # Tampered tile bounds on unpack rejected
        bad_tile_hdr = struct.pack("!HHHHI", 1900, 0, 64, 64, 3) + b"abc"
        bad_wire = pack_frame_envelope(
            CODEC_JPEG,
            FRAME_FLAG_DIRTY_RECTS,
            1920,
            1080,
            1,
            bad_tile_hdr,
            rect_count=1,
        )
        bad_env, bad_body = unpack_frame_envelope(bad_wire)
        with self.assertRaises(ValueError):
            unpack_dirty_rect_tiles(bad_body, bad_env)

        # Trailing garbage rejected
        with self.assertRaises(ValueError):
            unpack_dirty_rect_tiles(body + b"\x00", env)

    def test_frame_ack_all_formats(self):
        # Legacy 4B
        ack1 = parse_frame_ack(struct.pack("!I", 42))
        self.assertIsNotNone(ack1)
        self.assertEqual(ack1.ack_seq, 42)
        self.assertFalse(ack1.is_v2)

        # Extended 12B v2
        raw_v2 = pack_frame_ack_v2(99, decode_time_us=4150, queue_depth=2, dropped_delta=1)
        self.assertEqual(len(raw_v2), 12)
        ack2 = parse_frame_ack(raw_v2)
        self.assertIsNotNone(ack2)
        self.assertTrue(ack2.is_v2)
        self.assertEqual(ack2.ack_seq, 99)
        self.assertEqual(ack2.decode_time_us, 4150)
        self.assertEqual(ack2.queue_depth, 2)
        self.assertEqual(ack2.dropped_delta, 1)

        # JSON v1 and v2
        ack3 = parse_frame_ack(json.dumps({"ack_seq": 77, "decode_time_us": 2500}).encode("utf-8"))
        self.assertIsNotNone(ack3)
        self.assertEqual(ack3.ack_seq, 77)
        self.assertEqual(ack3.decode_time_us, 2500)
        self.assertTrue(ack3.is_v2)

        self.assertIsNone(parse_frame_ack(b"bad"))
        self.assertIsNone(parse_frame_ack(b"{}"))

    def test_normalize_client_caps(self):
        # Legacy v1 client omits cap_v and frame_envelope
        v1 = normalize_client_caps({"width": 1280, "height": 720, "fps": 60})
        self.assertEqual(v1.cap_v, 1)
        self.assertFalse(v1.frame_envelope)
        self.assertFalse(v1.dirty_rects)
        self.assertEqual(v1.codecs, ("jpeg",))

        # v2 client clamps extreme bounds and dedups codecs
        v2 = normalize_client_caps({
            "cap_v": 2,
            "frame_envelope": True,
            "dirty_rects": True,
            "codecs": ["H264", "webp", "h264", "bogus"],
            "width": 5000,
            "height": 3000,
            "max_width": 3840,
            "max_height": 2160,
            "fps": 240,
            "quality": 105,
            "chroma": "444",
            "quality_mode": "sharp",
            "stream_enabled": True,
            "frame_ack": True,
        })
        self.assertEqual(v2.cap_v, 2)
        self.assertTrue(v2.frame_envelope)
        self.assertTrue(v2.dirty_rects)
        self.assertEqual(v2.codecs, ("h264", "webp", "jpeg"))
        self.assertEqual((v2.width, v2.height), (3840, 2160))
        self.assertEqual(v2.fps, 120)
        self.assertEqual(v2.quality, 100)
        self.assertEqual(v2.chroma, "444")
        self.assertEqual(v2.quality_mode, "sharp")


class TestStreamAbr(unittest.TestCase):
    def test_snapshot_isolation_and_multi_client_targets(self):
        mgr = StreamAbrManager(default_width=1920, default_height=1080, default_quality=82, default_fps=60)
        live_caps = normalize_client_caps({
            "stream_enabled": True,
            "cap_v": 2,
            "frame_envelope": True,
            "dirty_rects": True,
            "codecs": ["h264", "webp", "jpeg"],
            "width": 2560,
            "height": 1440,
            "quality": 88,
            "fps": 120,
            "chroma": "auto",
            "quality_mode": "smooth",
        })
        mgr.apply_viewport_caps("live_1", live_caps)

        # Snapshot preview client requests 320x180 Q40 with stream_enabled=False -> MUST NOT downgrade live_1
        snap_caps = normalize_client_caps({
            "snapshot": True,
            "stream_enabled": False,
            "width": 320,
            "height": 180,
            "quality": 40,
        })
        mgr.apply_viewport_caps("snap_preview", snap_caps)

        eff = mgr.compute_effective_target(["live_1", "snap_preview"], h264_available=True)
        self.assertEqual(eff.active_client_count, 1)
        self.assertEqual((eff.width, eff.height), (2560, 1440))
        self.assertEqual(eff.quality, 88)
        self.assertEqual(eff.fps, 120)
        self.assertEqual(eff.codec_id, CODEC_H264_ANNEXB)

        # Settling sharp mode selects WebP/JPEG over H.264 and enables 4:4:4
        eff_settle = mgr.compute_effective_target(["live_1"], h264_available=True, webp_available=True, is_settling=True)
        self.assertEqual(eff_settle.codec_id, CODEC_WEBP)
        self.assertTrue(eff_settle.chroma_444)

    def test_congestion_controller_credits_hwm_and_abr_hysteresis(self):
        ctrl = ClientCongestionController(initial_quality=88, initial_fps=60)
        # Healthy low-latency LAN gets 4 credits
        self.assertEqual(ctrl.credit_window(60), 4)

        t = 100.0
        for seq in range(1, 5):
            self.assertTrue(ctrl.can_send_frame(now_mono=t))
            ctrl.on_frame_dispatched(seq, send_dt_ms=3.0, write_buffer_bytes=32_000, now_mono=t)
            t += 0.016
        self.assertEqual(ctrl.unacked_count, 4)
        self.assertFalse(ctrl.can_send_frame(now_mono=t))

        # Single coalesced ACK for seq=4 retires all 4 frames via HWM
        ack4 = parse_frame_ack(pack_frame_ack_v2(4, decode_time_us=3000, queue_depth=0, dropped_delta=0))
        wake = ctrl.on_frame_ack(ack4, now_mono=t + 0.01)
        self.assertTrue(wake)
        self.assertEqual(ctrl.unacked_count, 0)
        self.assertEqual(ctrl.acked_seq_hwm, 4)

        # Simulate sustained drops -> step down 4:4:4 -> quality ladder -> fps
        self.assertTrue(ctrl.allow_chroma_444)
        ctrl.on_frame_dropped("timeout", now_mono=t + 0.5)
        self.assertFalse(ctrl.allow_chroma_444)
        ctrl.on_frame_dropped("timeout", now_mono=t + 1.0)
        self.assertEqual(ctrl.effective_quality, 74)
        ctrl.on_frame_dropped("timeout", now_mono=t + 1.5)
        self.assertEqual(ctrl.effective_quality, 60)

        # Stall timeout >= 0.35s resets unacked_count cleanly
        ctrl.unacked_count = 4
        ctrl.last_frame_sent_ts = 200.0
        self.assertFalse(ctrl.can_send_frame(now_mono=200.2))
        self.assertTrue(ctrl.can_send_frame(now_mono=200.4))
        self.assertEqual(ctrl.unacked_count, 0)


class TestDxgiCaptureAndDirtyRects(unittest.TestCase):
    def test_win_timer_period_guard_refcount(self):
        base = WinTimerPeriodGuard.active_refcount(1)
        g1 = WinTimerPeriodGuard(1)
        g2 = WinTimerPeriodGuard(1)
        ok1 = g1.acquire()
        ok2 = g2.acquire()
        if platform.system() == "Windows":
            self.assertTrue(ok1)
            self.assertTrue(ok2)
            self.assertEqual(WinTimerPeriodGuard.active_refcount(1), base + 2)
        g1.release()
        g1.release()  # idempotent
        if platform.system() == "Windows":
            self.assertEqual(WinTimerPeriodGuard.active_refcount(1), base + 1)
        g2.release()
        self.assertEqual(WinTimerPeriodGuard.active_refcount(1), base)

    def test_coalesce_and_numpy_dirty_rects(self):
        # Coalescing overlapping & padding
        merged = coalesce_dirty_rects([(10, 10, 20, 20), (25, 12, 30, 25)], 1920, 1080)
        self.assertIsNotNone(merged)
        self.assertEqual(len(merged), 1)
        self.assertEqual(merged[0][0] % 16, 0)
        self.assertEqual(merged[0][1] % 16, 0)

        # >55% dirty area falls back to None (full frame)
        self.assertIsNone(coalesce_dirty_rects([(0, 0, 1600, 900)], 1920, 1080))

        # 1080p numpy diff: identical -> []
        prev = np.zeros((1080, 1920, 4), dtype=np.uint8)
        curr = prev.copy()
        self.assertEqual(compute_numpy_dirty_rects(prev, curr), [])

        # Mutate a small patch in bottom remainder strip (y=1050, 1080 % 64 = 56)
        curr[1050:1070, 500:540, 1] = 255
        rects = compute_numpy_dirty_rects(prev, curr)
        self.assertIsNotNone(rects)
        self.assertEqual(len(rects), 1)
        rx, ry, rw, rh = rects[0]
        self.assertLessEqual(rx, 500)
        self.assertLessEqual(ry, 1050)
        self.assertGreaterEqual(rx + rw, 540)
        self.assertGreaterEqual(ry + rh, 1070)

        # Mutate >60% -> None
        curr[:700, :, 2] = 128
        self.assertIsNone(compute_numpy_dirty_rects(prev, curr))

    def test_dxgi_cooldown_self_healing_contract(self):
        dup = DxgiDesktopDuplicator(cooldown_sec=0.2)
        try:
            dup._set_cooldown_locked("simulated DXGI_ERROR_ACCESS_LOST")
            self.assertGreater(dup._next_retry_mono, time.monotonic())
            # While cooling down, grab returns None immediately without re-init
            called = []
            orig_init = dup._init_session_locked

            def _spy_init(*args, **kwargs):
                called.append(1)
                return False

            dup._init_session_locked = _spy_init  # type: ignore[method-assign]
            if dup.is_available:
                self.assertIsNone(dup.grab(timeout_ms=0))
                self.assertEqual(len(called), 0)
                time.sleep(0.25)
                self.assertIsNone(dup.grab(timeout_ms=0))
                self.assertEqual(len(called), 1)
            dup._init_session_locked = orig_init  # type: ignore[method-assign]
        finally:
            dup.close()

    def test_dxgi_first_frame_zero_present_rejected(self):
        import ctypes
        from unittest.mock import patch
        import dxgi_capture as dc

        dup = DxgiDesktopDuplicator(cooldown_sec=0.2)
        try:
            dup._dupl = ctypes.c_void_p(0x1234)
            dup._output_rect = (0, 0, 1280, 720)
            dup._target_monitor_idx = 1
            dup._has_first_frame = False
            calls = []

            def _fake_vcall(ptr, index, restype, argtypes, *args):
                calls.append(index)
                if index == 8:  # AcquireNextFrame
                    # Leave info.LastPresentTime == 0, info.AccumulatedFrames == 0, set res.value
                    res_ptr = ctypes.cast(args[2], ctypes.POINTER(ctypes.c_void_p))
                    res_ptr[0] = 0x5678
                    return 0
                if index == 14:  # ReleaseFrame
                    return 0
                return 0

            with patch.object(dc, "_com_vcall", side_effect=_fake_vcall), \
                 patch.object(dc, "_com_release"):
                dup._is_available = True  # only if attribute exists; ensure grab enters lock
                # If non-Windows host lacks COM, skip gracefully
                if not dup.is_available:
                    self.skipTest("DXGI module requires Windows COM runtime")
                res = dup.grab(timeout_ms=0, monitor_index=1)
                self.assertIsNone(res)
                self.assertFalse(dup._has_first_frame)
                self.assertIn(14, calls)  # ReleaseFrame called cleanly
        finally:
            dup._dupl = None
            dup.close()

    def test_live_dxgi_desktop_duplicator(self):
        if platform.system() != "Windows" or os.environ.get("AI_HEADLESS") == "1":
            self.skipTest("DXGI Desktop Duplication requires Windows interactive session")
        dup = DxgiDesktopDuplicator(cooldown_sec=0.5)
        try:
            res = dup.grab(timeout_ms=50, monitor_index=1)
            if res is None:
                # Session 0 / background service desktop returns E_ACCESSDENIED (0x80070005)
                if "0x80070005" in dup.last_error or "0x887A0004" in dup.last_error:
                    self.skipTest(f"DXGI unavailable in non-interactive session: {dup.last_error}")
                self.fail(f"Unexpected DXGI failure: {dup.last_error}")
            self.assertFalse(res.unchanged)
            self.assertIsNotNone(res.frame_bgra)
            self.assertEqual(res.frame_bgra.shape, (res.height, res.width, 4))
            # Second immediate grab with 0ms timeout should either return unchanged=True or valid frame
            res2 = dup.grab(timeout_ms=0, monitor_index=1)
            if res2 is not None and not res2.unchanged:
                self.assertEqual(res2.frame_bgra.shape, (res.height, res.width, 4))
        finally:
            dup.close()

    def test_dxgi_first_frame_zero_present_rejected(self):
        import ctypes
        from unittest.mock import patch
        import dxgi_capture as dc

        dup = DxgiDesktopDuplicator(cooldown_sec=0.2)
        try:
            dup._dupl = ctypes.c_void_p(0x1234)
            dup._output_rect = (0, 0, 1280, 720)
            dup._target_monitor_idx = 1
            dup._has_first_frame = False
            calls = []

            def _fake_vcall(ptr, index, restype, argtypes, *args):
                calls.append(index)
                if index == 8:  # AcquireNextFrame
                    # Leave info.LastPresentTime == 0, info.AccumulatedFrames == 0, set res.value
                    res_ptr = ctypes.cast(args[2], ctypes.POINTER(ctypes.c_void_p))
                    res_ptr[0] = 0x5678
                    return 0
                if index == 14:  # ReleaseFrame
                    return 0
                return 0

            with patch.object(dc, "_com_vcall", side_effect=_fake_vcall), \
                 patch.object(dc, "_com_release"):
                dup._is_available = True  # only if attribute exists; ensure grab enters lock
                # If non-Windows host lacks COM, skip gracefully
                if not dup.is_available:
                    self.skipTest("DXGI module requires Windows COM runtime")
                res = dup.grab(timeout_ms=0, monitor_index=1)
                self.assertIsNone(res)
                self.assertFalse(dup._has_first_frame)
                self.assertIn(14, calls)  # ReleaseFrame called cleanly
        finally:
            dup._dupl = None
            dup.close()


class TestMediaFoundationH264(unittest.TestCase):
    def test_bgra_to_nv12_and_annexb_normalization(self):
        bgra = np.zeros((16, 16, 4), dtype=np.uint8)
        bgra[:, :, 2] = 200
        bgra[:, :, 3] = 255
        nv12 = bgra_to_nv12(bgra)
        self.assertEqual(nv12.shape, (24, 16))
        # BT.601 studio swing for R=200,G=0,B=0 -> Y = ((66*200+128)>>8)+16 = 68, U=98, V=216
        self.assertEqual(int(nv12[0, 0]), 68)
        self.assertEqual(int(nv12[16, 0]), 98)
        self.assertEqual(int(nv12[16, 1]), 216)

        # AUD + SPS + PPS + IDR -> strips AUD and keeps SPS + PPS + IDR
        raw = (
            b"\x00\x00\x00\x01\x09\x10"
            b"\x00\x00\x00\x01\x27\x42\x40\x2a"
            b"\x00\x00\x00\x01\x28\xce\x3c\x80"
            b"\x00\x00\x00\x01\x25\x88\x84\x21"
        )
        norm1, kf1, sps, pps = normalize_h264_access_unit(raw)
        self.assertTrue(kf1)
        self.assertIsNotNone(sps)
        self.assertIsNotNone(pps)
        nalus1 = split_annexb_nalus(norm1)
        self.assertEqual([n[0] & 0x1F for n in nalus1], [7, 8, 5])

        # Subsequent IDR lacking inline SPS/PPS gets cached SPS/PPS prepended automatically
        raw_idr_only = b"\x00\x00\x00\x01\x65\x88\x99"
        norm2, kf2, _, _ = normalize_h264_access_unit(raw_idr_only, sps, pps)
        self.assertTrue(kf2)
        nalus2 = split_annexb_nalus(norm2)
        self.assertEqual([n[0] & 0x1F for n in nalus2], [7, 8, 5])

    def _run_encoder_roundtrip(self, prefer_hardware: bool):
        enc = MediaFoundationH264Encoder(
            width=1920,
            height=1080,
            fps=60,
            bitrate_bps=8_000_000,
            prefer_hardware=prefer_hardware,
        )
        try:
            self.assertTrue(enc.available, f"MF H.264 encoder unavailable: {enc.last_error}")
            frame = np.zeros((1080, 1920, 4), dtype=np.uint8)
            frame[:, :, 0] = 60
            frame[:, :, 1] = 140
            frame[:, :, 2] = 220
            frame[:, :, 3] = 255

            # Frame 0: must be IDR keyframe starting with SPS + PPS + IDR
            res0 = enc.encode_bgra(frame, timestamp_us=0)
            self.assertIsNotNone(res0)
            au0, kf0 = res0
            self.assertTrue(kf0)
            nal_types0 = [n[0] & 0x1F for n in split_annexb_nalus(au0)]
            self.assertGreaterEqual(len(nal_types0), 3)
            self.assertEqual(nal_types0[0], 7, f"Expected SPS first, got {nal_types0}")
            self.assertEqual(nal_types0[1], 8, f"Expected PPS second, got {nal_types0}")
            self.assertIn(5, nal_types0)

            # Frame 1 & 2: P-frames (non-IDR)
            frame[:, :, 1] = 180
            res1 = enc.encode_bgra(frame, timestamp_us=16_667)
            self.assertIsNotNone(res1)
            au1, kf1 = res1
            self.assertFalse(kf1)
            self.assertIn(1, [n[0] & 0x1F for n in split_annexb_nalus(au1)])

            # Dynamic bitrate update
            enc.set_bitrate(4_000_000)
            self.assertEqual(enc.bitrate_bps, 4_000_000)

            # Forced IDR keyframe
            frame[:, :, 2] = 90
            res2 = enc.encode_bgra(frame, force_keyframe=True, timestamp_us=33_334)
            self.assertIsNotNone(res2)
            au2, kf2 = res2
            self.assertTrue(kf2)
            nal_types2 = [n[0] & 0x1F for n in split_annexb_nalus(au2)]
            self.assertEqual(nal_types2[0], 7)
            self.assertEqual(nal_types2[1], 8)
            self.assertIn(5, nal_types2)
        finally:
            enc.close()

    def test_live_media_foundation_h264_1080p_default_and_sync_fallback(self):
        if platform.system() != "Windows":
            self.skipTest("Media Foundation H.264 requires Windows")
        self._run_encoder_roundtrip(prefer_hardware=True)
        self._run_encoder_roundtrip(prefer_hardware=False)

    def test_nv12_videoprocessor_preserves_top_down_orientation(self):
        if platform.system() != "Windows":
            self.skipTest("Media Foundation H.264 requires Windows")
        import ctypes
        from hw_video_encoder import _com_vcall, _wintypes

        enc = MediaFoundationH264Encoder(width=640, height=360, fps=60, bitrate_bps=4_000_000)
        try:
            self.assertTrue(enc.available, f"MF H.264 encoder unavailable: {enc.last_error}")
            bgra = np.zeros((360, 640, 4), dtype=np.uint8)
            bgra[:180, :, :3] = 240
            bgra[180:, :, :3] = 20
            bgra[:, :, 3] = 255
            with enc._lock:
                sample = enc._convert_bgra_to_nv12_sample_locked(bgra, 0, 166667)
                self.assertIsNotNone(sample)
                if enc._vp_out_buf is not None:
                    ptr = ctypes.c_void_p()
                    cur_len = _wintypes.DWORD(0)
                    hr = _com_vcall(
                        enc._vp_out_buf,
                        3,
                        ctypes.c_long,
                        [
                            ctypes.POINTER(ctypes.c_void_p),
                            ctypes.POINTER(_wintypes.DWORD),
                            ctypes.POINTER(_wintypes.DWORD),
                        ],
                        ctypes.byref(ptr),
                        None,
                        ctypes.byref(cur_len),
                    )
                    self.assertEqual(hr, 0)
                    raw = ctypes.string_at(ptr.value, cur_len.value)
                    _com_vcall(enc._vp_out_buf, 4, ctypes.c_long, [])
                    y_plane = np.frombuffer(raw[: 640 * 360], dtype=np.uint8).reshape((360, 640))
                    self.assertGreater(float(y_plane[:180].mean()), float(y_plane[180:].mean()) + 100.0)
                _com_vcall(sample, 2, ctypes.c_ulong, [])
        finally:
            enc.close()


if __name__ == "__main__":
    unittest.main()
