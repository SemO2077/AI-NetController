# AI NetController Beta 0.145.00 (`v0.145.0`) — Streaming Hotfix & Neon Cyber-Glass Refresh

**AI NetController Beta 0.145.00 (`v0.145.0`)** is a hotfix release on top of `v0.140.0` that restores and hardens end-to-end desktop streaming across **Windows Host (`ainet_native.dll` + `ainet_host.exe`)**, **Android Companion**, **Web Console**, and **Windows Desktop Control Center**, alongside a refreshed **Neon Cyber-Glass** streaming UI.

---

## What's Fixed & Improved in Hotfix `0.145.00` (`v0.145.0`)

### 1. Native Windows Capture & Encode (`native/win/ainet_native/`, `launcher_shim/`)
- **Fixed WIC 24bpp JPEG Vertical Striping**: Converted `32bppBGRA` frames cleanly to packed WIC-negotiated `24bppBGR` with `IWICFormatConverter` fallback — natural colors, zero striping, and **4.1× smaller** dirty JPEGs (`297 KB → 71 KB`).
- **Decoupled DXGI/MFT & Async Stability**: Split DXGI duplication from MFT init so JPEG/thumbnails stay alive on encoder failure, added `reconfigure()` rollback, raised `kMaxAsyncInFlight = 4` with stream-change/watchdog handling, preserved idle-desktop keyframes, and fixed Annex-B parameter-set gating, HDR conversion, cursor clipping, and multi-tile dirty rects.

### 2. Core Protocol, Host Daemon & Portable Packaging (`packages/ainet_core/`, `apps/host/daemon/`, `packages/ainet_cli/`)
- **Eliminated `DuplicateOutput` Conflicts**: `captureSnapshotJpeg()` now coalesces concurrent requests and reuses the active `_captureSession` / cached full JPEG instead of opening a conflicting second `IDXGIOutputDuplication` (`hr=0x80070057`).
- **Dedicated MTA Capture Worker & Automatic Fallback**: Lazy encoder probing with `HEVC → H.264 → Dirty-JPEG` step-down, transient `DuplicateOutput` retry without disabling HW encoders, `320×180` even ABR minimum floor for H.264/HEVC (preventing Intel QSV `ProcessInput` errors), credit-window keyframe storm fix, and sliding-window `renderFps` client telemetry.
- **Portable Bundle Parity**: `ainet build` stages `ainet_native.dll`, `ainet_host_ui.exe` (+ runtime DLLs/`data/`), `AI_NetController.exe`, and `web/` cleanly into the portable ZIP.

### 3. Mobile Companion & Android Kotlin (`apps/mobile/`)
- **Fixed Fullscreen Black Screen (`0×0` `Stack` Collapse)**: Added explicit `width/height: double.infinity`, `StackFit.expand`, and outer `Positioned` around `_buildMidStreamBanner()` so live frames never collapse the viewport to `0×0`.
- **Stream Ownership, Deep Links & Stall Reliability**: Enforced fullscreen-over-inline ownership with `TickerMode` hidden-pane guards, added `onGenerateRoute`/`onUnknownRoute` for `ainet://pair?...` deep links, eliminated false stall banners on cached-frame hydration, exempted first frames/keyframes from the jitter gate, and wired `onFirstFrameRendered` platform push.
- **Hardware Decode & UI Refresh**: Keyframe-aware FIFO queue (depth 4), emulator `SurfaceTextureEntry` + real-device `SurfaceProducer` `mc.setOutputSurface()` rebind, live `Mbps` telemetry, non-blurred `StreamSettingsPopover`, pinnable Mini-Stats corner pill, and handedness-aware dock.
- **Verified Live**: Tested end-to-end on Android (`Medium_Phone` API 37, Impeller OpenGLES) against real Windows `ainet_host` — **1920×1080 HEVC HW (`42–44 FPS`)**, Stream Settings + Mini-Stats, natural-color JPEG (zero striping), and Auto HW resume → clean Fleet return (`0 FPS`, `0` `DuplicateOutput` errors).

### 4. Web Console & Host Desktop Control Center (`apps/web/`, `apps/host/desktop_ui/`)
- **Web Streaming Overhaul**: Modular `stream/` components, WebCodecs Frame #2 retention + manual retry, `OffscreenCanvas` reattach fixes, Theater + real Browser Fullscreen, zero `backdrop-blur-*` over live video, normalized `nx`/`ny` drag/wheel/right-click input, and direct keyboard capture (**60/60 FPS H.264 HW**, **59/60 FPS JPEG**).
- **Desktop Control Center**: New **Stream & Displays (`Ctrl+2`)** command tab with encoder health, monitor picker, FPS/codec policy, cursor/privacy curtain toggles, Force Keyframe, and real daemon schema wiring.

---

## Release Deliverables (`v0.145.0` / `0.145.00`)

| File | Target Platform | Description |
| :--- | :--- | :--- |
| `AI_NetController_HostAgent_v0.145.0_win64.exe` | Windows 10/11 x64 | Signed Dart AOT Host Daemon & Embedded Control Server (`ainet_host.exe`) |
| `AI_NetController_Launcher_v0.145.0_win64.exe` | Windows 10/11 x64 | Signed C++20 Atomic A/B Self-Updater Launcher Shim (`AI_NetController.exe`) |
| `AI_NetController_HostAgent_v0.145.0_win64_portable.zip` | Windows x64 | Portable bundle with signed Host Daemon, `ainet_native.dll`, Desktop UI, A/B Launcher, and Web SPA |
| `AI_NetController_v0.145.0_arm64-v8a.apk` | Android 7.0–16 (`arm64-v8a`) | Persistent RSA-4096 v2+v3 release-signed 64-bit Flutter APK (`0.145.00-beta`, `versionCode 145000`) |
| `AI_NetController_v0.145.0.apk` | Android Universal (`arm64-v8a`, `armeabi-v7a`, `x86_64`) | Persistent RSA-4096 v2+v3 release-signed universal Flutter APK (`0.145.00-beta`, `versionCode 145000`) |
| `SHA256SUMS.txt` | All Platforms | Authoritative SHA-256 digests for all release binaries |
| `RELEASE_MANIFEST.json` | All Platforms | Schema-v2 machine-readable manifest with version compatibility, ABI metadata, and mirrors |
| `RELEASE_MANIFEST.json.sig` | All Platforms | Detached Ed25519 signature over canonical `RELEASE_MANIFEST.json` |
