# Setup Guide

This guide covers configuring and running **AI NetController** (`v0.130.0` / Beta `0.130.00`) on Windows, Linux/macOS, and Android.

## 1. System Requirements

| Component | Minimum Version | Recommended | Notes |
| :--- | :--- | :--- | :--- |
| **Dart SDK** | v3.5.0+ | Latest stable | Host Daemon (`apps/host/daemon`), Core (`packages/ainet_core`), and CLI (`packages/ainet_cli`) |
| **Flutter** | v3.29+ | Latest stable | Desktop Control Center (`apps/host/desktop_ui`) and Mobile Companion (`apps/mobile`) |
| **Node.js** | v22.0.0+ | v22.x or v24.x LTS | Build/test tooling for the slim Web Console SPA (`apps/web`) |
| **Operating System** | Windows 10/11 x64 | Windows 11 x64 | Linux/macOS supported in headless mode; Windows required for `ainet_native.dll` DXGI/Job Object/DPAPI |
| **Android** | Android 7.0 (API 24) | Android 12–16 | Mobile companion runtime (`targetSdk 36`) |
| **Ollama** | Optional | v0.3.0+ | Local LLM diagnostics (`http://127.0.0.1:11434`) |

## 2. Clone & Resolve Dependencies

```bash
git clone https://github.com/SemO2077/AI-NetController.git
# or: git clone https://gitlab.com/ryu-group7483245/ai-netcontroller.git
cd AI-NetController

dart pub get --directory=packages/ainet_core
dart pub get --directory=packages/ainet_cli
dart pub get --directory=apps/host/daemon
npm install
npm run build
```

### Environment Configuration

Copy `.env.example` to `.env` if customizing ports or secrets:

```ini
# HTTP port for the Host Daemon control API and embedded Web Console SPA (binds 127.0.0.1 by default)
HTTP_PORT=3000

# Optional pre-shared secret; a CSPRNG pairing_token is generated in config.json when omitted
AI_AGENT_SECRET=your_secure_random_token_here

# Optional cloud diagnostics API key (can also be saved via Settings UI with DPAPI sealing)
GEMINI_API_KEY=your_gemini_api_key_here

# Optional local Ollama host
OLLAMA_HOST=http://127.0.0.1:11434
```

## 3. Running the Host Daemon & Web Console

`ainet_host` serves BOTH the encrypted WebSocket Host Agent (`:8765`) AND the HTTP Control API + pre-compressed Web Console SPA (`127.0.0.1:3000`):

```bash
# Optional: build Windows C++20 native DLL & launcher shim first
dart run packages/ainet_cli/bin/ainet.dart build --host-native

# Start the Host Daemon
dart run apps/host/daemon/bin/ainet_host.dart
```

Useful daemon flags:

```bash
dart run apps/host/daemon/bin/ainet_host.dart --headless       # Run without native DLL/tray (CI/Linux mode)
dart run apps/host/daemon/bin/ainet_host.dart --no-tray        # Disable system tray icon
dart run apps/host/daemon/bin/ainet_host.dart --ws-port 8765   # Override WebSocket port
dart run apps/host/daemon/bin/ainet_host.dart --http-port 3000 # Override HTTP / Web SPA port
dart run apps/host/daemon/bin/ainet_host.dart --allow-lan-web  # Expose HTTP control & SPA on LAN (0.0.0.0)
```

Once started, open `http://127.0.0.1:3000` in your browser or launch the Flutter Desktop Control Center:

```bash
cd apps/host/desktop_ui
flutter pub get
flutter run -d windows
```

Configuration is persisted to `%LOCALAPPDATA%\AI NetController\config.json` (Windows) or `~/.ai_netcontroller/config.json` (Linux/macOS), with secrets DPAPI-sealed (`dpapi_v1:`) on Windows when `ainet_native.dll` is loaded.

## 4. Client Pairing

1. Open the Desktop Control Center (`apps/host/desktop_ui`) or the Web Console (`http://127.0.0.1:3000`).
2. View the host 6-digit PIN (`15m` TTL), `ainet://pair` link, and QR code.
3. On Android or the Web Console, enter the host IP (`<host-ip>:8765`) + PIN, scan the QR code, or paste the `ainet://pair` link.

## 5. Android Companion App

1. Download `AI_NetController_v0.130.0_arm64-v8a.apk` (or build locally via `dart run packages/ainet_cli/bin/ainet.dart build --android --fast --install`).
2. Install via ADB (`adb install -r AI_NetController_v0.130.0_arm64-v8a.apk`) or directly on device.
3. Connect the phone to the same LAN subnet, tap **Scan Wi-Fi**, and open the **AI Companion** tab to configure an API key or detect local Ollama / LM Studio models.

## 6. Running All Verification Suites

```bash
dart run packages/ainet_cli/bin/ainet.dart sync-version --check
dart run packages/ainet_cli/bin/ainet.dart test
```
