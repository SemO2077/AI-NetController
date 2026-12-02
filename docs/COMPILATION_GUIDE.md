# Compilation & Release Packaging Guide

Instructions for building the **AI NetController** (`v0.110.0` / Beta `0.110.00`) web bundle, Windows Host Agent binaries, and Android APKs from source using the unified pure-Python toolchain (`scripts/ainet.py` and `agent/packaging.py`).

## 1. Web Production Bundle (`apps/web/`)

Prerequisites: Node.js `>= 22.0`, npm `>= 10.0`.

```bash
npm install
npm run lint
npm test
npm run build
```

Compiled static files are emitted to `apps/web/dist/` and served automatically by `npm start`.

## 2. Windows Host Agent (`agent/`)

Prerequisites: Windows 10/11 x64, Python 3.11+, Visual C++ Redistributable.

### Automated EXE, Signing & MSIX Builders

```bash
# Instant Windows EXE & Portable ZIP builder
python scripts/ainet.py build --exe
# or via npm (forwards flags cleanly after `--`)
npm run build:exe
npm run build:exe -- --fast --onedir-only

# Direct pure-Python signing & MSIX packaging (agent/packaging.py)
python scripts/ainet.py sign agent/dist/AI_NetController_HostAgent
python scripts/ainet.py msix
```

This packages the agent via PyInstaller (`agent/build_agent.spec`, warm incremental cache by default, `--onedir` + standalone EXE, `upx=False`, PerMonitorV2 manifest, 3D Cyber-Glass icons, and incremental Authenticode signing via `agent/packaging.py`), outputs `AI_NetController_HostAgent_v0.110.0_win64.exe` and `AI_NetController_HostAgent_v0.110.0_win64_portable.zip` to `public/releases/v0.110.0/`, and updates `SHA256SUMS.txt` and `RELEASE_MANIFEST.json`. Pass `--onedir-only` or `--fast` for rapid local dev iteration, or `--clean` to rebuild from a cold PyInstaller cache.

## 3. Android Companion Application (`apps/mobile/`)

### Native Flutter APK Builder

Prerequisites: Flutter 3.29+ (`Dart 3.7+`), JDK 17+ (auto-detected from `JAVA_HOME`, Temurin 17/21, or Android Studio JBR), and Android SDK (`%LOCALAPPDATA%\Android\Sdk` / `ANDROID_HOME`).

```bash
# Full Split-ABI + Universal Release APK build (warm Gradle cache)
python scripts/ainet.py build --apk
# or via npm
npm run build:apk

# Fast arm64-v8a-only build (+ optional automatic ADB install to connected phone)
python scripts/ainet.py build --apk --fast --install
npm run build:apk -- --fast --install
```

Generated APKs are placed under `apps/mobile/build/app/outputs/flutter-apk/` and staged to `public/releases/v0.110.0/AI_NetController_v0.110.0_arm64-v8a.apk` and `public/releases/v0.110.0/AI_NetController_v0.110.0.apk` with updated `SHA256SUMS.txt` and `RELEASE_MANIFEST.json`.

## 4. Unified Daemon Launcher & Live E2E Test Orchestrator

To provision configuration, TLS certificates, Private LAN firewall rules (TCP `8765`, UDP `8766` `CST_DISCOVER_V1` LAN discovery, TCP `3000`, UDP `9` WoL), ADB reverse bridges, run automated tests, launch the Host Agent Daemon, and verify live WebSocket AEAD + UDP discovery readiness:

```bash
# Launch daemon + test suite + live E2E probe + Web Console
python scripts/ainet.py test
npm run launch:test

# Headless non-interactive self-test & live daemon verification (CI / smoke test)
python scripts/ainet.py verify
npm run verify:daemon
```

## 5. Checksum Verification

Verify release artifact integrity against `public/releases/v0.110.0/SHA256SUMS.txt`:

```powershell
Get-FileHash public\releases\v0.110.0\* -Algorithm SHA256
```

```bash
sha256sum -c public/releases/v0.110.0/SHA256SUMS.txt
```

## 6. Publishing Releases (GitHub & GitLab)

Publish SHA-256 verified release artifacts and checksums from `public/releases/<tag>/` to both mirrors using the unified CLI:

```bash
# Preview release artifacts, checksums, and metadata without uploading
python scripts/ainet.py publish --platform all --dry-run

# Publish to both GitHub Releases and GitLab Releases + Generic Packages
python scripts/ainet.py publish --platform all --tag v0.110.0
```

You can also target a single mirror directly:

```bash
python scripts/publish_github_release.py --tag v0.110.0
python scripts/publish_gitlab_release.py --tag v0.110.0
```
