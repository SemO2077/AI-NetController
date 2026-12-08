# System Architecture

AI NetController connects three runtime tiers over local-area networks using three focused languages: **Dart** (`ainet_core`, `ainet_host` Host Daemon, `ainet_cli`, Flutter Desktop UI & Mobile Companion), **C++20** (`ainet_native.dll` Windows OS/GPU engine & `launcher_shim` A/B updater), and **TypeScript** (slim React 19 static Web Console SPA) plus minimal **Kotlin** (`MainActivity.kt` Android Keystore & platform bridge).

```text
  Android Companion (apps/mobile/)           Slim Web Console SPA (apps/web/dist/)
  - Flutter / Dart, Riverpod, Hive           - React 19 + TypeScript + Tailwind v4
  - Keystore AES-GCM secret vault            - Pre-compressed .br/.gz static assets
  - X25519 + ChaCha20-Poly1305 client        - Binary DataView framer & WoL UI
                  \                                       /
                   \    mDNS (_cst-agent._tcp.local)     /  HTTP /api/* + Static SPA (:3000)
                    \   ws:// or wss:// (port 8765)     /   served by ainet_host (127.0.0.1)
                     v                                 v
                  +-------------------------------------------+
                  | Unified Host Daemon (apps/host/daemon/)   |
                  | - Dart AOT executable (ainet_host.exe)    |
                  | - CommandAstFirewall + HITL approval      |
                  | - WS/WSS :8765 + HTTP Control API :3000   |
                  | - AI Hub, WoL Scheduler & A/B SelfUpdater |
                  +-------------------------------------------+
                     | FFI (dart:ffi)               ^ HTTP (:3000)
                     v                              |
        +-------------------------------+   +------------------------------+
        | native/win/ainet_native.dll   |   | apps/host/desktop_ui/        |
        | - DXGI capture & MF H.264/HEVC|   | - Flutter Windows Control UI |
        | - SendInput, Clipboard, Tray  |   | - Telemetry, QR Pairing, HITL|
        | - DPAPI, Job Object, MOTW     |   +------------------------------+
        +-------------------------------+
```

## 1. Shared Core (`packages/ainet_core/`)

Single authoritative pure-Dart library shared by `apps/host/daemon`, `packages/ainet_cli`, and `apps/mobile`:

| Module | Responsibility |
| :--- | :--- |
| `crypto` | X25519 key agreement, HKDF-SHA256, pure-Dart ChaCha20-Poly1305 AEAD, Ed25519 signature verification, RFC 6479 128-bit sliding-window anti-replay, constant-time byte comparisons |
| `protocol` | Binary Wire Protocol v2/v3 (`0xC5 0x71`, opcodes `0x01`–`0xEE`), 18B `FrameEnvelope`, 12B `DirtyRectTile`, `PacketReassembler`, `OP_FRAME_ACK` v2 (`!IIHH`) |
| `security` | `CommandAstFirewall` (Unicode NFKC normalization, caret/quote/escape de-obfuscation, LOLBin/cradle filtering, three-tier risk classification: `SAFE`, `REQUIRES_BIOMETRIC`, `BLOCKED`) |
| `ai` | `HostMemoryStore` (per-PC persistent defaults & facts), `AiProviderClient` (Gemini, OpenAI, Anthropic, OpenRouter, Groq, HuggingFace, DeepSeek, Ollama, LM Studio, llama.cpp), `AppCandidate` |
| `wol` | IEEE 802.3 102B/108B Wake-on-LAN magic packet broadcaster (`WolBroadcaster`) & persistent weekday cron scheduler (`WolScheduleEngine`) |
| `updater` | `HostConfigStore` (Schema v2 migration, `_extra` key preservation, `.bak` snapshots), `MultiMirrorReleaseFetcher` (GitHub/GitLab), canonical manifest JSON & Ed25519 `.sig` verification |

## 2. Unified Host Daemon & Native Layer (`apps/host/daemon/`, `native/win/`)

| Component | Responsibility |
| :--- | :--- |
| `apps/host/daemon` (`ainet_host.exe`) | Single Dart AOT executable hosting `HostWsServer` (`:8765`, `ws://`/`wss://`, mDNS `_cst-agent._tcp.local`, UDP `8766` discovery, `OP_HELLO` v3, `OP_LLM_STREAM` NDJSON/SSE, `OP_AI_CONTROL`, `OP_UPDATE_TRIGGER`, chrooted `HostFileWriter`, `StreamAbrManager`) and `HttpControlServer` (`127.0.0.1:3000`, `/api/*` REST API, `RemoteAgentRpc` LAN relay, `ReleaseCatalogService` ETag/TTL cache, pre-compressed `.br`/`.gz` static SPA server) |
| `native/win/ainet_native` (`ainet_native.dll`) | C++20 native Windows DLL loaded via `dart:ffi` providing DXGI Desktop Duplication, WIC/Media Foundation H.264/HEVC encoding, Win32 `SendInput`, echo-free clipboard watch, Windows Job Object (`256 MB` / `KILL_ON_JOB_CLOSE`) sandboxed process execution, DPAPI sealing (`dpapi_v1:`), Mark-of-the-Web ADS tagging, system tray icon, `LockWorkStation`, and OS CPU/RAM/Disk metrics (with `FakeNativeApi` headless/CI fallback) |
| `native/win/launcher_shim` (`AI_NetController.exe`) | C++20 A/B self-updating Windows launcher managing `current`/`next`/`previous` release slots, `--health-file` verification, exit code `42` update restart, and automatic rollback |
| `apps/host/desktop_ui` | Lightweight Flutter Windows Desktop Control Center polling `ainet_host` over `127.0.0.1:3000` for live telemetry, pure-Dart ISO/IEC 18004 QR pairing card, PIN rotation, and high-contrast HITL approval modal |

## 3. Mobile Companion (`apps/mobile/`)

| Module Group | Responsibility |
| :--- | :--- |
| `lib/security/` | `SecureSecretStore` (Android Keystore hardware AES-GCM via `MainActivity.kt` `MethodChannel`), `CryptoEngine`, `CryptoChannel`, `BiometricSecurityGate`, `NetworkValidators` |
| `lib/protocol/` | `BinaryProtocol` (`0xC5 0x71`, opcodes `0x01`–`0xEE`), synchronous `NetworkFramer` broadcast, bounded `PacketReassembler` |
| `lib/services/` | `HostConnectionClient` (`wss://` cert pinning, `INIT_ECDH_VAULT_M`, `PAIR_INIT`/`PAIR_FINISH`, `OP_HELLO` v3), `AiCompanionController` & `AiProviderClient`, `AppPreferencesNotifier` (Hive-backed preferences), `ZeroGcVideoPipeline`, `FrameDecryptIsolate`, `FileTransferEngine`, `ThermalGovernor`, `OsIntegrationsManager` |
| `lib/theme/` & `lib/ui/` | Dynamic `CyberPalette` theming (`fluid_theme.dart`), responsive compact/medium/expanded scaffolds (`adaptive_layout_builder.dart`), hardware-accelerated stream viewer with coalesced `OP_INPUT`, PiP viewer, `AiCompanionTab`, onboarding sheet |

## 4. Slim Web Console SPA (`apps/web/`)

- **Static SPA (`apps/web/src/`, `apps/web/dist/`)**: Pure React 19 + TypeScript + Tailwind v4 + Zustand client bundle compiled by Vite with pre-compressed `.br` and `.gz` sidecar files. Contains zero Node runtime dependencies (`express`, `dotenv`, `@google/genai` removed) and communicates directly with `ainet_host` over `/api/*` (`127.0.0.1:3000`) and WebSocket (`ws://`/`wss://` `:8765`, using `WebCryptoVault` 26-bit limb ChaCha20-Poly1305 AEAD, `OffscreenCanvas`, and `WebCodecs VideoDecoder`).

## 5. Typed Build, Signing & Release CLI (`packages/ainet_cli/`)

- **`ainet` (`packages/ainet_cli/bin/ainet.dart`)**: Single cross-platform Dart CLI providing `sync-version`, `manifest` (canonical JSON + pure-Dart Ed25519 `.sig`), `sign` (Ed25519, PKCS#12 keystore setup, Windows Authenticode `signtool.exe` + Defender scan), `verify`, `build` (`--host-native`, `--host`, `--desktop-ui`, `--android`, `--web`, `--all`), `publish` (streaming HTTP uploads to GitHub Releases & GitLab Generic Packages/Releases), `benchmark` (binary sizes, cold start, RSS, LOC census, `ainet_core` microbenchmarks), and `test` (repository suite runner).
