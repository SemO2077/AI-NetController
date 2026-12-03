#!/usr/bin/env python3
"""
AI NetController - Quantitative Performance Benchmark Suite
Measures Host Agent X25519 ECDH, ChaCha20-Poly1305 AEAD, AST Firewall LRU,
and spatial delta short-circuit throughput.
"""

import io
import os
import sys
import time
import zlib

# Ensure agent directory is importable directly
REPO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
AGENT_DIR = os.path.join(REPO_DIR, "agent")
if AGENT_DIR not in sys.path:
    sys.path.insert(0, AGENT_DIR)

from command_ast_firewall import CommandASTFirewall
from crypto_handshake import AuthenticatedCipher, FastX25519, PurePythonX25519, derive_session_key
from dxgi_capture import WinTimerPeriodGuard, compute_numpy_dirty_rects
from hw_video_encoder import MediaFoundationH264Encoder
from protocol_v2 import pack_dirty_rect_tiles, DirtyRectTile


def main() -> None:
    print("=========================================================================")
    print("  AI NETCONTROLLER - QUANTITATIVE PERFORMANCE BENCHMARK SUITE")
    print("=========================================================================\n")

    # -------------------------------------------------------------
    # 1. Crypto ECDH Key Exchange: Pure-Python vs FastX25519 C-Extension
    # -------------------------------------------------------------
    rounds_ecdh = 300
    print(f"[Benchmark 1] X25519 ECDH Key Exchange ({rounds_ecdh} complete dual-party exchanges)...")

    # Pure Python
    t0 = time.perf_counter()
    h_sec = b""
    for _ in range(rounds_ecdh):
        h_priv = PurePythonX25519.generate_private_key()
        h_pub = PurePythonX25519.public_key_from_private(h_priv)
        c_priv = PurePythonX25519.generate_private_key()
        c_pub = PurePythonX25519.public_key_from_private(c_priv)
        h_sec = PurePythonX25519.compute_shared_secret(h_priv, c_pub)
        c_sec = PurePythonX25519.compute_shared_secret(c_priv, h_pub)
        if h_sec != c_sec:
            raise RuntimeError("PurePythonX25519 shared secret mismatch")
    pure_ecdh_ms = max((time.perf_counter() - t0) * 1000, 1e-6)
    pure_ecdh_rate = rounds_ecdh / (pure_ecdh_ms / 1000)

    # Fast Hardware C-extension
    t0 = time.perf_counter()
    for _ in range(rounds_ecdh):
        h_priv = FastX25519.generate_private_key()
        h_pub = FastX25519.public_key_from_private(h_priv)
        c_priv = FastX25519.generate_private_key()
        c_pub = FastX25519.public_key_from_private(c_priv)
        h_sec = FastX25519.compute_shared_secret(h_priv, c_pub)
        c_sec = FastX25519.compute_shared_secret(c_priv, h_pub)
        if h_sec != c_sec:
            raise RuntimeError("FastX25519 shared secret mismatch")
    fast_ecdh_ms = max((time.perf_counter() - t0) * 1000, 1e-6)
    fast_ecdh_rate = rounds_ecdh / (fast_ecdh_ms / 1000)
    ecdh_speedup = pure_ecdh_ms / fast_ecdh_ms

    print(f"  - Pure Python ECDH:     {pure_ecdh_ms:7.2f} ms ({pure_ecdh_rate:8.1f} exchanges/sec, {pure_ecdh_ms/rounds_ecdh:.4f} ms/op)")
    print(f"  - Fast Hardware ECDH:   {fast_ecdh_ms:7.2f} ms ({fast_ecdh_rate:8.1f} exchanges/sec, {fast_ecdh_ms/rounds_ecdh:.4f} ms/op)")
    print(f"  >>> Speedup: {ecdh_speedup:.1f}x FASTER (ECDH Latency reduced by {((pure_ecdh_ms - fast_ecdh_ms)/pure_ecdh_ms)*100:.1f}%)\n")

    # -------------------------------------------------------------
    # 2. ChaCha20-Poly1305 AEAD Stream (10,000 frames)
    # -------------------------------------------------------------
    aead_rounds = 10000
    print(f"[Benchmark 2] ChaCha20-Poly1305 AEAD ({aead_rounds:,} telemetry frames)...")
    salt = os.urandom(16)
    key = derive_session_key(h_sec, salt)
    cipher = AuthenticatedCipher(key)
    payload = b"AI-NETCONTROLLER-TELEMETRY-PAYLOAD-SAMPLE-FRAME-DATA-CPU-RAM-120HZ"
    nonce = os.urandom(12)
    aad = b"HEADER_AAD_METADATA"

    t0 = time.perf_counter()
    for _ in range(aead_rounds):
        ct = cipher.encrypt(nonce, payload, aad=aad)
        pt = cipher.decrypt(nonce, ct, aad=aad)
        if pt != payload:
            raise RuntimeError("ChaCha20-Poly1305 decrypt mismatch")
    aead_ms = max((time.perf_counter() - t0) * 1000, 1e-6)
    aead_rate = aead_rounds / (aead_ms / 1000)
    print(f"  - ChaCha20-Poly1305:    {aead_ms:7.2f} ms ({aead_rate:8.1f} frames/sec, {aead_ms/aead_rounds:.5f} ms/frame)\n")

    # -------------------------------------------------------------
    # 3. Command AST Firewall: Uncached vs 2048-Entry LRU Cache (5,000 checks)
    # -------------------------------------------------------------
    ast_rounds = 5000
    print(f"[Benchmark 3] Command AST Firewall ({ast_rounds:,} command inspections)...")
    cmds = [
        "echo hello world",
        "Get-Process | Select-Object -First 10",
        "dir C:\\Windows",
        "ipconfig /all",
        "del /f /q C:\\Windows\\System32\\hal.dll",
        "format C: /fs:NTFS /y",
        'r^m -r"f" /',
        "p`o`w`e`r`s`h`e`l`l -enc JABzAD0A",
        "systeminfo",
        "netstat -ano",
    ]

    # Uncached baseline
    t0 = time.perf_counter()
    for i in range(ast_rounds):
        cmd = cmds[i % len(cmds)]
        CommandASTFirewall._inspect_and_sanitize_uncached(cmd)
    uncached_ast_ms = max((time.perf_counter() - t0) * 1000, 1e-6)
    uncached_ast_rate = ast_rounds / (uncached_ast_ms / 1000)

    # Cached (with LRU)
    t0 = time.perf_counter()
    for i in range(ast_rounds):
        cmd = cmds[i % len(cmds)]
        CommandASTFirewall.inspect_and_sanitize(cmd)
    cached_ast_ms = max((time.perf_counter() - t0) * 1000, 1e-6)
    cached_ast_rate = ast_rounds / (cached_ast_ms / 1000)
    ast_speedup = uncached_ast_ms / cached_ast_ms

    print(f"  - Uncached AST Checks:  {uncached_ast_ms:7.2f} ms ({uncached_ast_rate:8.1f} checks/sec, {uncached_ast_ms/ast_rounds:.4f} ms/op)")
    print(f"  - LRU-Cached AST:       {cached_ast_ms:7.2f} ms ({cached_ast_rate:8.1f} checks/sec, {cached_ast_ms/ast_rounds:.4f} ms/op)")
    print(f"  >>> Speedup: {ast_speedup:.1f}x FASTER (AST Inspection Overhead reduced by {((uncached_ast_ms - cached_ast_ms)/uncached_ast_ms)*100:.1f}%)\n")

    # -------------------------------------------------------------
    # 4. Screen Spatial Delta Pipeline: Full CRC32 Grid vs Static Short-Circuit (500 frames)
    # -------------------------------------------------------------
    delta_rounds = 500
    print(f"[Benchmark 4] Screen Spatial Delta Pipeline ({delta_rounds} frames @ 1080p 8.3MB)...")
    raw_sample = bytearray(1920 * 1080 * 4)  # 8.3 MB frame
    w_shot, h_shot = 1920, 1080
    grid_rows, grid_cols = 8, 8
    block_h, block_w = h_shot // grid_rows, w_shot // grid_cols
    raw_mv = memoryview(raw_sample)

    # Full 64-block CRC32 recalculation baseline
    t0 = time.perf_counter()
    for _ in range(delta_rounds):
        current_hash = zlib.adler32(bytes(raw_mv[::2048]))
        new_grid = []
        for r in range(grid_rows):
            for c in range(grid_cols):
                sample_offset = (r * block_h * w_shot + c * block_w) * 4
                sample_slice = raw_mv[sample_offset:sample_offset + (block_w * 4)]
                new_grid.append(zlib.crc32(sample_slice))
    full_delta_ms = max((time.perf_counter() - t0) * 1000, 1e-6)
    full_delta_rate = delta_rounds / (full_delta_ms / 1000)

    # Optimized static frame short-circuit (Desktop idle pipeline)
    last_hash = zlib.adler32(bytes(raw_mv[::2048]))
    consecutive_static = 5
    t0 = time.perf_counter()
    for _ in range(delta_rounds):
        current_hash = zlib.adler32(bytes(raw_mv[::2048]))
        is_static = current_hash == last_hash
        if is_static and consecutive_static > 3:
            pass  # Short-circuit frame
        else:
            new_grid = []
            for r in range(grid_rows):
                for c in range(grid_cols):
                    sample_offset = (r * block_h * w_shot + c * block_w) * 4
                    sample_slice = raw_mv[sample_offset:sample_offset + (block_w * 4)]
                    new_grid.append(zlib.crc32(sample_slice))
    opt_delta_ms = max((time.perf_counter() - t0) * 1000, 1e-6)
    opt_delta_rate = delta_rounds / (opt_delta_ms / 1000)
    delta_speedup = full_delta_ms / opt_delta_ms

    print(f"  - Full 64-Block CRC32:  {full_delta_ms:7.2f} ms ({full_delta_rate:8.1f} frames/sec, {full_delta_ms/delta_rounds:.4f} ms/frame)")
    print(f"  - Static Short-Circuit: {opt_delta_ms:7.2f} ms ({opt_delta_rate:8.1f} frames/sec, {opt_delta_ms/delta_rounds:.4f} ms/frame)")
    print(f"  >>> Speedup: {delta_speedup:.1f}x FASTER (Frame Delta Evaluation Overhead reduced by {((full_delta_ms - opt_delta_ms)/full_delta_ms)*100:.1f}%)\n")

    # -------------------------------------------------------------
    # 5. Streaming Resize, Codec Quality (4:4:4 vs 4:2:0), Dirty Rects, H.264 & Pacing
    # -------------------------------------------------------------
    resize_box_ms = resize_bilin_ms = resize_lanczos_ms = 0.0
    jpeg_420_ms = jpeg_444_ms = dirty_enc_ms = h264_enc_ms = 0.0
    jpeg_420_bytes = jpeg_444_bytes = dirty_bytes = h264_bytes = 0
    pacing_stats = {}

    try:
        import numpy as np
        from PIL import Image

        # Synthetic 4K BGRA desktop frame with crisp text-like edges + subtle gradient
        src_bgra = np.zeros((2160, 3840, 4), dtype=np.uint8)
        src_bgra[:, :, 0] = 32
        src_bgra[:, :, 1] = 38
        src_bgra[:, :, 2] = 48
        src_bgra[:, :, 3] = 255
        src_bgra[120:140, 100:1800, :3] = 240
        src_bgra[300:900:8, 200:2400, :3] = 220

        src_img = Image.frombuffer("RGB", (3840, 2160), src_bgra, "raw", "BGRX", 0, 1)

        print("[Benchmark 5] 4K -> 1080p Downscale Algorithms (BOX vs BILINEAR vs LANCZOS, 15 frames)...")
        resize_rounds = 15
        for label, method_name in (("BOX", "BOX"), ("BILINEAR", "BILINEAR"), ("LANCZOS", "LANCZOS")):
            resamp = getattr(getattr(Image, "Resampling", Image), method_name)
            t0 = time.perf_counter()
            for _ in range(resize_rounds):
                _ = src_img.resize((1920, 1080), resamp)
            avg_ms = ((time.perf_counter() - t0) * 1000.0) / resize_rounds
            print(f"  - {label:<10}: {avg_ms:6.2f} ms/frame")
            if label == "BOX":
                resize_box_ms = avg_ms
            elif label == "BILINEAR":
                resize_bilin_ms = avg_ms
            else:
                resize_lanczos_ms = avg_ms
        print()

        print("[Benchmark 6] 1080p Encoding (4:2:0 Fast vs 4:4:4 Accurate vs Dirty-Rect Batch, 20 frames)...")
        fhd_a = np.ascontiguousarray(src_bgra[:1080, :1920, :])
        fhd_b = fhd_a.copy()
        # Simulate cursor/typing localized change (~1% area)
        fhd_b[220:280, 420:640, :3] = 255
        fhd_pil = Image.frombuffer("RGB", (1920, 1080), fhd_b, "raw", "BGRX", 0, 1)

        enc_rounds = 20
        t0 = time.perf_counter()
        for _ in range(enc_rounds):
            buf = io.BytesIO()
            fhd_pil.save(buf, format="JPEG", quality=80, subsampling=2, optimize=False)
            jpeg_420_bytes = buf.tell()
        jpeg_420_ms = ((time.perf_counter() - t0) * 1000.0) / enc_rounds

        t0 = time.perf_counter()
        for _ in range(enc_rounds):
            buf = io.BytesIO()
            fhd_pil.save(buf, format="JPEG", quality=88, subsampling=0, optimize=False)
            jpeg_444_bytes = buf.tell()
        jpeg_444_ms = ((time.perf_counter() - t0) * 1000.0) / enc_rounds

        t0 = time.perf_counter()
        for _ in range(enc_rounds):
            rects = compute_numpy_dirty_rects(fhd_a, fhd_b, tile_size=64, max_tiles=32, max_area_ratio=0.55)
            tiles = []
            for rx, ry, rw, rh in (rects or []):
                crop = fhd_pil.crop((rx, ry, rx + rw, ry + rh))
                tbuf = io.BytesIO()
                crop.save(tbuf, format="JPEG", quality=85, subsampling=0, optimize=False)
                tiles.append(DirtyRectTile(x=rx, y=ry, width=rw, height=rh, data=tbuf.getvalue()))
            dirty_bytes = len(pack_dirty_rect_tiles(tiles, 1920, 1080)) if tiles else 0
        dirty_enc_ms = ((time.perf_counter() - t0) * 1000.0) / enc_rounds

        print(f"  - JPEG 4:2:0 q80 (motion):    {jpeg_420_ms:6.2f} ms/frame ({jpeg_420_bytes / 1024.0:6.1f} KiB)")
        print(f"  - JPEG 4:4:4 q88 (settling):  {jpeg_444_ms:6.2f} ms/frame ({jpeg_444_bytes / 1024.0:6.1f} KiB)")
        print(f"  - Dirty-Rect Tile Encode:     {dirty_enc_ms:6.2f} ms/frame ({dirty_bytes / 1024.0:6.1f} KiB)\n")

        print("[Benchmark 7] Hardware Media Foundation H.264 Encode (1080p @ 60 FPS)...")
        try:
            h264_enc = MediaFoundationH264Encoder(1920, 1080, fps=60, bitrate_bps=8_000_000)
            if h264_enc.available:
                h264_rounds = 20
                # Warm up 1st IDR frame
                _ = h264_enc.encode_bgra(fhd_b, force_keyframe=True, timestamp_us=0)
                t0 = time.perf_counter()
                total_h264_bytes = 0
                for idx in range(h264_rounds):
                    out = h264_enc.encode_bgra(fhd_b if idx % 2 == 0 else fhd_a, force_keyframe=False, timestamp_us=(idx + 1) * 16_666)
                    if out is not None:
                        total_h264_bytes += len(out[0])
                h264_enc_ms = ((time.perf_counter() - t0) * 1000.0) / h264_rounds
                h264_bytes = total_h264_bytes // max(1, h264_rounds)
                backend = getattr(h264_enc, "backend_name", "media_foundation")
                print(f"  - MF H.264 ({backend}): {h264_enc_ms:6.2f} ms/frame (avg AU {h264_bytes / 1024.0:6.1f} KiB)\n")
            else:
                print("  - MF H.264 not supported on this platform.\n")
            h264_enc.close()
        except Exception as exc:
            print(f"  - MF H.264 unavailable on this host: {exc}\n")

        print("[Benchmark 8] Windows Precision Deadline Pacing Jitter (60 FPS & 120 FPS)...")
        with WinTimerPeriodGuard(1):
            for fps_target in (60, 120):
                period = 1.0 / float(fps_target)
                samples = 45
                jitter_ms = []
                next_dl = time.perf_counter() + period
                prev_tick = time.perf_counter()
                for _ in range(samples):
                    rem = next_dl - time.perf_counter()
                    if rem > 0:
                        time.sleep(rem)
                    now_t = time.perf_counter()
                    jitter_ms.append(abs((now_t - prev_tick) - period) * 1000.0)
                    prev_tick = now_t
                    next_dl += period
                    if now_t - next_dl > 2.0 * period:
                        next_dl = now_t
                s_jit = sorted(jitter_ms)
                p50 = s_jit[int(0.50 * (len(s_jit) - 1))]
                p95 = s_jit[int(0.95 * (len(s_jit) - 1))]
                p99 = s_jit[int(0.99 * (len(s_jit) - 1))]
                pacing_stats[fps_target] = (p50, p95, p99)
                print(f"  - {fps_target:>3} FPS ({period*1000:5.2f} ms period): p50={p50:5.2f} ms, p95={p95:5.2f} ms, p99={p99:5.2f} ms")
        print()
    except Exception as bench_exc:
        print(f"  - Streaming benchmark skipped due to environment error: {bench_exc}\n")

    # -------------------------------------------------------------
    # Summary Comparison Table
    # -------------------------------------------------------------
    print("=========================================================================")
    print("  QUANTITATIVE PERFORMANCE SUMMARY (HOST AGENT RUNTIME)")
    print("=========================================================================")
    print(f"  {'Subsystem / Operation':<32} | {'Before':<10} | {'After':<10} | {'Improvement':<12}")
    print("  " + "-" * 32 + "-+-" + "-" * 10 + "-+-" + "-" * 10 + "-+-" + "-" * 12)
    print(f"  {'X25519 ECDH (300 exchanges)':<32} | {pure_ecdh_ms:7.1f} ms | {fast_ecdh_ms:7.1f} ms | {ecdh_speedup:4.1f}x faster")
    print(f"  {'AST Firewall (5,000 checks)':<32} | {uncached_ast_ms:7.1f} ms | {cached_ast_ms:7.1f} ms | {ast_speedup:4.1f}x faster")
    print(f"  {'Screen Delta Hash (500 frames)':<32} | {full_delta_ms:7.1f} ms | {opt_delta_ms:7.1f} ms | {delta_speedup:4.1f}x faster")
    print(f"  {'ChaCha20-Poly1305 (10,000 pkts)':<32} | {'--':>7}    | {aead_ms:7.1f} ms | {aead_rate:7.0f} pkt/s")
    if resize_box_ms > 0:
        print(f"  {'4K->1080p Downscale (BOX/BILIN)':<32} | {'--':>7}    | {resize_box_ms:4.1f}/{resize_bilin_ms:4.1f} | LANCZOS {resize_lanczos_ms:4.1f}ms")
    if jpeg_420_ms > 0:
        print(f"  {'1080p Dirty-Rect vs Full 4:4:4':<32} | {jpeg_444_ms:7.1f} ms | {dirty_enc_ms:7.1f} ms | {dirty_bytes/1024.0:5.1f} KiB/f")
    if h264_enc_ms > 0:
        print(f"  {'MF H.264 1080p HW Encode':<32} | {'--':>7}    | {h264_enc_ms:7.2f} ms | {h264_bytes/1024.0:5.1f} KiB/f")
    if 60 in pacing_stats and 120 in pacing_stats:
        print(f"  {'Pacing Jitter p50 (60/120 FPS)':<32} | {'--':>7}    | {pacing_stats[60][0]:4.2f}/{pacing_stats[120][0]:4.2f} | p95 {pacing_stats[60][1]:4.2f}/{pacing_stats[120][1]:4.2f}ms")
    print("=========================================================================\n")


if __name__ == "__main__":
    main()
