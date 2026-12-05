# AI NetController Beta 0.120.00 (`v0.120.0`) — Patch Notes

**AI NetController Beta 0.120.00 (`v0.120.0`)** delivers an end-to-end **Ultra-Smooth, High-Resolution Streaming Overhaul** across the **Windows Host Agent (`agent/`)**, **Flutter Android Mobile Companion (`apps/mobile/`)**, **React + Express Web Console (`apps/web/`)**, and **Wire Protocol v2 (`docs/PROTOCOL.md`)** — unlocking native 1080p/1440p/4K clarity, crisp 4:4:4 desktop text, locked 60–120 FPS pacing, DXGI Desktop Duplication, dirty-rect delta tiles, hardware H.264 video transport, and rock-solid stream recovery.

---

## What's New & Changed in Update `0.120.00` (`v0.120.0`)

### 1. Windows Host Agent Streaming Engine (`agent/`)
- **Native Windows DXGI Desktop Duplication & Pipelined Capture (`agent/dxgi_capture.py`, `agent/agent.py`, `agent/multi_monitor_streamer.py`)**:
  - Added pure-`ctypes`/COM `DxgiDesktopDuplicator` (`dxgi.dll` + `d3d11.dll`) with multi-adapter Optimus output matching, zero-CPU timeout detection, hardware `GetFrameDirtyRects` extraction & coalescing, 2.0s self-healing cooldown on `DXGI_ERROR_ACCESS_LOST`/UAC/lock transitions, and automatic `mss` + SIMD numpy 64×64 block-diff fallback.
  - Decoupled capture into a 3-slot triple-buffer producer thread overlapping capture `N+1` with encode/send `N`.
- **Hardware H.264 Encoder (`agent/hw_video_encoder.py`)**:
  - Added in-process Windows Media Foundation H.264 MFT encoder (`mfplat.dll`, auto-selecting `Intel Quick Sync Video H.264 Encoder MFT` hardware async MFT or sync MFT fallback + `VideoProcessorMFT` SIMD ARGB32→NV12), dynamic ABR bitrate control, and instant `SPS + PPS + IDR` Annex-B keyframes on `OP_FRAME_SYNC`.
- **Precision Frame Pacing & 120 FPS Ceiling (`agent/agent.py`, `agent/daemon_config.py`)**:
  - Scoped `WinTimerPeriodGuard` (`winmm.timeBeginPeriod(1)`) while clients are actively streaming, paired with a monotonic deadline accumulator (`next_deadline += 1 / eff_fps`) and lifted FPS caps from `60` to `120` (default `60`).
- **Crisp Resolution, Chroma & 1-Slot Latest-Frame-Wins Sender (`agent/stream_abr.py`, `agent/agent.py`)**:
  - Raised default target resolution to `1920×1080` (up to `5120×2160`) and default `jpeg_quality` to `80` (snapshots up to `2560×1440` on an isolated executor).
  - Replaced nearest-neighbor downscaling with Pillow `BOX`/`BILINEAR`/`LANCZOS`, added adaptive `4:4:4` chroma + accurate DCT on crisp/settling frames, real quality-boosted `FRAME_FLAG_SETTLING` frames, and proportional cursor scaling.
  - Raised WebSocket `write_limit=(1_048_576, 262_144)` and socket buffers (`SO_SNDBUF=1 MiB`, `SO_RCVBUF=512 KiB`), replaced silent drops with per-client 1-slot latest-frame-wins sender tasks (guaranteeing final-frame delivery before idle), split `_ws_crypto_locks` from `_ws_write_locks`, and added per-client `StreamAbrManager` congestion control & snapshot isolation.

### 2. Flutter Android Mobile Companion (`apps/mobile/`)
- **Resolution, Sharpness & Refresh Alignment (`viewport_stream_widget.dart`, `zero_gc_video_pipeline.dart`, `app_preferences.dart`, `MainActivity.kt`)**:
  - Fixed portrait & 20:9 aspect-ratio viewport negotiation crushing, added `Crisp` (`2560×1440 Q88 4:4:4`) & `Ultra` (`3840×2160 Q92 4:4:4`) presets, `90/120` FPS toggles, zoom-aware resolution boost (`>1.5x`), and `'auto'` RTT hysteresis.
  - Switched `RawImage` to `FilterQuality.medium` (`high` when zoomed `>1.5x`), `ImmutableBuffer.fromUint8List` + `ImageDescriptor.encoded`, vsync presentation latch, jitter-tolerant `Stopwatch` FPS gate, and `ZeroGcVideoRenderer` inside `PipStreamViewer`; removed `BackdropFilter` blur over 60 FPS video.
  - Added Android `120Hz/60Hz` integer refresh-rate selection + `Surface.setFrameRate` (API 30+).
- **Hardware H.264, BoringSSL AEAD, Dirty-Rects & Reliability (`MainActivity.kt`, `frame_decrypt_isolate.dart`, `host_connection_client.dart`, `host_snapshot_preview.dart`, `thermal_governor.dart`, `connection_diagnostics_sheet.dart`)**:
  - Added Kotlin `MediaCodec` (`KEY_LOW_LATENCY=1`) + `SurfaceProducer` (`Texture`) H.264 decoder with seamless `ZeroGcVideoRenderer` fallback, Android BoringSSL `ChaCha20-Poly1305` background decryption, GPU dirty-rect tile compositing, wired `PowerManager`/`BatteryManager` thermal governor (`60 → 45 → 30 → 15`), and live diagnostics HUD metrics.
  - Isolated `HostSnapshotPreview` via `acquireLiveStream()`/`releaseLiveStream()` + `TickerMode` guards so background cards never clobber live streams; enabled `TCP_NODELAY`; added 2.5s keyframe + 6s soft-reconnect stall watchdog.

### 3. Web Console & Wire Protocol v2 (`apps/web/`, `docs/PROTOCOL.md`)
- **Zero-BigInt AEAD, `OffscreenCanvas` & `WebCodecs` (`cryptoVault.ts`, `binaryFramer.ts`, `networkWorker.ts`, `ScreenViewerModal.tsx`, `agentRpc.ts`)**:
  - Rewrote `poly1305AeadTag` using 26-bit limb integer math + `Uint32Array` ChaCha20 (`~1.49 ms/frame` @ 200KB, zero GC churn, plain HTTP compatible).
  - Added `PacketReassembler`, 12B `OP_FRAME_ACK` (`!IIHH`), worker `OffscreenCanvas` rendering (`desynchronized: true`, `imageSmoothingQuality = 'high'`) + dirty-rect compositing, `[SecureContext]` `WebCodecs VideoDecoder` H.264 support (auto-falling back on plain HTTP LAN), `4K/1440p/1080p` + `Sharp Text (4:4:4)` + `120 FPS` presets, 60 Hz binary mouse moves, isolated HUD memoization, stall watchdog, and `wss://` TLS support in `agentRpc.ts`.
  - Added backwards-compatible Protocol v2 negotiation (`OP_VIEWPORT_RESIZE` `0x0A`, `OP_TELEMETRY.stream_caps`, and 18B `FLAG_FRAME_META` `0x10` frame envelopes).

### 4. Streaming Black-Screen & Pipeline Reliability Fixes
- **Windows Host Agent (`agent/dxgi_capture.py`, `agent/hw_video_encoder.py`, `agent/agent.py`)**:
  - Rejected initial `LastPresentTime == 0` / all-black uninitialized DXGI Desktop Duplication frames until DWM presents valid pixels (falling back seamlessly to `mss` for instant initial keyframes).
  - Enforced COM `COINIT_MULTITHREADED` initialization inside the `ScreenCapture` thread and preserved single-thread DXGI session affinity.
  - Set `MF_MT_DEFAULT_STRIDE` on `CLSID_VideoProcessorMFT` (`ARGB32 -> NV12`) to fix vertically flipped H.264 output, offloaded H.264 MFT startup probing so `OP_TELEMETRY` / event-loop latency never stalls, kept H.264 clients on H.264 IDR refresh across settling frames (eliminating mid-stream codec thrashing), and propagated `need_legacy_keyframe` on initial connect.
- **Flutter Android Companion (`MainActivity.kt`, `zero_gc_video_pipeline.dart`, `viewport_stream_widget.dart`)**:
  - Dispatched `SurfaceProducer` creation, resizing, and teardown onto the Android main thread without holding `decoderLock`.
  - Fixed `MediaCodec` Surface frame rendering (`render = !isCodecConfig && !isEos` rather than `info.size > 0`), split Annex-B SPS/PPS NALUs into `BUFFER_FLAG_CODEC_CONFIG`, added crop-rect output sizing and non-zero `dequeueOutputBuffer` wait timeouts, exempted H.264 from UI FPS jitter drops, and gated `Texture(textureId)` activation on rendered output with automatic fallback to `ZeroGcVideoRenderer`.
- **Web Console (`apps/web/src/utils/h264AnnexB.ts`, `networkWorker.ts`, `ScreenViewerModal.tsx`)**:
  - Added required `avc: { format: 'annexb' }` WebCodecs `VideoDecoder` configuration, dynamic `avc1.PPCCLL` parsing from Annex-B SPS bytes, and a zero-output fallback watchdog with immediate `0x0A` renegotiation.
  - Replaced self-resetting `OffscreenCanvas` cleanup with loop-free `WeakSet` + `canvasEpoch` element tracking, cached-frame/keyframe repaint on `ATTACH_CANVAS`, and `STREAM_STATS` `hasFrame` recovery.

---

## Release Deliverables (`v0.120.0` / `0.120.00`)

| File | Target Platform | Description |
| :--- | :--- | :--- |
| `AI_NetController_HostAgent_v0.120.0_win64.exe` | Windows 10/11 x64 | Standalone signed Host Agent executable with DXGI, MF H.264 & 120 FPS streaming |
| `AI_NetController_HostAgent_v0.120.0_win64_portable.zip` | Windows x64 | Signed `--onedir` archive containing Host Agent build, source, and MSIX manifest |
| `AI_NetController_v0.120.0_arm64-v8a.apk` | Android 7.0–16 (`arm64-v8a`) | Compact 64-bit native Flutter Android APK (`0.120.00-beta`, `versionCode 1200`) |
| `AI_NetController_v0.120.0.apk` | Android Universal (`arm64-v8a`, `armeabi-v7a`, `x86_64`) | Multi-ABI universal native Flutter Android APK (`0.120.00-beta`, `versionCode 1200`) |
| `SHA256SUMS.txt` | All Platforms | Authoritative SHA-256 cryptographic digests for release validation |
| `RELEASE_MANIFEST.json` | All Platforms | Machine-readable release metadata, file sizes, and SHA-256 asset manifest |
| `PATCH_NOTES.md` | All Platforms | Detailed changelog and release notes for `v0.120.0` (`Beta 0.120.00`) |
