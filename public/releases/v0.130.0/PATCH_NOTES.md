# AI NetController Beta 0.130.00 (`v0.130.0`) — Patch Notes

**AI NetController Beta 0.130.00 (`v0.130.0`)** is a ground-up architecture consolidation, updatability, security, and performance overhaul — eliminating Python and Node.js server runtimes completely in favor of a unified **Dart + C++20 + Flutter** architecture with **Ed25519-signed atomic self-updates**, **persistent Android release signing**, **0-copy GPU video encoding**, **AVX2 ChaCha20-Poly1305 AEAD**, and an **ultra-lean pre-compressed static Web Console**.

---

## What's New & Changed in Update `0.130.00` (`v0.130.0`)

### 1. Seamless, Cryptographically Verified Updatability & Auto-Rollback
- **Single-Source Versioning & Schema-v2 Signed Manifests (`VERSION.json`, `RELEASE_MANIFEST.json`, `RELEASE_MANIFEST.json.sig`)**:
  - Unified all version metadata across Host, Launcher Shim, Android (`versionCode 130000`), Web SPA, and CLI via `VERSION.json` and `ainet sync-version --check`.
  - Signed canonical `RELEASE_MANIFEST.json` with an offline Ed25519 key (`RELEASE_MANIFEST.json.sig`), embedding only the public key across clients so tampered mirrors or unsigned binaries fail closed.
- **Windows Atomic A/B Self-Updater Launcher Shim (`native/win/launcher_shim/` -> `AI_NetController_Launcher_v0.130.0_win64.exe`)**:
  - Static C++20 shim (`274.5 KB`, `/MT` zero runtime deps) manages immutable `versions/<ver>/` directories, 15-second `--health-file` verification, exit-code-`42` seamless handoff, `N-1` pruning, and **automatic crash-loop / timeout rollback** to `previous.json`.
  - Preserves `config.json` schema v2 unknown keys under `_extra`, creates `.pre-<ver>.bak` backups before migrations, uses a static Windows AUMID (`AINetController.HostAgent.Daemon`), and enables `JOB_OBJECT_LIMIT_BREAKAWAY_OK`.
- **Android In-App Verified APK Updater (`ApkUpdaterBridge.kt`, `app_update_service.dart`, `hive_box_guard.dart`)**:
  - Switched release builds to a persistent RSA-4096 PKCS#12 keystore (APK Signature Scheme **v2 + v3**) verified identically across `arm64-v8a` and universal APKs, preventing `INSTALL_FAILED_UPDATE_INCOMPATIBLE`.
  - Added `REQUEST_INSTALL_PACKAGES`, `FileProvider`, native `PackageInstaller.Session` + SHA-256 verification, and `AppUpdateService` fetching Ed25519-verified manifests over GitHub, GitLab, or authenticated Host Agent WSS LAN relay.
  - Added `OP_HELLO (0x10)` and `OP_UPDATE_TRIGGER (0x11)` protocol negotiation and wired real Host Agent version/update status into both Desktop UI and Web Console (`SystemUpdateModal.tsx`).

> **One-Time Android Upgrade Note (`v0.120.0` -> `v0.130.0`):** Because `v0.120.0` APKs were signed with ephemeral debug keys, moving from `v0.120.0` onto the permanent `v0.130.0` release key requires a single clean reinstall (use **Export/Import Config Backup** first to keep saved hosts and settings). Every release from `v0.130.0` onward upgrades cleanly in-place.

### 2. Ground-Up Language Consolidation (`packages/ainet_core/`, `apps/host/`, `packages/ainet_cli/`)
- **Python & Node.js Server Eliminated (`-55,116` net LOC)**:
  - Unified binary Wire Protocol v2/v3, constant-time 16-limb `Int64List` X25519, HKDF-SHA256, ChaCha20-Poly1305, RFC 6479 replay guard, Ed25519 verification, Command AST Firewall, AI Companion orchestrator, WoL engine, and updater into **`packages/ainet_core/`**.
  - Replaced Python `agent/` + Node `server.ts` with a single **Dart AOT Host Daemon (`ainet_host.exe`, `9.06 MiB`, `~160 ms` cold start, `~21.6 MiB` idle RSS)** loading **`ainet_native.dll` (`322.0 KB` C++20)** via `dart:ffi`.
  - Replaced Tkinter with **Flutter Windows Desktop Control Panel (`apps/host/desktop_ui/`)** and replaced `scripts/*.py` with the typed **`ainet` Dart CLI (`packages/ainet_cli/`)**.

### 3. Critical Security, Pipeline & Stability Fixes
- **Command AST Firewall Hardening**: Fixed Windows `cmd.exe` single-quote redirection bypass (`echo pwn '>' ...`), expanded denylist (`copy`, `xcopy`, `robocopy`, `move`, `ren`, `mklink`, `setx`, `attrib`, `assoc`, `ftype`, `start`, `explorer`, `certreq`, `expand`, `subst`), separated privilege-isolated HITL approval from client pairing tokens, enforced mandatory AEAD/HMAC (`'balanced'` profile no longer downgrades), restricted Ollama loopback ports, and enforced strict `Host` header DNS-rebinding & TLS fingerprint pinning checks.
- **Encoder, Stream & Mobile Stability Fixes**: Fixed `VideoProcessorMFT` Frame #2 COM sample pointer wipe + 24-byte `PROPVARIANT`, async AEAD `tx_seq` wire-ordering race, H.264 P-frame drop IDR recovery, `ainet_clipboard_watch_start` worker join deadlock, `FrameDecryptIsolate` fallback deadlock, Android Keystore transient-error wipe bug, `VideoFrame.close()` WebCodecs async race, `host_memory.json` concurrent write race, and `ModalManager` unmount leaks.

### 4. Extreme Performance Engineering
- **Windows Host & Native C++20**: True 0-copy `DXGI 1.5 -> D3D11 VideoProcessor (BGRA->NV12 + GPU cursor) -> IMFDXGIDeviceManager -> NVENC/Intel QSV H.264 & HEVC` with 1-in-flight `MF_LOW_LATENCY`, persistent capture worker isolate + `TransferableTypedData`, and runtime-dispatched **4-block AVX2 + SSE2 ChaCha20 + 64-bit `_umul128` Poly1305 (`500+ MiB/s` C ABI / `484 MiB/s` Dart FFI on 200 KB frames)**.
- **Android Mobile Companion**: Split `MainActivity.kt` (`1,184 -> 113` LOC) into 4 focused bridges (`VideoCryptoBridge`, `VaultKeystoreBridge`, `ThermalDisplayBridge`, `ApkUpdaterBridge`); added **single-hop fused `decryptAndDecode`** (cached `Cipher`, zero-alloc Annex-B NAL scan, multi-instance async `MediaCodec.Callback` directly to `SurfaceProducer`); offloaded X25519 to `Isolate.run`, pooled 120 Hz touch buffers, isolated fleet card rebuilds with `.select()` + `RepaintBoundary`, wired `ThermalGovernor` → `CyberPalette`, and removed `BackdropFilter` blur over live video.
- **Ultra-Lean Web Console**: Removed `recharts`, `motion`, `d3`, `jszip`, `express`, `dotenv`, `@google/genai`, `feTurbulence` SVG backdrop filters, and 29 unused font subsets (`-55.3%` font bytes); isolated 1 Hz telemetry into Zustand leaf selectors; pre-compressed static `.br`/`.gz` bundle (**`124.7 KiB` Brotli / `148.6 KiB` Gzip eager JS+CSS**).

---

## Release Deliverables (`v0.130.0` / `0.130.00`)

| File | Target Platform | Description |
| :--- | :--- | :--- |
| `AI_NetController_HostAgent_v0.130.0_win64.exe` | Windows 10/11 x64 | Signed Dart AOT Host Daemon & Embedded Control Server (`ainet_host.exe`) |
| `AI_NetController_Launcher_v0.130.0_win64.exe` | Windows 10/11 x64 | Signed C++20 Atomic A/B Self-Updater Launcher Shim (`AI_NetController.exe`) |
| `AI_NetController_HostAgent_v0.130.0_win64_portable.zip` | Windows x64 | Portable bundle with Host Daemon, `ainet_native.dll` (0-copy GPU + AVX2), A/B Launcher, and pre-compressed Web SPA |
| `AI_NetController_v0.130.0_arm64-v8a.apk` | Android 7.0–16 (`arm64-v8a`) | Persistent RSA-4096 v2+v3 release-signed 64-bit Flutter APK (`0.130.00-beta`, `versionCode 130000`) |
| `AI_NetController_v0.130.0.apk` | Android Universal (`arm64-v8a`, `armeabi-v7a`, `x86_64`) | Persistent RSA-4096 v2+v3 release-signed universal Flutter APK (`0.130.00-beta`, `versionCode 130000`) |
| `SHA256SUMS.txt` | All Platforms | Authoritative SHA-256 digests for all release binaries |
| `RELEASE_MANIFEST.json` | All Platforms | Schema-v2 machine-readable manifest with version compatibility, ABI metadata, and mirrors |
| `RELEASE_MANIFEST.json.sig` | All Platforms | Detached Ed25519 signature over canonical `RELEASE_MANIFEST.json` |
