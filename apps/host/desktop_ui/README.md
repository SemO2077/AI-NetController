# AI NetController — Host Desktop UI (`ainet_host_ui`)

Lightweight, tray-free Flutter Windows control panel replacing the legacy Tkinter GUI (`agent/agent_gui.py`, `agent/cyber_ui_theme.py`).

## Architecture

- **Zero coupling to daemon internals**: communicates exclusively with the Host Daemon over its local HTTP control API (`http://127.0.0.1:3000/api/*`) via the abstract `DaemonApi` interface (`HttpDaemonApi` using `dart:io` `HttpClient`, plus `FakeDaemonApi` for widget tests).
- **Minimal dependencies**: zero third-party runtime packages beyond the Flutter SDK. Includes a pure-Dart ISO/IEC 18004 QR code encoder ported from `agent/cyber_ui_theme.py` (`lib/qr/qr_encoder.dart`).
- **Cyber-Glass visual language**: adapted from `apps/mobile/lib/theme/fluid_theme.dart` with Vibrant Dark, Obsidian OLED & Bright Daylight polarities, 10 accent presets, 6 curated atmospheres, and 6 backdrop engines without `BackdropFilter` over animated widgets.

## Control API Endpoints Used

- `GET /api/daemon/state` — live telemetry (`captureFps`, `connectedClientsCount`, `cpuPercent`, `ramPercent`, `ramUsedGb`/`ramTotalGb`, `uptime`, security flags, logs, `updateState`, optional `pinIssuedAt`/`pinTtlSeconds`)
- `POST /api/daemon/action` — security profiles (`apply_security_profile`), shield toggles (`toggle_*`), `rotate_pin`, `set_target_fps`, `update_port`, `toggle_pause`, `panic_disconnect`, `clear_logs`
- `GET /api/setup/info` — `ainet://pair?...` URI and active PIN
- `GET /api/hitl/pending` & `POST /api/hitl/resolve` — host-side HITL approval queue (404 handled gracefully on legacy servers)
- `GET /api/update/status`, `POST /api/update/check`, `POST /api/update/execute` — verified Ed25519 self-update status, progress, and rollback detection

## Commands

```powershell
cd apps\host\desktop_ui
flutter pub get --offline
flutter analyze --no-pub
flutter test --no-pub
flutter build windows --debug --no-pub
```

Pass `--api-url=http://127.0.0.1:3000` (or edit in **Settings**) to target a custom control API endpoint.
