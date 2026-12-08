# AI NetController

[![CI](https://github.com/SemO2077/AI-NetController/actions/workflows/ci.yml/badge.svg)](https://github.com/SemO2077/AI-NetController/actions/workflows/ci.yml)
[![GitLab Pipeline](https://gitlab.com/ryu-group7483245/ai-netcontroller/badges/main/pipeline.svg)](https://gitlab.com/ryu-group7483245/ai-netcontroller/-/pipelines)
[![Release v0.130.0](https://img.shields.io/badge/release-v0.130.0--beta-00f0ff)](https://github.com/SemO2077/AI-NetController/releases/tag/v0.130.0)
[![GitLab Release v0.130.0](https://img.shields.io/badge/gitlab_release-v0.130.0--beta-fc6d26)](https://gitlab.com/ryu-group7483245/ai-netcontroller/-/releases/v0.130.0)
[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

Low-latency workstation fleet manager, Wake-on-LAN orchestrator, **AI Companion**, and authenticated remote desktop controller built with a consolidated **Dart + C++20 + Flutter + Embedded Static Web** stack:

- **Shared Core (`packages/ainet_core/`)**: Pure-Dart cryptographic vault, binary wire protocol v2/v3, Command AST Firewall, AI memory, WoL scheduler, and Ed25519 manifest verification.
- **Host Daemon (`apps/host/daemon/`) + C++20 Native Engine (`native/win/`)**: Compiled Dart AOT host daemon (`ainet_host.exe`) paired with `ainet_native.dll` via `dart:ffi` (DXGI Desktop Duplication, hardware H.264/HEVC, Win32 SendInput, Job Object sandboxing, DPAPI) and the A/B self-updating launcher shim (`launcher_shim`). Also serves the HTTP Control API & pre-compressed Web SPA (`127.0.0.1:3000`).
- **Desktop Control Center (`apps/host/desktop_ui/`) & Mobile Companion (`apps/mobile/`)**: Flutter apps sharing the same Cyber Glass design language, QR pairing, live telemetry, and HITL approval workflows.
- **Slim Web Console SPA (`apps/web/`)**: Pre-compressed React 19 + TypeScript + Vite static bundle (`apps/web/dist/`, `.br` / `.gz` sidecars) served directly by `ainet_host`.
- **Unified Typed CLI (`packages/ainet_cli/`)**: Cross-platform Dart CLI (`ainet`) for version sync, building, signing, verification, benchmarking, test orchestration, and multi-mirror release publishing.

**Mirrors:** [GitHub (`SemO2077/AI-NetController`)](https://github.com/SemO2077/AI-NetController) | [GitLab (`ryu-group7483245/ai-netcontroller`)](https://gitlab.com/ryu-group7483245/ai-netcontroller)

## Start in 60 Seconds

1. **Start the Host Daemon & Desktop Control Center**: Download the release binary from [GitHub Releases](https://github.com/SemO2077/AI-NetController/releases/tag/v0.130.0) or run from source:
   ```bash
   dart run apps/host/daemon/bin/ainet_host.dart
   ```
   Open the Desktop Control Center (`apps/host/desktop_ui/`) or browse directly to `http://127.0.0.1:3000` (served by `ainet_host`).
2. **Connect your Android phone or Web browser**: Install `AI_NetController_v0.130.0_arm64-v8a.apk`, tap **Scan Wi-Fi**, or scan/paste your `ainet://pair` link & 6-digit PIN.
3. **Ask the AI Companion**: Open the **AI Companion** tab, add an API key (Gemini, OpenAI, Anthropic, etc. — DPAPI-sealed on Windows) or detect local **Ollama / LM Studio**, select **Single PC**, **Selected PCs**, **Group**, or **All PCs**, and dispatch natural-language diagnostics or zero-shell app launches.

## Capabilities

- **Framed Binary Wire Protocol (`0xC5 0x71`)**: 12-byte big-endian transport framing over WebSockets (`ws://` or `wss://`) handling desktop streaming, credit-based `OP_FRAME_ACK` (`0x0E`) backpressure, live hardware telemetry, virtual trackpad/keyboard input (`6B` binary `OP_INPUT`), clipboard sync, audio controls, multi-monitor selection, AI Companion RPC (`OP_AI_CONTROL`, `0x0F`), token-by-token `OP_LLM_STREAM` (`0x0B`), `OP_HELLO` v3 capability negotiation, `OP_UPDATE_TRIGGER`, and chunked SHA-256 verified file transfer. See [`docs/PROTOCOL.md`](docs/PROTOCOL.md).
- **Cryptographic Transport & Secret Storage**: Constant-time `HMAC-SHA256` challenge-response, X25519 + ChaCha20-Poly1305 encrypted PIN pairing (`PAIR_INIT`/`PAIR_FINISH`), mutual `CST_ECDH_V2` AEAD sessions with HKDF-SHA256 directional keys and RFC 6479 128-bit replay protection, Windows DPAPI secret sealing (`dpapi_v1:`), Android Keystore AES-GCM storage, pure-Dart ECDSA P-256 `wss://` TLS certificate generation & SHA-256 pinning, and Ed25519 release manifest verification.
- **Process Containment & HITL Gating**: Command AST normalization and obfuscation stripping (`CommandAstFirewall`), three-tier risk classification (`SAFE`, `REQUIRES_BIOMETRIC`, `BLOCKED`), Windows Job Object memory/lifetime limits (`ainet_native.dll`), and host-side operator confirmation (`OP_HITL` + `/api/hitl/pending`) before elevated command execution.
- **Adaptive Screen Capture & Embedded Web Console**: C++20 DXGI Desktop Duplication + WIC/Media Foundation H.264/HEVC encoding with dirty-rect delta tiles, `StreamAbrManager` pacing, and pre-compressed `.br`/`.gz` Web SPA serving directly from `HttpControlServer` (`127.0.0.1:3000`).

## Architecture

```text
+--------------------------+          ws:// or wss:// (port 8765)          +-----------------------------------+
| Mobile Companion         |  <==== 12-Byte Binary Protocol (0xC571) ====>  | Unified Host Daemon               |
| apps/mobile/ (Flutter)   |          X25519 + ChaCha20-Poly1305 AEAD      | apps/host/daemon/ (Dart AOT)      |
+--------------------------+                                               | + native/win/ainet_native.dll     |
                                                                           | - WS/WSS + mDNS + UDP 8766        |
+--------------------------+          HTTP REST / Static SPA (:3000)       | - AST Firewall + Windows Job Obj  |
| Web Console SPA          |  <=========================================>  | - DXGI / Dirty-Rect / H.264       |
| apps/web/dist/ (React)   |          Pre-compressed .br/.gz (127.0.0.1)   | - AI Hub, WoL Scheduler & Updater |
+--------------------------+                                               +-----------------------------------+
                                                                                             ^
+--------------------------+          Localhost HTTP / HITL API (:3000)                      |
| Desktop Control Center   |  <==============================================================+
| apps/host/desktop_ui/    |          Telemetry, QR Pairing, PIN Rotation, HITL Modal
+--------------------------+
```

For module responsibilities and security boundaries, see [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## Quick Start

### Unified Typed Dart CLI (`packages/ainet_cli/`)

All versioning, build, signing, verification, benchmarking, test orchestration, and release publishing tasks run through the typed Dart CLI (`ainet`, also exposed via `npm run` scripts):

```bash
# Check single-source version sync across VERSION.json and 5 target files
dart run packages/ainet_cli/bin/ainet.dart sync-version --check

# Run repository test suites (core, cli, host-daemon, host-ui, mobile, web, native)
dart run packages/ainet_cli/bin/ainet.dart test

# Build C++20 native DLL & launcher shim (Windows MSVC + CMake + Ninja)
dart run packages/ainet_cli/bin/ainet.dart build --host-native

# Build compiled Dart Host Daemon executable (ainet_host.exe)
dart run packages/ainet_cli/bin/ainet.dart build --host

# Build Native Flutter Android APKs (supports --fast, --install, --clean)
dart run packages/ainet_cli/bin/ainet.dart build --android --fast

# Build slim Web Console production bundle (.br / .gz sidecars)
npm run build
```

### 1. Host Daemon & Desktop UI (`apps/host/`)

Requires Dart SDK 3.5+ (and Visual Studio 2022+ C++20 / Windows SDK when building `native/win/` from source):

```bash
# Build native DLL (Windows)
dart run packages/ainet_cli/bin/ainet.dart build --host-native

# Run Host Daemon (serves WS :8765 and HTTP + Web SPA :3000)
cd apps/host/daemon
dart pub get
dart run bin/ainet_host.dart

# Run Flutter Desktop Control Center
cd apps/host/desktop_ui
flutter pub get
flutter run -d windows
```

Configuration is stored in `%LOCALAPPDATA%\AI NetController\config.json` (Windows) or `~/.ai_netcontroller/config.json` (POSIX), with secrets DPAPI-sealed on Windows.

### 2. Slim Web Console SPA (`apps/web/`)

Requires Node.js 22+ (build/test tooling only — production serving is handled directly by `ainet_host` on `:3000`):

```bash
npm install
npm run lint
npm test
npm run build
```

For live Vite HMR during frontend development:

```bash
npm run dev
```

### 3. Mobile Companion (`apps/mobile/`)

Requires Flutter 3.29+ / Dart 3.5+ and Android SDK / JDK 17+ to build from source:

```bash
cd apps/mobile
flutter pub get
flutter build apk --release --split-per-abi
```

## Verification & Test Suites

```bash
# Shared Core, Host Daemon & Unified CLI
cd packages/ainet_core && dart analyze && dart test
cd ../../apps/host/daemon && dart analyze && dart test
cd ../../../packages/ainet_cli && dart analyze && dart test && dart run bin/ainet.dart sync-version --check

# Flutter Desktop UI & Mobile Companion
cd ../../apps/host/desktop_ui && flutter analyze --no-pub && flutter test --no-pub
cd ../../apps/mobile && flutter analyze --no-pub && flutter test --no-pub

# Slim Web Console SPA
cd ../..
npm run lint && npm test && npm run build

# C++20 Native Targets (Windows, after CMake Release build)
ctest --test-dir native/win/ainet_native/build --output-on-failure
ctest --test-dir native/win/launcher_shim/build --output-on-failure
```

## Repository Structure

```text
AI-NetController/
├── packages/
│   ├── ainet_core/             # Pure-Dart shared crypto, protocol v2/v3, AST firewall, AI memory, WoL & updater
│   └── ainet_cli/              # Typed Dart CLI (`ainet`): sync-version, build, sign, verify, manifest, publish, benchmark, test
├── native/
│   └── win/
│       ├── ainet_native/       # C++20 Windows DLL (DXGI capture, WIC/MF H.264, SendInput, DPAPI, Job Object, tray, metrics)
│       └── launcher_shim/      # C++20 A/B self-updating Windows launcher (AI_NetController.exe, --health-file, exit 42)
├── apps/
│   ├── host/
│   │   ├── daemon/             # Dart AOT Host Daemon (`ainet_host.exe`): WS/WSS :8765, HTTP API + Static SPA :3000
│   │   └── desktop_ui/         # Flutter Windows Desktop Control Center (telemetry, QR pairing, PIN rotation, HITL)
│   ├── mobile/                 # Flutter Android companion app (Riverpod, Keystore AES-GCM, AEAD engine, MediaCodec)
│   └── web/                    # Slim React 19 + TypeScript + Vite SPA (pre-compressed .br/.gz dist/)
├── docs/
│   ├── PROTOCOL.md             # Binary wire protocol, opcodes, ECDH/AEAD & HITL specification
│   ├── ARCHITECTURE.md         # Cross-tier architecture & security model
│   ├── SETUP_GUIDE.md          # Installation, daemon configuration & pairing walkthrough
│   └── COMPILATION_GUIDE.md    # Building C++20 native DLL/shim, Dart Host Daemon, Flutter UI/APK, and Web SPA
├── public/releases/            # Release manifests, Ed25519 signatures, SHA256SUMS & patch notes (binaries ignored)
├── .github/                    # GitHub Actions CI/Release workflows, Dependabot & templates
├── .gitlab/                    # GitLab issue/MR templates
├── .gitlab-ci.yml              # GitLab CI/CD pipeline
├── VERSION.json                # Single-source release version, Android versionCode, protocol & Ed25519 pubkey
└── package.json                # Web SPA build/test/lint scripts & `ainet` CLI shortcuts
```

## Documentation

- [Protocol Specification](docs/PROTOCOL.md)
- [System Architecture](docs/ARCHITECTURE.md)
- [Setup & Pairing Guide](docs/SETUP_GUIDE.md)
- [Compilation & Release Packaging Guide](docs/COMPILATION_GUIDE.md)
- [Contributing Guide](CONTRIBUTING.md)
- [Patch Notes](PATCH_NOTES.md)

## License

Released under the [MIT License](LICENSE).
