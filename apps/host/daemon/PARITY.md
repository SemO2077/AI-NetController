# AI NetController Unified Host Daemon (`ainet_host`) — Parity Checklist

Honest parity matrix comparing `apps/host/daemon` (`ainet_host.exe`, Dart AOT + `ainet_native.dll` via `dart:ffi`) against the legacy Python Host Agent (`agent/agent.py`, `daemon_config.py`, `host_file_writer.py`, `self_updater.py`, `stream_abr.py`, `tls_manager.py`) and Node Control Server (`apps/web/server.ts`, `agentRpc.ts`, `aiCompanionService.ts`, `releaseUpdater.ts`), plus the Desktop UI HITL contract (board #43 / #44).

---

## 1. HTTP Control API & Static Server (`127.0.0.1:3000`)

| Route | Status | Test Coverage | Notes |
|---|---|---|---|
| `GET /api/auth/session` | Implemented | `loopback_integration_test.dart` | Direct loopback auto-session + cookie issuance; honors `allowLanWeb`. |
| `POST /api/auth/session` | Implemented | `http_api_parity_test.dart` | Verifies pairing token or 6-digit PIN (with TTL + 5-failure lockout). |
| `POST /api/auth/logout` | Implemented | `http_api_parity_test.dart` | Clears `ainet_session` cookie & invalidates server session. |
| `GET /api/health` | Implemented | `loopback_integration_test.dart` | Public non-secret health payload with live `daemonOnline` and models list. |
| `GET /api/daemon/state` | Implemented (Partial metrics) | `loopback_integration_test.dart` | **Real** live `captureFps`, `uptime`, `agentUptimeSec`, `connectedClientsCount`, `connectedClients`, `pinIssuedAt`, `pinTtlSeconds`, `updateState`, `tlsFingerprint`, `logs`. **Honest gap:** system-wide `cpuPercent`/`ramTotalGb`/`diskPercent` currently report `0.0` (process RSS is reported in `ramUsedGb`) because `ainet_native.h` ABI v1 does not export Win32 `GlobalMemoryStatusEx` / `GetSystemTimes` / `GetDiskFreeSpaceExW` counters yet. |
| `POST /api/daemon/action` | Implemented | `loopback_integration_test.dart`, `http_api_parity_test.dart` | All 29 actions (`toggle_*`, `apply_security_profile` never disabling HMAC/AEAD, `rotate_pin`, `rotate_token`, `set_target_fps`, `update_port`, `blacklist_client`, `unban_device`, `clear_blacklist`, `disconnect_client`, `toggle_client_trust`, `toggle_client_input`, `complete_setup`, `run_diagnostics`, `panic_disconnect`, `clear_logs`). `toggle_autostart` calls `ainet_register_install` when DLL is loaded. |
| `GET /api/hitl/pending` | Implemented | `loopback_integration_test.dart` | Desktop UI contract (#43/#44): returns `{success:true, pending:[{approvalId, command, reason, createdAt, expiresAt}]}`. |
| `POST /api/hitl/resolve` | Implemented | `loopback_integration_test.dart`, `http_api_parity_test.dart` | Desktop UI contract (#43/#44): resolves local HITL prompt (`200 {success:true}`, `404` if unknown/expired). |
| `GET /api/logs` | Implemented | `loopback_integration_test.dart` | Returns ring-buffered daemon & security event logs (also embedded in `daemon.logs`). |
| `GET /api/setup/info` | Implemented | `loopback_integration_test.dart` | Returns `ainetPairUri`, `pairingPin`, `wsUri`, `webPairUrl`, `mobilePairUrl`, release artifact URLs. |
| `GET /api/setup/windows-launcher` | Implemented | `http_api_parity_test.dart` | Generates downloadable `.bat` launcher targeting `ainet_host.exe`. |
| `GET /api/settings` | Implemented | `http_api_parity_test.dart` | Reads persisted `ui_settings.json` synced with `config.json`. |
| `POST /api/settings` | Implemented | `http_api_parity_test.dart` | Atomically persists `ui_settings.json` + updates `mdns_enabled` / `require_hitl_approval`. |
| `GET /api/releases` | Implemented | `http_api_parity_test.dart` | Reads & Ed25519-verifies local `RELEASE_MANIFEST.json` + `PATCH_NOTES.md`. |
| `GET /api/releases/latest` | Implemented (Local) | `http_api_parity_test.dart` | Serves locally verified manifest; remote GitHub/GitLab API ETag merging from `releaseUpdater.ts` is not replicated here (manifest fetch happens on `update/execute` or `OP_UPDATE_TRIGGER`). |
| `POST /api/releases/rebuild` | Not Done (Intentional 501) | `http_api_parity_test.dart` | Returns HTTP `501`: release building belongs to `packages/ainet_cli`, never inside the host daemon. |
| `GET /releases/:version/:filename` | Implemented | Unit/route verified | Serves local release files with `Content-Disposition: attachment` or redirects to official GitHub/GitLab mirror. |
| `GET /api/source-files` | Implemented (Subset) | `http_api_parity_test.dart` | Exports curated docs (`docs/ARCHITECTURE.md`, `docs/PROTOCOL.md`, `apps/host/daemon/PARITY.md`). |
| `GET /api/update/status` | Implemented | `loopback_integration_test.dart` | Returns A/B shim update state + component inventory. |
| `POST /api/update/check` | Implemented | `http_api_parity_test.dart` | Re-evaluates manifest inventory + runtime metadata. |
| `POST /api/update/execute` | Implemented (Local host) | `http_api_parity_test.dart` | Verifies Ed25519 + SHA-256 via `ainet_core`, stages `versions/<ver>/payload.json` + `pending.json`, exits with code `42`. **Honest gap:** remote LAN peer update dispatch & Ollama `api/pull` model pulls are not yet wired on this route (local self-update is wired). |
| `POST /api/update/ai-analyze` | Implemented | Not covered by mock test | Wired via `AiHubService` + `AiProviderClient`; requires configured provider key or local Ollama. |
| `POST /api/wol` | Implemented | `http_api_parity_test.dart` | Uses `ainet_core` `WolBroadcaster` with private-subnet broadcast validation + SecureOn support. |
| `GET /api/wol/schedules` | Implemented | `loopback_integration_test.dart` | Uses `ainet_core` `WolScheduleEngine`. |
| `POST /api/wol/schedules` | Implemented | `loopback_integration_test.dart` | Persists validated schedules to `wol_schedules.json` + runs background scheduler tick. |
| `DELETE /api/wol/schedules/:id` | Implemented | `loopback_integration_test.dart` | Removes schedule by ID. |
| `POST /api/hosts/scan` | Implemented (UDP probe) | `http_api_parity_test.dart` | Returns localhost + LAN peers responding to UDP 8766 `CST_DISCOVER_V1` broadcast (does not run `arp -a` / full /24 TCP sweep). |
| `POST /api/command/execute` | Implemented (Local host) | `loopback_integration_test.dart` | Enforces `ainet_core` `CommandAstFirewall` + single-use confirmation token + sandboxed execution. **Honest gap:** executes on local host; relaying to a *remote* LAN `hostIp` over WS client RPC is not yet implemented. |
| `POST /api/pc-control/execute` | Implemented (Local host) | `loopback_integration_test.dart` | Dispatches mouse/keyboard/hotkey/media/shell/wol/screen_capture locally via `NativeApi`. |
| `GET /api/memory/:hostId` | Implemented | `loopback_integration_test.dart` | Uses `ainet_core` `HostMemoryStore`. |
| `POST /api/memory/:hostId` | Implemented | `loopback_integration_test.dart` | Persists `persistent`/`session` rules atomically. |
| `GET /api/ai/providers` | Implemented | `http_api_parity_test.dart` | Lists all 10 `kDefaultAiProviders` with `hasApiKey` status (never leaks keys). |
| `POST /api/ai/providers/:id` | Implemented | `http_api_parity_test.dart` | Validates URL via `ainet_core` SSRF guard & seals API keys with DPAPI when available. |
| `GET /api/ai/models` | Implemented | `http_api_parity_test.dart` | Built-in + persisted custom models. |
| `POST /api/ai/models` | Implemented | `http_api_parity_test.dart` | Saves validated custom model. |
| `DELETE /api/ai/models/:id` | Implemented | `http_api_parity_test.dart` | Deletes custom model. |
| `POST /api/ai/models/test` | Implemented | `http_api_parity_test.dart` | Tests model reachability via `AiProviderClient`. |
| `POST /api/ai/models/discover` | Implemented | `http_api_parity_test.dart` | Discovers local Ollama models via `AiProviderClient.discoverOllamaModels`. |
| `GET /api/ai/memory` | Implemented | `http_api_parity_test.dart` | Returns all per-host AI memory records. |
| `POST /api/ai/memory/:hostId/sync` | Implemented (Local) | `http_api_parity_test.dart` | Returns host memory + locally discovered installed apps. |
| `POST /api/ai/memory/:hostId/update` | Implemented | `http_api_parity_test.dart` | Supports `add_fact`, `remove_fact`, `set_default`, `clear_default`, and list replacement. |
| `GET/POST/DELETE /api/ai/groups` | Implemented | `http_api_parity_test.dart` | Persisted host groups CRUD. |
| `GET/POST/DELETE /api/ai/routines` | Implemented | `http_api_parity_test.dart` | Persisted AI routines CRUD. |
| `POST /api/ai/discover-apps` | Implemented (Local) | `http_api_parity_test.dart` | Discovers installed Windows apps + returns saved defaults. |
| `POST /api/ai/capture-screen` | Implemented (Local) | `http_api_parity_test.dart` | Captures JPEG snapshot via `NativeApi` / fallback. |
| `POST /api/ai/health-audit` | Implemented (Local) | `http_api_parity_test.dart` | Returns host health snapshot. |
| `POST /api/ai/clipboard-relay` | Implemented (Local) | `http_api_parity_test.dart` | Policy-gated host clipboard read/write. |
| `POST /api/ai/chat` | Implemented | `http_api_parity_test.dart` | Powered by `ainet_core` `AiCompanionOrchestrator` + tool execution. |
| `POST /api/ai/execute-plan` | Implemented | `http_api_parity_test.dart` | Executes confirmed tool action. |
| `POST /api/ai/resolve-choice` | Implemented | `http_api_parity_test.dart` | Remembers default app in `HostMemoryStore` & spawns detached process. |
| `POST /api/ai/wake-and-retry` | Implemented (WoL) | `http_api_parity_test.dart` | Dispatches WoL wake packets to target hosts; wait-online + retry loop not yet implemented. |
| `POST /api/chat` | Implemented | `http_api_parity_test.dart` | Legacy chat endpoint parsing `[ACTION:...]` tags via `ToolCallParser`. |
| Static SPA + `.br`/`.gz` + Host Guard | Implemented | `http_security_and_static_test.dart`, `loopback_integration_test.dart` | Serves `webDistDir` preferring `.br` > `.gz` > raw with `Vary: Accept-Encoding`, strict `Host` DNS-rebinding 403 shield, CSRF `Sec-Fetch-Site`, and 180 req/min rate limit. |

---

## 2. WebSocket / WSS Binary & JSON Protocol (`:8765`)

| Opcode / Feature | Status | Test Coverage | Notes |
|---|---|---|---|
| `PAIR_INIT` / `PAIR_FINISH` (`CST-PAIR-X25519-V1`) | Implemented | `loopback_integration_test.dart` | X25519 + HKDF + ChaCha20-Poly1305 PIN verification + lockout + `PAIR_RESULT` encrypted token delivery. |
| `OP_AUTH` (`0x06`) HMAC + X25519 Vault | Implemented | `loopback_integration_test.dart`, `http_api_parity_test.dart` | 16B nonce HMAC-SHA256 + `INIT_ECDH_VAULT` & mutual `INIT_ECDH_VAULT_M:` + anti-downgrade plaintext rejection. |
| Ordered `ClientSession` TX Queue | Implemented | `http_api_parity_test.dart` | Single FIFO queue per client; verified monotonic AEAD nonce seq under concurrent pings + live frames. |
| `OP_PING` (`0x01`) | Implemented | `loopback_integration_test.dart`, `http_api_parity_test.dart` | Encrypted echo `PONG`. |
| `OP_TELEMETRY` (`0x02`) | Implemented (Partial OS metrics) | Wired & analyzed | 2s periodic telemetry broadcast; see note above on system CPU/RAM/Disk counters. |
| `OP_FRAME` (`0x03`) H.264/HEVC Annex-B + Dirty-JPEG | Implemented | `http_api_parity_test.dart` | Uses `NativeApi.createCapture` (`encodeNext` / `dirtyJpeg`) + `ainet_core` `packFrameEnvelope`. **Honest gap:** dirty-rect multi-tile packing (`packDirtyRectTiles`) is currently sent as single coalesced JPEG frame (matches `ainet_capture_dirty_jpeg` single JPEG output). |
| `OP_SHELL` (`0x04`) + `OP_HITL` (`0x05`) | Implemented | `loopback_integration_test.dart`, `file_writer_and_abr_test.dart` | `CommandAstFirewall` + `NativeApi.execSandboxed` + privilege-separated host HITL secret (`hitlSecret` != `pairing_token`) + HTTP `/api/hitl/*` resolution. |
| `OP_CLIP` (`0x07`) | Implemented | `loopback_integration_test.dart` | Echo-free clipboard get/set (`ainet_clipboard_is_echo`) + 750 ms echo-free sequence polling while clients are authenticated. `FfiNativeApi.clipboardWatchStart` is bound, but bypassed at runtime because `ainet_clipboard_watch_start` in `native/win/ainet_native/src/win_os.cpp:758` holds `g_clipWatch.mu` across worker thread startup/join (deadlock). |
| `OP_INPUT` (`0x08`) | Implemented | `loopback_integration_test.dart` (via local input) | 6B binary rel/abs mouse + JSON mouse/keyboard/hotkey/touch/media -> `NativeApi.sendMouse`/`sendKey`/`sendTouch`; releases held buttons on disconnect. |
| `OP_AUDIO` (`0x09`) | Implemented | Wired & analyzed | 2B binary + JSON volume/media keys via `NativeApi.sendKey`. **Honest gap:** `lock_pc` action does not yet call Win32 `LockWorkStation` (not exported by `ainet_native.h` v1). |
| `OP_VIEWPORT_RESIZE` (`0x0A`) + ABR | Implemented | `file_writer_and_abr_test.dart`, `http_api_parity_test.dart` | 8B binary + JSON v2 capability negotiation, isolated snapshots, `StreamAbrManager`. |
| `OP_LLM_STREAM` (`0x0B`) | Implemented (Non-streaming JSON) | Wired & analyzed | Loopback-only Ollama/LM Studio query (`list_models`, `chat`, `generate`) with strict port allowlist (`11434, 1234, 8080, 8000`). **Honest gap:** collects full response (`stream: false`) rather than token-by-token SSE chunks. |
| `OP_FILE_TRANSFER` (`0x0C`) | Implemented | `file_writer_and_abr_test.dart`, `loopback_integration_test.dart` | Chrooted `Downloads`, filename sanitization, executable blocklist, SHA-256 verification, collision rename, MOTW ADS (`ZoneId=3`). |
| `OP_DISPLAY_ENUM` (`0x0D`) | Implemented | `loopback_integration_test.dart` | Monitor enumeration + monitor switching via `NativeApi.enumMonitors`. |
| `OP_FRAME_ACK` (`0x0E`) | Implemented | `file_writer_and_abr_test.dart` | 4B v1, 12B v2, and JSON ACK parsing driving `ClientCongestionController`. |
| `OP_AI_CONTROL` (`0x0F`) | Implemented | `loopback_integration_test.dart` | `discover_apps`, `launch_app`, `memory_get`, `memory_update`, `capture_snapshot`, `clipboard_read`, `clipboard_write`, `health_snapshot`. |
| `OP_HELLO` (`0x10`) | Implemented | `loopback_integration_test.dart` | Full schema #17 negotiation response. |
| `OP_UPDATE_TRIGGER` (`0x11`) | Implemented | `loopback_integration_test.dart` | Full schema #17 (`status`, `relay_manifest`, `check`, `apply` -> exit code `42`). |
| `OP_FRAME_SYNC` (`0xED`) | Implemented | Wired & analyzed | Forces immediate IDR keyframe resync. |
| TLS (`wss://`) Pure-Dart ECDSA P-256 | Implemented | `tls_manager_test.dart` | Pure-Dart secp256r1 keygen + ASN.1 X.509 v3 SAN cert + PKCS#8 key + `dart:io` `SecurityContext` + SHA-256 pin export (zero OpenSSL, zero Python). |
| UDP 8766 + mDNS `_cst-agent._tcp.local` | Implemented | `file_writer_and_abr_test.dart` | `CST_DISCOVER_V1` UDP responder + pure-Dart RFC 6762/6763 PTR/SRV/TXT/A mDNS responder + goodbye packet. |

---

## 3. Native FFI (`lib/src/ffi/`) & Self-Update / Config

- **All 35 C exports** in `native/win/ainet_native/include/ainet_native.h` are bound in `lib/src/ffi/ainet_native_bindings.dart` and wrapped in `FfiNativeApi` (`lib/src/ffi/ffi_native_api.dart`).
- **Native SIMD AEAD** (`NativeAeadBackend`) implements `ainet_core`'s `AeadBackend` and registers as default backend when `ainet_native.dll` loads; verified byte-identical to `PureDartChaCha20Poly1305Backend` in `ffi_native_test.dart`.
- **Headless / CI fallback:** cleanly degrades to `FakeNativeApi(headlessFallback: true)` when DLL/GPU/DXGI is absent.
- **Blocking FFI offloaded to worker isolates** (`Isolate.run`) for `encodeNext`, `dirtyJpeg`, `grabThumbnailBgra`, and `execSandboxed`; Win32 thread callbacks (`clipboardWatchStart`, `trayStart`) safely marshaled via `NativeCallable.listener`.
- **Config Schema v2 (`config.json`):** DPAPI `dpapi_v1:` sealed secrets compatible with `agent/daemon_config.py`, unknown-key preservation in `_extra`, `config.json.pre-<ver>.bak` backup on migration (`config_and_updater_test.dart`).
- **Self-Update A/B Shim Integration:** `--health-file`, Ed25519 + SHA-256 verification via `ainet_core`, ZipSlip-safe extraction, `versions/<ver>/payload.json` + `pending.json` + `update_state.json`, exit code `42` (`config_and_updater_test.dart`).

---

## 4. AOT Build & Runtime Measurements

- **Build command:** `cd apps/host/daemon; dart compile exe bin/ainet_host.dart -o ainet_host.exe`
- **AOT executable size:** `9,239,040` bytes (`8.81 MiB`), single self-contained x64 PE executable (no Python, no Node, no OpenSSL).
- **Cold start & idle RSS (measured on Windows 11 x64):**
  - Headless AOT (`ainet_host.exe --headless --no-tray --no-mdns --no-discovery --health-file <path>`): **`286 ms`** to `--health-file`, **`363 ms`** to `/api/health` HTTP `200`, idle RSS **`18.8 MiB`** WorkingSet.
  - Native DLL loaded (lazy GPU/encoder init, after removing eager startup `probeHwEncoder`): idle RSS **`20.06 MiB`** WorkingSet / **`11.51 MiB`** Private.
- **Native DLL end-to-end verification:** Built `ainet_native.dll` (vcvars64 + CMake + Ninja) and verified all 14 tests in `dart test` (including `ffi_native_test.dart` real-DLL SIMD AEAD, DPAPI roundtrip, `enumMonitors`, `probeHwEncoder`, `jobCreate`, `execSandboxed`, `writeMotwAds`) plus live daemon startup (`dart run bin/ainet_host.dart --dll ...\ainet_native.dll` -> `[ainet_host v0.130.0] ... native=ainet_native.dll v1`, `--health-file` written, `/api/health` + `/api/daemon/state` HTTP `200`).
- **Windows Smart App Control / WDAC note:** On hosts with Windows Application Control active, running a freshly compiled unsigned `ainet_host.exe` directly can be blocked by OS policy until signed with Authenticode (`ainet sign`). Compilation (`dart compile exe`) and signed `dart.exe run` both succeed cleanly.
