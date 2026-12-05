import asyncio
import json
import os
import shutil
import struct
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import MagicMock, patch

import numpy as np

AGENT_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
REPO_DIR = os.path.abspath(os.path.join(AGENT_DIR, ".."))
if REPO_DIR not in sys.path:
    sys.path.insert(0, REPO_DIR)
if AGENT_DIR not in sys.path:
    sys.path.insert(0, AGENT_DIR)

try:
    from agent import agent as agent_mod
    from agent import daemon_config as daemon_config_mod
except ImportError:
    import agent as agent_mod
    import daemon_config as daemon_config_mod
from protocol_v2 import (
    CODEC_H264_ANNEXB,
    CODEC_JPEG,
    FLAG_FRAME_META,
    FRAME_FLAG_CHROMA_444,
    FRAME_FLAG_DIRTY_RECTS,
    FRAME_FLAG_KEYFRAME,
    FRAME_FLAG_SETTLING,
    pack_frame_ack_v2,
    unpack_dirty_rect_tiles,
    unpack_frame_envelope,
)
from stream_abr import EffectiveStreamTarget


def _make_bgra(w: int, h: int, fill=(30, 50, 70)) -> np.ndarray:
    arr = np.zeros((h, w, 4), dtype=np.uint8)
    arr[:, :, 0] = fill[0]
    arr[:, :, 1] = fill[1]
    arr[:, :, 2] = fill[2]
    arr[:, :, 3] = 255
    return arr


def _make_shot(arr: np.ndarray):
    raw = arr.tobytes()
    shot = MagicMock()
    shot.width = arr.shape[1]
    shot.height = arr.shape[0]
    shot.raw = raw
    shot.bgra = raw
    return shot


class _DummyTransport:
    def __init__(self, buf_size: int = 0):
        self._buf_size = buf_size

    def get_write_buffer_size(self) -> int:
        return self._buf_size


class _FakeWs:
    def __init__(self, buf_size: int = 0):
        self.sent = []
        self.transport = _DummyTransport(buf_size)
        self.remote_address = ("127.0.0.1", 50000)
        self.send_gate = None
        self.in_send = False
        self.closed_args = None

    async def send(self, data: bytes):
        self.in_send = True
        try:
            if self.send_gate is not None:
                await self.send_gate.wait()
            self.sent.append(data)
        finally:
            self.in_send = False

    async def close(self, code: int = 1000, reason: str = ""):
        self.closed_args = (code, reason)


class TestHostStreamingUpgrade(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmpdir = tempfile.mkdtemp(prefix="ai_net_upgrade_")
        self.cfg_path = os.path.join(self.tmpdir, "config.json")
        self.cfg_patch = patch.object(daemon_config_mod, "get_config_path", return_value=self.cfg_path)
        self.agent_cfg_patch = patch.object(agent_mod, "get_config_path", return_value=self.cfg_path)
        self.cfg_patch.start()
        self.agent_cfg_patch.start()
        self.daemon = agent_mod.HostAgentDaemon(
            host="127.0.0.1",
            port=0,
            enable_tray=False,
            enable_mdns=False,
            enable_udp_discovery=False,
        )
        self.daemon.loop = asyncio.get_running_loop()
        self.daemon._loop_thread_id = threading.get_ident()
        self.daemon._stream_wake_event = asyncio.Event()

    async def asyncTearDown(self):
        await self.daemon.async_stop()
        self.agent_cfg_patch.stop()
        self.cfg_patch.stop()
        shutil.rmtree(self.tmpdir, ignore_errors=True)

    def test_01_defaults_resolution_bounds_and_fps_120(self):
        p = self.daemon.screen_pipeline
        self.assertEqual(p.target_res, (1920, 1080))
        self.assertEqual(p.jpeg_quality, 80)
        self.assertEqual(self.daemon.target_fps, 60)

        p.set_target_resolution(5120, 2160)
        self.assertEqual(p.target_res, (5120, 2160))
        p.set_target_resolution(8000, 4000)
        self.assertEqual(p.target_res, (5120, 2160))

        p.set_target_fps(120)
        self.assertEqual(p.target_fps, 120)
        p.set_target_fps(240)
        self.assertEqual(p.target_fps, 120)
        self.assertLessEqual(self.daemon._compute_stream_sleep_dt(0, 120, 0.0), (1.0 / 120.0) + 1e-6)
        self.assertEqual(self.daemon._compute_stream_sleep_dt(0, 120, 0.02), 0.0)

    def test_02_spec_includes_wave1_modules(self):
        spec_path = os.path.join(AGENT_DIR, "build_agent.spec")
        with open(spec_path, "r", encoding="utf-8") as fh:
            spec_text = fh.read()
        for mod in ("protocol_v2", "stream_abr", "dxgi_capture", "hw_video_encoder"):
            self.assertIn(mod, spec_text)
            self.assertIn(f"agent.{mod}", spec_text)

    async def test_03_one_slot_mailbox_latest_wins_final_frame_and_keyframe_preservation(self):
        ws = _FakeWs()
        self.daemon.authenticated_clients.add(ws)
        self.daemon._ws_write_locks[ws] = asyncio.Lock()
        self.daemon._ws_crypto_locks[ws] = asyncio.Lock()

        # Pause inside first ws.send so subsequent frames queue into the 1-slot mailbox
        gate = asyncio.Event()
        ws.send_gate = gate
        self.daemon._enqueue_client_frame(ws, b"frame_1", extra_flags=0, is_keyframe=True)
        await asyncio.sleep(0.02)
        self.assertTrue(ws.in_send)

        # While frame_1 is in-flight, rapidly push frame_2 and final frame_3
        self.daemon._enqueue_client_frame(ws, b"frame_2", extra_flags=0, is_keyframe=True)
        self.daemon._enqueue_client_frame(ws, b"frame_3_final", extra_flags=0, is_keyframe=True)

        # Release gate: frame_1 completes and final frame_3_final must be delivered (frame_2 superseded!)
        gate.set()
        await asyncio.sleep(0.04)
        payloads = [agent_mod.unpack_packet(pkt)[5] for pkt in ws.sent]
        self.assertEqual(payloads, [b"frame_1", b"frame_3_final"])
        self.assertNotIn(ws, self.daemon._client_mailboxes)

        # Keyframe preservation rule: a pending v2 keyframe MUST NOT be overwritten by a dirty delta
        ws2 = _FakeWs()
        self.daemon.authenticated_clients.add(ws2)
        self.daemon._enqueue_client_frame(
            ws2, b"v2_full_kf", extra_flags=FLAG_FRAME_META, is_keyframe=True, is_settling=True, is_dirty=False
        )
        accepted = self.daemon._enqueue_client_frame(
            ws2, b"v2_dirty_delta", extra_flags=FLAG_FRAME_META, is_keyframe=False, is_dirty=True
        )
        self.assertFalse(accepted)
        await asyncio.sleep(0.03)
        decoded = [agent_mod.unpack_packet(pkt) for pkt in ws2.sent]
        self.assertEqual(len(decoded), 1)
        self.assertEqual(decoded[0][5], b"v2_full_kf")
        self.assertEqual(decoded[0][2] & FLAG_FRAME_META, FLAG_FRAME_META)

    async def test_04_snapshot_isolation_and_multi_client_live_abr(self):
        live_ws = _FakeWs()
        snap_ws = _FakeWs()
        self.daemon.authenticated_clients.update({live_ws, snap_ws})

        # Live viewer requests 2560x1440 @ 90 FPS, q=85 with v2 caps
        await self.daemon._process_viewport_resize(
            json.dumps({
                "cap_v": 2,
                "frame_envelope": True,
                "dirty_rects": True,
                "codecs": ["h264", "jpeg"],
                "width": 2560,
                "height": 1440,
                "quality": 85,
                "fps": 90,
            }).encode("utf-8"),
            ws=live_ws,
        )
        self.assertEqual(self.daemon.screen_pipeline.target_res, (2560, 1440))
        self.assertEqual(self.daemon.target_fps, 90)
        self.assertEqual(self.daemon.screen_pipeline.jpeg_quality, 85)

        # Snapshot client with stream_enabled=False and 640x360 snapshot request must NOT shrink live viewer
        frame_bgra = _make_bgra(1280, 720, fill=(20, 80, 180))
        with patch.object(self.daemon.screen_pipeline, "capture_snapshot", return_value=b"\xff\xd8SNAP\xff\xd9") as snap_mock:
            await self.daemon._process_viewport_resize(
                json.dumps({
                    "snapshot": True,
                    "stream_enabled": False,
                    "max_width": 640,
                    "max_height": 360,
                    "quality": 55,
                }).encode("utf-8"),
                ws=snap_ws,
            )
            snap_mock.assert_called_once_with(640, 360, 55)

        self.assertEqual(self.daemon.screen_pipeline.target_res, (2560, 1440))
        self.assertEqual(self.daemon.target_fps, 90)
        self.assertEqual(self.daemon.screen_pipeline.jpeg_quality, 85)
        self.assertEqual(len(snap_ws.sent), 1)
        self.assertEqual(agent_mod.unpack_packet(snap_ws.sent[0])[5], b"\xff\xd8SNAP\xff\xd9")
        self.assertIsNotNone(frame_bgra)

    async def test_05_non_blocking_crypto_executor_and_control_priority(self):
        import hashlib
        import hmac
        import secrets
        from crypto_vault import PROTOCOL_MAGIC, FallbackCurve25519, HostCryptoVault

        psk = secrets.token_bytes(32)
        vault = HostCryptoVault(psk)
        chal = vault.create_handshake_challenge()
        host_pub = chal[11:43]
        host_n2 = chal[43:59]
        _cli_priv, cli_pub = FallbackCurve25519.generate_keypair()
        cli_n1 = secrets.token_bytes(16)
        cli_mac = hmac.new(psk, PROTOCOL_MAGIC + host_pub + cli_pub + cli_n1 + host_n2, hashlib.sha256).digest()
        self.assertTrue(vault.complete_handshake(cli_pub + cli_n1 + cli_mac))

        ws = _FakeWs()
        self.daemon.authenticated_clients.add(ws)
        self.daemon._ws_write_locks[ws] = asyncio.Lock()
        self.daemon._ws_crypto_locks[ws] = asyncio.Lock()
        self.daemon._client_vaults[ws] = vault

        # Simulate a slow off-loop crypto operation on OP_FRAME (>=16KB)
        crypto_entered = threading.Event()
        crypto_release = threading.Event()
        orig_encrypt = vault.encrypt_frame

        def _slow_encrypt(pt, aad=b"", seq=None):
            if len(pt) >= 16384:
                crypto_entered.set()
                crypto_release.wait(timeout=2.0)
            return orig_encrypt(pt, aad=aad, seq=seq)

        vault.encrypt_frame = _slow_encrypt
        try:
            frame_task = asyncio.create_task(
                self.daemon._send_encrypted_or_plain(ws, agent_mod.OP_FRAME, b"X" * 20_000, extra_flags=FLAG_FRAME_META)
            )
            await asyncio.to_thread(crypto_entered.wait, 1.5)
            # _ws_write_locks[ws] MUST NOT be held while ChaCha20 runs on _crypto_executor!
            self.assertFalse(self.daemon._ws_write_locks[ws].locked())
            crypto_release.set()
            await asyncio.wait_for(frame_task, timeout=2.0)
            self.assertEqual(len(ws.sent), 1)
            pkt = agent_mod.unpack_packet(ws.sent[0])
            self.assertEqual(pkt[2], 0x02 | FLAG_FRAME_META)
        finally:
            crypto_release.set()
            vault.close()

    def test_06_settling_upgrade_chroma444_and_cursor_skip_under_dxgi(self):
        p = self.daemon.screen_pipeline
        p.set_target_resolution(1280, 720)
        p.set_quality(75)
        p.turbo = MagicMock()
        p.turbo.encode.return_value = b"\xff\xd8TJ\xff\xd9"

        base = _make_bgra(1280, 720, fill=(20, 40, 60))
        fake_sct = MagicMock()
        fake_sct.monitors = [{"left": 0, "top": 0, "width": 1280, "height": 720}]
        fake_sct.grab.side_effect = lambda _m: _make_shot(base, )
        p._local.sct = fake_sct

        target = EffectiveStreamTarget(
            width=1280,
            height=720,
            quality=75,
            fps=60,
            chroma_444=False,
            codec_id=CODEC_JPEG,
            use_frame_envelope=True,
            use_dirty_rects=True,
            active_client_count=1,
            h264_bitrate_bps=8_000_000,
        )

        # Frame 1: changed -> motion encode (q=75, 4:2:0, FASTDCT)
        with patch.object(p.cursor_compositor, "get_monitor_cursor", return_value=None):
            b1 = p._grab_and_encode_bundle_sync(v2_image_target=target, need_v2_keyframe=True)
        self.assertTrue(b1["has_update"])
        self.assertFalse(b1["is_settling"])
        _, kw1 = p.turbo.encode.call_args
        self.assertEqual(kw1["quality"], 75)
        self.assertEqual(kw1["jpeg_subsample"], agent_mod.TJSAMP_420)
        self.assertEqual(kw1["flags"], agent_mod.TJFLAG_FASTDCT)

        # Frame 2: unchanged -> settling upgrade (q=85, 4:4:4, flags=0, FRAME_FLAG_SETTLING)
        p.turbo.encode.reset_mock()
        with patch.object(p.cursor_compositor, "get_monitor_cursor", return_value=None):
            b2 = p._grab_and_encode_bundle_sync(v2_image_target=target, need_v2_keyframe=False)
        self.assertTrue(b2["has_update"])
        self.assertTrue(b2["is_settling"])
        _, kw2 = p.turbo.encode.call_args
        self.assertEqual(kw2["quality"], 85)
        self.assertEqual(kw2["jpeg_subsample"], agent_mod.TJSAMP_444)
        self.assertEqual(kw2["flags"], 0)
        env2, _ = unpack_frame_envelope(b2["v2_full_payload"])
        self.assertTrue(env2.frame_flags & FRAME_FLAG_SETTLING)
        self.assertTrue(env2.frame_flags & FRAME_FLAG_KEYFRAME)
        self.assertTrue(env2.frame_flags & FRAME_FLAG_CHROMA_444)

        # DXGI pointer_visible=False suppresses duplicate software cursor overlay
        with patch.object(p.cursor_compositor, "get_monitor_cursor", return_value=(100, 100, 1)):
            self.assertIsNone(
                p._resolve_cursor_for_frame(0, 0, 1280, 720, from_dxgi=True, pointer_visible=False)
            )

    def test_07_heterogeneous_dirty_rect_h264_and_legacy_bundle(self):
        p = self.daemon.screen_pipeline
        p.set_target_resolution(640, 360)
        p.set_quality(80)

        f1 = _make_bgra(640, 360, fill=(30, 60, 90))
        f2 = f1.copy()
        # Small localized 64x64 change (~3% area) -> should trigger dirty-rect batch
        f2[64:128, 64:128, :3] = 240

        shots = [_make_shot(f1), _make_shot(f2)]
        fake_sct = MagicMock()
        fake_sct.monitors = [{"left": 0, "top": 0, "width": 640, "height": 360}]
        fake_sct.grab.side_effect = lambda _m: shots.pop(0)
        p._local.sct = fake_sct

        fake_h264 = MagicMock()
        fake_h264.width = 640
        fake_h264.height = 360
        fake_h264.bitrate_bps = 6_000_000
        fake_h264.encode_bgra.side_effect = [
            (b"\x00\x00\x00\x01\x67SPS\x00\x00\x00\x01\x65IDR", True),
            (b"\x00\x00\x00\x01\x41PFRAME", False),
        ]
        p._h264_encoder = fake_h264
        p._h264_disabled = False

        h264_t = EffectiveStreamTarget(640, 360, 80, 60, False, CODEC_H264_ANNEXB, True, False, 1, 6_000_000)
        v2_t = EffectiveStreamTarget(640, 360, 80, 60, True, CODEC_JPEG, True, True, 1, 6_000_000)
        leg_t = EffectiveStreamTarget(640, 360, 80, 60, False, CODEC_JPEG, False, False, 1, 6_000_000)

        with patch.object(p, "is_h264_available", return_value=True), \
             patch.object(p.cursor_compositor, "get_monitor_cursor", return_value=None):
            b1 = p._grab_and_encode_bundle_sync(
                h264_target=h264_t, v2_image_target=v2_t, legacy_target=leg_t,
                need_h264_keyframe=True, need_v2_keyframe=True,
            )
            self.assertIsNotNone(b1["h264_payload"])
            self.assertTrue(b1["h264_is_keyframe"])
            self.assertIsNotNone(b1["v2_full_payload"])
            self.assertTrue(b1["legacy_jpeg"].startswith(b"\xff\xd8"))

            b2 = p._grab_and_encode_bundle_sync(
                h264_target=h264_t, v2_image_target=v2_t, legacy_target=leg_t,
                need_h264_keyframe=False, need_v2_keyframe=False,
            )
            self.assertIsNotNone(b2["h264_payload"])
            self.assertFalse(b2["h264_is_keyframe"])
            self.assertIsNotNone(b2["v2_dirty_payload"])
            env_dirty, tiles_raw = unpack_frame_envelope(b2["v2_dirty_payload"])
            self.assertEqual(env_dirty.codec_id, CODEC_JPEG)
            self.assertTrue(env_dirty.frame_flags & FRAME_FLAG_DIRTY_RECTS)
            tiles = unpack_dirty_rect_tiles(tiles_raw, env_dirty)
            self.assertGreaterEqual(len(tiles), 1)
            self.assertTrue(tiles[0].data.startswith(b"\xff\xd8"))
            self.assertTrue(b2["legacy_jpeg"].startswith(b"\xff\xd8"))

    async def test_08_frame_ack_v2_abr_and_telemetry_stream_caps(self):
        ws = _FakeWs()
        self.daemon._register_authenticated_client(ws, "127.0.0.1", "test-cli", "TestPeer")
        ctrl = self.daemon.abr_manager.get_controller(ws)
        ctrl.on_frame_dispatched(seq=10, send_dt_ms=5.0, write_buffer_bytes=0, now_mono=100.0)
        ack12 = pack_frame_ack_v2(10, decode_time_us=3500, queue_depth=0, dropped_delta=0)
        await self.daemon._process_frame_ack(ws, ack12)
        self.assertEqual(ctrl.acked_seq_hwm, 10)
        self.assertIn(ctrl.credit_window(60), (2, 3, 4))

        summary = self.daemon.get_status_summary()
        self.assertIn(summary["capture_backend"], ("dxgi", "mss"))
        self.assertIn("workstation_locked", summary)

        # Verify _telemetry_heartbeat_loop emits stream_caps
        self.daemon.is_running = True
        with patch.object(agent_mod.asyncio, "sleep", side_effect=[None, asyncio.CancelledError()]):
            try:
                await self.daemon._telemetry_heartbeat_loop()
            except asyncio.CancelledError:
                pass
        self.assertGreaterEqual(len(ws.sent), 1)
        pkt = agent_mod.unpack_packet(ws.sent[0])
        tele = json.loads(pkt[5].decode("utf-8"))
        self.assertIn("stream_caps", tele)
        sc = tele["stream_caps"]
        self.assertGreaterEqual(sc["cap_v"], 2)
        self.assertEqual(sc["max_fps"], 120)
        self.assertEqual(sc["max_width"], 5120)
        self.assertEqual(sc["max_height"], 2160)
        self.assertTrue(sc["dirty_rects"])
        self.assertIn("workstation_locked", tele)

    async def test_09_win_timer_period_guard_lifecycle_in_stream_loop(self):
        fake_guard = MagicMock()
        ws = _FakeWs()
        self.daemon.require_aead = False
        self.daemon.is_running = True
        self.daemon.authenticated_clients.add(ws)
        self.daemon.screen_pipeline._grab_and_compress = lambda: (b"\xff\xd8OK\xff\xd9", False)

        async def _stop_soon():
            await asyncio.sleep(0.05)
            self.daemon.authenticated_clients.clear()
            self.daemon._wake_stream()
            await asyncio.sleep(0.05)
            self.daemon.is_running = False
            self.daemon._wake_stream()

        with patch.object(agent_mod, "WinTimerPeriodGuard", fake_guard):
            stopper = asyncio.create_task(_stop_soon())
            await asyncio.wait_for(self.daemon._screen_stream_loop(), timeout=2.0)
            await stopper

        self.assertGreaterEqual(fake_guard.acquire_global.call_count, 1)
        self.assertEqual(fake_guard.acquire_global.call_count, fake_guard.release_global.call_count)

    def test_10_h264_settling_stays_h264_and_legacy_keyframe_forced(self):
        p = self.daemon.screen_pipeline
        p.set_target_resolution(640, 360)
        p.set_quality(80)

        base = _make_bgra(640, 360, fill=(25, 55, 85))
        fake_sct = MagicMock()
        fake_sct.monitors = [{"left": 0, "top": 0, "width": 640, "height": 360}]
        fake_sct.grab.side_effect = lambda _m: _make_shot(base)
        p._local.sct = fake_sct

        fake_h264 = MagicMock()
        fake_h264.width = 640
        fake_h264.height = 360
        fake_h264.bitrate_bps = 6_000_000
        fake_h264.encode_bgra.return_value = (b"\x00\x00\x00\x01\x67SPS\x00\x00\x00\x01\x65IDR", True)
        p._h264_encoder = fake_h264
        p._h264_disabled = False

        h264_t = EffectiveStreamTarget(640, 360, 80, 60, False, CODEC_H264_ANNEXB, True, False, 1, 6_000_000)
        leg_t = EffectiveStreamTarget(640, 360, 80, 60, False, CODEC_JPEG, False, False, 1, 6_000_000)

        with patch.object(p, "is_h264_available", return_value=True), \
             patch.object(p.cursor_compositor, "get_monitor_cursor", return_value=None):
            # Initial keyframe
            b1 = p._grab_and_encode_bundle_sync(
                h264_target=h264_t, need_h264_keyframe=True,
            )
            self.assertIsNotNone(b1["h264_payload"])
            self.assertFalse(b1["is_settling"])

            # Settling frame (identical pixels): MUST keep encoding H.264 IDR, never thrash to JPEG
            b2 = p._grab_and_encode_bundle_sync(
                h264_target=h264_t, need_h264_keyframe=False,
            )
            self.assertTrue(b2["is_settling"])
            self.assertIsNotNone(b2["h264_payload"])
            self.assertIsNone(b2["v2_full_payload"])
            env2, _ = unpack_frame_envelope(b2["h264_payload"])
            self.assertEqual(env2.codec_id, CODEC_H264_ANNEXB)
            self.assertTrue(env2.frame_flags & FRAME_FLAG_SETTLING)

            # Subsequent static frame with legacy client joining (need_legacy_keyframe=True) MUST emit legacy JPEG
            b3 = p._grab_and_encode_bundle_sync(
                legacy_target=leg_t, need_legacy_keyframe=True,
            )
            self.assertTrue(b3["has_update"])
            self.assertIsNotNone(b3["legacy_jpeg"])


if __name__ == "__main__":
    unittest.main()
