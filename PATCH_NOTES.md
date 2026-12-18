# AI NetController Beta 0.140.00 (`v0.140.0`) — Patch Notes

**AI NetController Beta 0.140.00 (`v0.140.0`)** delivers a comprehensive **backend performance, stability, and security overhaul** paired with a **bold Neon Cyber-Glass visual, gesture, ergonomics, and theme-customization upgrade** across the Web Console, Android Companion, and Windows Desktop Control Center — plus hardened CI/CD and release automation.

---

## What's New & Changed in Update `0.140.00` (`v0.140.0`)

### 1. Backend Optimization, Stability & Security Overhaul
- **C++20 Native Engine (`native/win/ainet_native/` & `launcher_shim/`)**:
  - Improved DXGI Desktop Duplication, D3D11/VideoProcessor NV12 conversion, and Media Foundation hardware encoder pipelines with graceful fallback in headless sessions.
  - Hardened `ainet_get_system_metrics` cached sampling window, echo-free clipboard watcher start/stop lifecycle, and sandboxed process execution limits.
- **Pure-Dart Core & Host Daemon (`packages/ainet_core/` & `apps/host/daemon/`)**:
  - Optimized hot-path binary framing, AEAD session handling, and Command AST Firewall validation.
  - Hardened `DaemonConfigManager` (immutable `currentView`, hot flag cache, blacklist helpers), `AiHubService` (blocks unreadable `dpapi_v1:` ciphertext fallback), `StaticFileServer` (canonical cache keys + `ETag` / `304 Not Modified`), `SelfUpdater` (`safeExtractZip` symlink and entry-count bomb protection), out-of-order SHA-256 verified file transfers, and `/api/ai/resolve-choice` + HITL `confirmationId` enforcement.

### 2. Bold Neon Cyber-Glass, Gestures & Deep Customization
- **Cross-Platform Cyber-Glass & Live Atmospheres (`apps/web/`, `apps/mobile/`, `apps/host/desktop_ui/`)**:
  - Added specular refraction rims, tunable glass blur/opacity/radius/card density, **Obsidian / Daylight / OLED Void** surface polarities, **8 bold neon accent palettes** + custom hex accent support, animated **Aurora / Cyber Grid / Starfield** background atmospheres, and cross-device **`AINET1:` shareable theme preset codes**.
- **Ergonomics, Gestures & Shortcuts**:
  - Added floating draggable pill navigation on Web, thumb-zone action capsules + single-tap/double-tap/pinch/long-press gestures on Mobile Companion (zero double-tap arena delay on quick actions), and `Ctrl+1..5` keyboard tab switching on the Windows Desktop Control Center.

### 3. GitHub CI/CD, Dependabot & Release Hardening
- Removed the obsolete `/agent` `pip` Dependabot target after Python removal.
- Made `test_ainet_native` resilient on headless Azure `windows-latest` runners (H.264/HEVC probe fallback, Session 0 `SendInput`, CI timing & timeout margins).
- Updated `.github/workflows/release.yml` to verify committed Ed25519 manifests cleanly on offline-signed tagged releases and stage both Host Agent and Launcher executables.

---

## Release Deliverables (`v0.140.0` / `0.140.00`)

| File | Target Platform | Description |
| :--- | :--- | :--- |
| `AI_NetController_HostAgent_v0.140.0_win64.exe` | Windows 10/11 x64 | Signed Dart AOT Host Daemon & Embedded Control Server (`ainet_host.exe`) |
| `AI_NetController_Launcher_v0.140.0_win64.exe` | Windows 10/11 x64 | Signed C++20 Atomic A/B Self-Updater Launcher Shim (`AI_NetController.exe`) |
| `AI_NetController_HostAgent_v0.140.0_win64_portable.zip` | Windows x64 | Portable bundle with Host Daemon, `ainet_native.dll`, A/B Launcher, and pre-compressed Web SPA |
| `AI_NetController_v0.140.0_arm64-v8a.apk` | Android 7.0–16 (`arm64-v8a`) | Persistent RSA-4096 v2+v3 release-signed 64-bit Flutter APK (`0.140.00-beta`, `versionCode 140000`) |
| `AI_NetController_v0.140.0.apk` | Android Universal (`arm64-v8a`, `armeabi-v7a`, `x86_64`) | Persistent RSA-4096 v2+v3 release-signed universal Flutter APK (`0.140.00-beta`, `versionCode 140000`) |
| `SHA256SUMS.txt` | All Platforms | Authoritative SHA-256 digests for all release binaries |
| `RELEASE_MANIFEST.json` | All Platforms | Schema-v2 machine-readable manifest with version compatibility, ABI metadata, and mirrors |
| `RELEASE_MANIFEST.json.sig` | All Platforms | Detached Ed25519 signature over canonical `RELEASE_MANIFEST.json` |
