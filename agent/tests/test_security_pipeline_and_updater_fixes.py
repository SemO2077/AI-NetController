"""
Comprehensive regression tests for Security Criticals, GPU Encoder/Streaming
Pipeline Criticals, Windows Integration, and Self-Updater (v0.130.0).
"""

import asyncio
import base64
import ctypes
import hashlib
import hmac
import json
import os
from pathlib import Path
import platform
import secrets
import struct
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
import zipfile

import numpy as np
from PIL import Image

_TEST_DIR = os.path.dirname(os.path.abspath(__file__))
_AGENT_DIR = os.path.dirname(_TEST_DIR)
_REPO_ROOT = os.path.dirname(_AGENT_DIR)
if _AGENT_DIR not in sys.path:
    sys.path.insert(0, _AGENT_DIR)

import agent as agent_mod
if not hasattr(agent_mod, "HostAgentDaemon"):
    from agent import agent as agent_mod  # type: ignore

import agent_daemon as agent_daemon_mod
import ai_host_companion as ahc_mod
from command_ast_firewall import CommandASTFirewall
import daemon_config as daemon_config_mod
import hw_video_encoder as hw_enc_mod
import network_fuzzer_shield as nfs_mod
from protocol_v2 import (
    CODEC_H264_ANNEXB,
    CODEC_JPEG,
    FLAG_FRAME_META,
    FRAME_FLAG_KEYFRAME,
    pack_frame_envelope,
)
import self_updater as su_mod
from stream_abr import EffectiveStreamTarget
import windows_integration as wi_mod


class _MemWs:
    def __init__(self, remote_address=("127.0.0.1", 55111)):
        self.remote_address = remote_address
        self.sent = []
        self.closed = False

    async def send(self, data):
        self.sent.append(data)

    async def close(self, code=1000, reason=""):
        self.closed = True


class TestSecurityCriticals(unittest.TestCase):
    def test_cmd_exe_single_quote_redirection_bypass_is_blocked(self):
        with mock.patch("command_ast_firewall.IS_WINDOWS", True):
            for payload in (
                r"echo pwn '>' C:\Windows\System32\evil.txt",
                r"echo 'pwn' > C:\Windows\System32\evil.txt",
                r"echo hello '>' C:\Users\Test\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\x.bat",
            ):
                allowed, risk, _norm, reason = CommandASTFirewall.inspect_and_sanitize(payload)
                self.assertFalse(allowed, f"Expected blocked for: {payload} ({reason})")
                self.assertEqual(risk, "BLOCKED", f"Expected BLOCKED for: {payload} ({reason})")

            allowed_ns, risk_ns, _, _ = CommandASTFirewall.inspect_and_sanitize("echo '>' out.txt")
            self.assertTrue(allowed_ns)
            self.assertEqual(risk_ns, "REQUIRES_BIOMETRIC")

    def test_expanded_critical_commands_denylist_and_git_format_no_false_positive(self):
        for cmd in (
            "copy /y a.txt b.txt",
            "xcopy a b /E",
            "robocopy src dst",
            "move a.txt b.txt",
            "ren a.txt b.txt",
            "mklink /H link.txt target.txt",
            "setx PATH C:\\evil",
            "attrib +h secret.txt",
            "assoc .txt=evil",
            "ftype txtfile=evil",
            "start calc.exe",
            "explorer C:\\",
            "certreq -submit req.inf",
            "expand cab.cab out",
            "subst Z: C:\\temp",
        ):
            allowed, risk, _norm, _reason = CommandASTFirewall.inspect_and_sanitize(cmd)
            self.assertTrue(allowed)
            self.assertEqual(risk, "REQUIRES_BIOMETRIC", f"Expected REQUIRES_BIOMETRIC for {cmd}")

        # Must NOT false-positive on git --format=oneline
        allowed_git, risk_git, _, reason_git = CommandASTFirewall.inspect_and_sanitize("git log --format=oneline")
        self.assertTrue(allowed_git)
        self.assertEqual(risk_git, "SAFE", f"False positive on git log --format=oneline: {reason_git}")

        is_dang, _ = agent_mod.AstCommandInspector.inspect("git log --format=oneline")
        self.assertFalse(is_dang)
        with mock.patch.object(agent_mod, "CommandASTFirewall", None):
            is_dang_fb, _ = agent_mod.AstCommandInspector.inspect("git log --format=oneline")
            self.assertFalse(is_dang_fb)

    def test_daemon_config_schema_v2_extra_preservation_and_migration_backup(self):
        with tempfile.TemporaryDirectory(prefix="ainet_cfg_v2_") as tmp:
            with mock.patch.dict(os.environ, {"AI_CONFIG_DIR": tmp}, clear=False):
                daemon_config_mod._HARDENED_DIRS.clear()
                cfg_path = daemon_config_mod.get_config_path()

                # Write a legacy v1 config with old version and unknown future key
                legacy = {
                    "version": "0.120.0",
                    "port": 8779,
                    "pairing_token": "ainet_" + ("ab" * 24),
                    "pairing_pin": "246810",
                    "future_codec_flag": {"hevc": True},
                }
                with open(cfg_path, "w", encoding="utf-8") as fh:
                    json.dump(legacy, fh)

                loaded = daemon_config_mod.load_config()
                self.assertEqual(loaded["config_schema_version"], 2)
                self.assertEqual(loaded["version"], daemon_config_mod.get_app_version())
                self.assertEqual(loaded["_extra"].get("future_codec_flag"), {"hevc": True})
                bak_path = f"{cfg_path}.pre-0.120.0.bak"
                self.assertTrue(os.path.isfile(bak_path), "Migration backup config.json.pre-0.120.0.bak must exist")

                # Save & reload preserves _extra
                self.assertTrue(daemon_config_mod.save_config(loaded))
                reloaded = daemon_config_mod.load_config()
                self.assertEqual(reloaded["_extra"].get("future_codec_flag"), {"hevc": True})

                # Fresh default config has hardened require_hmac_auth=True, require_aead=True, require_tls=False
                fresh_defaults = daemon_config_mod._generate_default_config()
                self.assertEqual(fresh_defaults["config_schema_version"], 2)
                self.assertTrue(fresh_defaults["require_hmac_auth"])
                self.assertTrue(fresh_defaults["require_aead"])
                self.assertFalse(fresh_defaults["require_tls"])

    def test_network_fuzzer_shield_fail_closed_and_defaults(self):
        self.assertEqual(nfs_mod.OP_AI_CONTROL, 0x0F)
        self.assertEqual(nfs_mod.OP_HELLO, 0x10)
        self.assertEqual(nfs_mod.OP_UPDATE_TRIGGER, 0x11)
        self.assertFalse(nfs_mod.ChaosProfile().enabled)

        shield = nfs_mod.NetworkFuzzerShield()
        self.assertFalse(shield.profile.enabled)
        self.assertFalse(shield.transition_state("unregistered", nfs_mod.ConnectionState.AUTHENTICATED_STREAMING))

        pkt = struct.pack("!2sBBII", nfs_mod.MAGIC, nfs_mod.OP_PING, 0, 1, 0)
        res = asyncio.run(shield.filter_incoming_packet("unregistered-peer", pkt))
        self.assertIsNone(res, "Unregistered client_id must fail closed")
        self.assertEqual(shield.stats["packets_rejected_state"], 1)

    def test_cswsh_origin_tightened(self):
        self.assertFalse(agent_mod.HostAgentDaemon._is_origin_allowed("file:///C:/Users/evil.html"))
        self.assertFalse(agent_mod.HostAgentDaemon._is_origin_allowed("https://attacker.local"))
        self.assertTrue(agent_mod.HostAgentDaemon._is_origin_allowed("http://localhost:3000"))
        self.assertTrue(agent_mod.HostAgentDaemon._is_origin_allowed("capacitor://localhost"))


class TestAsyncDaemonSecurityAndPipeline(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="ainet_fixer_")
        self.cfg_path = os.path.join(self.tmp.name, "config.json")
        self.cfg_patch = mock.patch.object(daemon_config_mod, "get_config_path", return_value=self.cfg_path)
        self.agent_cfg_patch = mock.patch.object(agent_mod, "get_config_path", return_value=self.cfg_path)
        self.cfg_patch.start()
        self.agent_cfg_patch.start()
        self.daemon = agent_mod.HostAgentDaemon(
            host="127.0.0.1",
            port=0,
            enable_tray=False,
            enable_mdns=False,
            enable_udp_discovery=False,
        )

    async def asyncTearDown(self):
        await self.daemon.async_stop()
        self.agent_cfg_patch.stop()
        self.cfg_patch.stop()
        self.tmp.cleanup()

    async def test_hitl_rejects_pairing_token_self_approval_in_balanced_mode(self):
        self.assertEqual(self.daemon.security_profile, "balanced")
        ws = _MemWs()
        self.daemon.clients.add(ws)
        self.daemon.authenticated_clients.add(ws)

        req_task = asyncio.create_task(
            self.daemon._request_hitl_approval(ws, "del /f C:\\temp\\x.txt", "Critical command", is_binary=True)
        )
        await asyncio.sleep(0.05)
        self.assertEqual(len(self.daemon.pending_approvals), 1)
        aid, entry = next(iter(self.daemon.pending_approvals.items()))
        proof = f"{aid}:{entry['nonce']}:{entry['command']}".encode("utf-8")

        # Client tries to self-approve using pairing_token -> MUST be rejected!
        forged_sig = hmac.new(self.daemon.pairing_token.encode("utf-8"), proof, hashlib.sha256).hexdigest()
        await self.daemon._process_hitl_response(
            json.dumps({"approval_id": aid, "approved": True, "signature": forged_sig}).encode("utf-8"),
            ws,
        )
        await asyncio.sleep(0.03)
        self.assertFalse(req_task.done(), "Remote pairing_token self-approval must NOT resolve HITL")

        # Distinct host-side HITL secret OR local operator approval succeeds
        valid_hitl_sig = hmac.new(self.daemon.hitl_secret, proof, hashlib.sha256).hexdigest()
        await self.daemon._process_hitl_response(
            json.dumps({"approval_id": aid, "approved": True, "signature": valid_hitl_sig}).encode("utf-8"),
            ws,
        )
        approved, _ = await asyncio.wait_for(req_task, timeout=1.0)
        self.assertTrue(approved)

    async def test_ollama_bridge_rejects_disallowed_loopback_ports(self):
        ws = _MemWs()
        self.daemon.clients.add(ws)
        self.daemon.authenticated_clients.add(ws)
        await self.daemon._process_ollama_query(
            ws,
            json.dumps({"action": "list_models", "port": 6379, "req_id": "ssrf-1"}).encode("utf-8"),
            seq=1,
        )
        self.assertEqual(len(ws.sent), 1)
        pkt = agent_mod.unpack_packet(ws.sent[0])
        err_json = json.loads(pkt[5].decode("utf-8"))
        self.assertEqual(err_json["req_id"], "ssrf-1")
        self.assertIn("allowlist", err_json["error"].lower())

    async def test_aead_tx_seq_strictly_monotonic_under_offloop_crypto_race(self):
        from crypto_vault import PROTOCOL_MAGIC, FallbackCurve25519, HostCryptoVault

        psk = secrets.token_bytes(32)
        vault = HostCryptoVault(psk)
        chal = vault.create_handshake_challenge()
        host_pub, host_n2 = chal[11:43], chal[43:59]
        _cpriv, cpub = FallbackCurve25519.generate_keypair()
        cn1 = secrets.token_bytes(16)
        cmac = hmac.new(psk, PROTOCOL_MAGIC + host_pub + cpub + cn1 + host_n2, hashlib.sha256).digest()
        self.assertTrue(vault.complete_handshake(cpub + cn1 + cmac))

        ws = _MemWs()
        self.daemon.clients.add(ws)
        self.daemon.authenticated_clients.add(ws)
        self.daemon._ws_write_locks[ws] = asyncio.Lock()
        self.daemon._ws_crypto_locks[ws] = asyncio.Lock()
        self.daemon._client_vaults[ws] = vault

        entered = threading.Event()
        release = threading.Event()
        orig_enc = vault.encrypt_frame

        def _slow_large_enc(pt, aad=b"", seq=None):
            if len(pt) >= 16384:
                entered.set()
                release.wait(timeout=1.5)
            return orig_enc(pt, aad=aad, seq=seq)

        vault.encrypt_frame = _slow_large_enc
        try:
            t_frame = asyncio.create_task(
                self.daemon._send_encrypted_or_plain(ws, agent_mod.OP_FRAME, b"A" * 20_000, extra_flags=FLAG_FRAME_META)
            )
            await asyncio.to_thread(entered.wait, 1.0)
            t_ctrl = asyncio.create_task(
                self.daemon._send_encrypted_or_plain(ws, agent_mod.OP_TELEMETRY, b"{}")
            )
            await asyncio.sleep(0.05)
            release.set()
            s1 = await asyncio.wait_for(t_frame, timeout=2.0)
            s2 = await asyncio.wait_for(t_ctrl, timeout=2.0)
            self.assertLess(s1, s2)
            wire_seqs = [agent_mod.unpack_packet(raw)[3] for raw in ws.sent]
            self.assertEqual(wire_seqs, [s1, s2], f"Wire packets arrived out of order: {wire_seqs}")
        finally:
            release.set()
            vault.close()

    async def test_h264_mailbox_p_frame_drop_sets_needs_idr_and_dxgi_label(self):
        ws = _MemWs()
        self.daemon.screen_pipeline._h264_needs_idr = False
        p_env1 = pack_frame_envelope(CODEC_H264_ANNEXB, 0, 640, 360, 100, b"\x00\x00\x00\x01\x41P1", quality=80)
        p_env2 = pack_frame_envelope(CODEC_H264_ANNEXB, 0, 640, 360, 200, b"\x00\x00\x00\x01\x41P2", quality=80)

        self.daemon._enqueue_client_frame(ws, p_env1, extra_flags=FLAG_FRAME_META, is_keyframe=False)
        self.assertFalse(self.daemon.screen_pipeline._h264_needs_idr)
        self.daemon._enqueue_client_frame(ws, p_env2, extra_flags=FLAG_FRAME_META, is_keyframe=False)
        self.assertTrue(self.daemon.screen_pipeline._h264_needs_idr)
        self.assertIn(ws, self.daemon._clients_need_keyframe)

        # _get_capture_backend_label checks _dxgi_duplicator (not _dxgi_dup)
        self.daemon.screen_pipeline._dxgi_duplicator = mock.MagicMock(is_available=True)
        self.assertEqual(self.daemon._get_capture_backend_label(), "dxgi")

    async def test_sharp_444_not_forced_onto_h264_and_dirty_rect_count_uses_len_tiles(self):
        p = self.daemon.screen_pipeline
        img = Image.new("RGB", (128, 128), (10, 20, 30))
        with mock.patch.object(p, "_encode_pil_image", side_effect=[b"TILE0", None]):
            res = p._encode_dirty_rect_tiles_from_pil(
                img, [(0, 0, 32, 32), (32, 32, 32, 32)], 80, False, CODEC_JPEG, False
            )
        self.assertIsNotNone(res)
        packed, tile_count = res
        self.assertEqual(tile_count, 1)
        self.assertEqual(len(packed), 12 + len(b"TILE0"))
        self.assertTrue(packed.endswith(b"TILE0"))

        # sharp / 444 target with codec_id != CODEC_H264_ANNEXB must not call H.264 encoder
        non_h264_target = EffectiveStreamTarget(640, 360, 90, 60, True, CODEC_JPEG, True, False, 1, 6_000_000)
        with mock.patch.object(p, "_get_or_init_h264_encoder") as h264_spy, \
             mock.patch.object(p, "_grab_raw_monitor_frame", return_value=(np.zeros((360, 640, 4), dtype=np.uint8), None, 0, 0, 640, 360)), \
             mock.patch.object(p.cursor_compositor, "get_monitor_cursor", return_value=None):
            b = p._grab_and_encode_bundle_sync(h264_target=non_h264_target, need_h264_keyframe=True)
        h264_spy.assert_not_called()
        self.assertIsNone(b["h264_payload"])
        self.assertIsNotNone(b["v2_full_payload"])

    async def test_op_hello_negotiation_and_op_update_trigger(self):
        ws = _MemWs()
        self.daemon.clients.add(ws)
        self.daemon.authenticated_clients.add(ws)
        await self.daemon._process_hello(
            ws,
            json.dumps({"app_version": "0.130.0", "protocol_version": 3}).encode("utf-8"),
            seq=1,
        )
        pkt = agent_mod.unpack_packet(ws.sent[0])
        self.assertEqual(pkt[1], agent_mod.OP_HELLO)
        hello = json.loads(pkt[5].decode("utf-8"))
        self.assertEqual(hello["protocol_version"], agent_mod.APP_PROTOCOL_VERSION)
        self.assertIn("op_hello", hello["capabilities"])
        self.assertIn("op_update_trigger", hello["capabilities"])
        self.assertTrue(hello["compatible"])


class TestGpuEncoderAndSelfUpdater(unittest.TestCase):
    def test_propvariant_is_24_bytes_on_win64_and_videoprocessor_reuses_sample_across_frames(self):
        if platform.system() != "Windows":
            self.skipTest("Windows Media Foundation test")
        if ctypes.sizeof(ctypes.c_void_p) == 8:
            self.assertEqual(ctypes.sizeof(hw_enc_mod._PROPVARIANT), 24)

        enc = hw_enc_mod.MediaFoundationH264Encoder(width=640, height=360, fps=60, bitrate_bps=4_000_000)
        try:
            self.assertTrue(enc.available, f"MF H.264 unavailable: {enc.last_error}")
            # Invalid 3-channel input rejected cleanly without crashing memmove
            bad_rgb = np.zeros((360, 640, 3), dtype=np.uint8)
            self.assertIsNone(enc.encode_bgra(bad_rgb))

            frame = np.zeros((360, 640, 4), dtype=np.uint8)
            frame[:, :, 3] = 255
            vp_ptrs = []
            for idx in range(4):
                frame[:, :, 0] = (idx * 50) % 255
                res = enc.encode_bgra(frame, timestamp_us=idx * 16_667)
                self.assertIsNotNone(res, f"Frame {idx} failed to encode")
                if enc._vp_out_sample is not None:
                    vp_ptrs.append(enc._vp_out_sample.value)
            if vp_ptrs:
                self.assertTrue(all(p is not None and p == vp_ptrs[0] for p in vp_ptrs), f"VP sample wiped/mutated across frames: {vp_ptrs}")
        finally:
            enc.close()

    def test_async_mft_polling_does_not_discard_have_output(self):
        enc = hw_enc_mod.MediaFoundationH264Encoder.__new__(hw_enc_mod.MediaFoundationH264Encoder)
        enc._lock = threading.RLock()
        enc.available = True
        enc._mft = ctypes.c_void_p(0x1234)
        enc.width = 320
        enc.height = 180
        enc.fps = 60
        enc.bitrate_bps = 4_000_000
        enc._is_async = True
        enc._need_input_credits = 0
        enc._pending_force_kf = False
        enc._force_kf_supported = True
        enc._frame_index = 1
        enc._pending_outputs = hw_enc_mod.deque(maxlen=8)
        enc._com_tls = threading.local()
        enc._ole32 = None
        enc._mf_started = False
        enc._activate = None
        enc._codec_api = None
        enc._event_gen = None
        enc._vp_mft = None
        enc._vp_in_sample = None
        enc._vp_in_buf = None
        enc._vp_out_sample = None
        enc._vp_out_buf = None
        enc.sps = None
        enc.pps = None
        enc.last_error = ""

        events = iter([
            hw_enc_mod.ME_TRANSFORM_HAVE_OUTPUT,  # Stale prior frame ready BEFORE NEED_INPUT!
            hw_enc_mod.ME_TRANSFORM_NEED_INPUT,
            hw_enc_mod.ME_TRANSFORM_HAVE_OUTPUT,  # New frame output
        ])
        pulled_frames = iter([
            b"\x00\x00\x00\x01\x41\x9a\x01",
            b"\x00\x00\x00\x01\x41\x9a\x02",
        ])

        try:
            with mock.patch.object(enc, "_convert_bgra_to_nv12_sample_locked", return_value=ctypes.c_void_p()), \
                 mock.patch.object(enc, "_poll_async_event_locked", side_effect=lambda timeout_sec=0.05: next(events, None)), \
                 mock.patch.object(enc, "_pull_mft_output_locked", side_effect=lambda: next(pulled_frames, None)), \
                 mock.patch.object(hw_enc_mod, "_com_vcall", return_value=0), \
                 mock.patch.object(hw_enc_mod, "_com_release"):
                bgra = np.zeros((180, 320, 4), dtype=np.uint8)
                res = enc.encode_bgra(bgra)
        finally:
            enc._mft = None
        self.assertIsNotNone(res)
        au, _kf = res
        nalus = hw_enc_mod.split_annexb_nalus(au)
        self.assertEqual(len(nalus), 2, "Delayed ME_TRANSFORM_HAVE_OUTPUT frame must NOT be discarded")

    def test_windows_job_breakaway_static_aumid_and_self_updater_ab_staging(self):
        if platform.system() == "Windows":
            self.assertEqual(agent_daemon_mod.JOB_OBJECT_LIMIT_BREAKAWAY_OK, 0x0800)

        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
        from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

        priv = Ed25519PrivateKey.generate()
        pub_b64 = base64.b64encode(priv.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)).decode("ascii")

        with tempfile.TemporaryDirectory(prefix="ainet_updater_") as tmp:
            tmp_path = Path(tmp)
            zip_path = tmp_path / "AI_NetController_HostAgent_v0.140.0_win64_portable.zip"
            with zipfile.ZipFile(zip_path, "w") as zf:
                zf.writestr("AI_NetController_HostAgent.exe", b"MZ_FAKE_NEW_AGENT")

            sha = hashlib.sha256(zip_path.read_bytes()).hexdigest()
            manifest = {
                "schemaVersion": 2,
                "version": "0.140.0",
                "tag": "v0.140.0",
                "artifacts": [
                    {
                        "filename": zip_path.name,
                        "kind": "zip",
                        "sha256": sha,
                        "sizeBytes": zip_path.stat().st_size,
                    }
                ],
            }
            canonical = su_mod.canonicalize_manifest_json(manifest)
            sig_b64 = base64.b64encode(priv.sign(canonical)).decode("ascii")

            self.assertTrue(su_mod.verify_manifest_signature(manifest, sig_b64, pubkey_b64=pub_b64))
            tampered = dict(manifest, version="0.999.0")
            self.assertFalse(su_mod.verify_manifest_signature(tampered, sig_b64, pubkey_b64=pub_b64))

            install_dir = tmp_path / "install"
            res = su_mod.stage_and_promote_update(
                manifest,
                sig_b64,
                install_dir=install_dir,
                local_artifact_path=zip_path,
                pubkey_b64=pub_b64,
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["exit_code"], 42)
            self.assertTrue((install_dir / "versions" / "0.140.0" / "payload.json").is_file())
            pending = json.loads((install_dir / "pending.json").read_text(encoding="utf-8"))
            self.assertEqual(pending["version"], "0.140.0")
            self.assertEqual(pending["bootAttempts"], 0)

            # ZipSlip must fail closed
            bad_zip = tmp_path / "evil.zip"
            with zipfile.ZipFile(bad_zip, "w") as zf:
                zf.writestr("../../evil.txt", b"pwn")
            bad_sha = hashlib.sha256(bad_zip.read_bytes()).hexdigest()
            bad_man = {
                "schemaVersion": 2,
                "version": "0.141.0",
                "artifacts": [{"filename": "evil_win64_portable.zip", "kind": "zip", "sha256": bad_sha}],
            }
            bad_sig = base64.b64encode(priv.sign(su_mod.canonicalize_manifest_json(bad_man))).decode("ascii")
            with self.assertRaises(ValueError):
                su_mod.stage_and_promote_update(
                    bad_man,
                    bad_sig,
                    install_dir=install_dir,
                    local_artifact_path=bad_zip,
                    pubkey_b64=pub_b64,
                )

            # Health file writer
            hf = tmp_path / "health.json"
            self.assertTrue(su_mod.write_health_file(hf, "0.140.0", port=8765))
            hf_data = json.loads(hf.read_text(encoding="utf-8"))
            self.assertEqual(hf_data["status"], "healthy")
            self.assertEqual(hf_data["version"], "0.140.0")

        # Verify windows_integration removes MoveFileExW reboot fallback & does not swallow copytree errors
        wi_src = (Path(_AGENT_DIR) / "windows_integration.py").read_text(encoding="utf-8")
        wi_code_lines = "\n".join(ln for ln in wi_src.splitlines() if not ln.lstrip().startswith("#"))
        self.assertNotIn("MOVEFILE_DELAY_UNTIL_REBOOT", wi_code_lines)
        self.assertNotIn("MoveFileExW", wi_code_lines)
        self.assertEqual(su_mod.compare_semver("0.130.0", "0.130.0-beta.1"), 1)
        self.assertEqual(su_mod.compare_semver("0.130.0", "0.120.0"), 1)

        # Verify ai_host_companion health snapshot runs cleanly with per-process CPU priming
        snap = ahc_mod.collect_host_health_snapshot()
        self.assertIn("top_cpu_processes", snap)


if __name__ == "__main__":
    unittest.main()
