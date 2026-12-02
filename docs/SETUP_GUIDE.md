# Setup Guide

This guide covers configuring and running **AI NetController** (`v0.110.0` / Beta `0.110.00`) on Windows, Linux/macOS, and Android.

## 1. System Requirements

| Component | Minimum Version | Recommended | Notes |
| :--- | :--- | :--- | :--- |
| **Node.js** | v22.0.0+ | v22.x or v24.x LTS | Control server (`apps/web/server.ts`) and React dashboard |
| **Python** | v3.11+ | v3.12+ | Host Agent daemon (`agent/agent.py`) |
| **Flutter** | v3.29+ (`Dart 3.7+`) | Latest stable | Optional: only required when building `apps/mobile/` from source |
| **Operating System** | Windows 10/11 x64 | Windows 11 x64 | Linux/macOS supported; Windows required for Job Object sandboxing & DPAPI config |
| **Android** | Android 7.0 (API 24) | Android 12–16 | Mobile companion runtime (`targetSdk 36`) |
| **Ollama** | Optional | v0.3.0+ | Local LLM diagnostics (`http://127.0.0.1:11434`) |

## 2. Control Server & Web Console

### Clone & Install

From GitHub or the GitLab mirror:

```bash
git clone https://github.com/SemO2077/AI-NetController.git
# or: git clone https://gitlab.com/ryu-group7483245/ai-netcontroller.git
cd AI-NetController
npm install
```

### Environment Configuration

Copy `.env.example` to `.env` and adjust as needed:

```ini
# HTTP port for the web console and API (binds 127.0.0.1 by default)
PORT=3000

# Optional pre-shared secret; an ephemeral CSPRNG secret is generated when omitted
AI_AGENT_SECRET=your_secure_random_token_here

# Optional cloud diagnostics API key
GEMINI_API_KEY=your_gemini_api_key_here

# Optional local Ollama host
OLLAMA_HOST=http://127.0.0.1:11434
```

### Running the Server

Development mode:

```bash
npm run dev
```

Production build and start:

```bash
npm run build
npm start
```

To start both the Host Agent Daemon and the Web Console together across Windows, Linux, or macOS, run `python scripts/ainet.py start` (or `npm run dev:all`). Once started, open `http://localhost:3000`.

## 3. Host Agent Daemon

The host daemon listens on WebSocket port `8765`, advertises via mDNS (`_cst-agent._tcp.local.`), streams adaptive JPEG desktop frames, reports system telemetry, and executes firewall-validated commands.

### Pre-Built Windows Binary

1. Download `AI_NetController_HostAgent_v0.110.0_win64.exe` (or the portable `.zip` archive) from [GitHub Releases](https://github.com/SemO2077/AI-NetController/releases/tag/v0.110.0) or [GitLab Releases](https://gitlab.com/ryu-group7483245/ai-netcontroller/-/releases/v0.110.0).
2. Run the executable to open the desktop Control Center, 4-step Guided Setup wizard (with live QR code & 6-digit PIN), and tray service.

### Run from Source

```bash
pip install -r agent/requirements.txt
python agent/agent.py
```

Common CLI flags:

```bash
python agent/agent.py --headless          # Run without desktop GUI window
python agent/agent.py --install           # Register Windows startup entry and shortcut
python agent/agent.py --uninstall         # Remove startup entry and shortcut
python agent/agent.py --create-shortcut   # Create Desktop / Start Menu shortcut
python agent/agent.py --host 0.0.0.0 --port 8765
```

Configuration is persisted to `%LOCALAPPDATA%\AI NetController\config.json` (Windows) or `~/.ai_netcontroller/config.json` (Linux/macOS), with secrets DPAPI-sealed on Windows.

## 4. Client Pairing

1. Open the host Desktop Control Center (Guided Setup Step 2), or the Web Console (the 6-step Guided Onboarding opens automatically on first launch).
2. View the host 6-digit PIN (`15m` TTL), `ainet://pair` link, and QR code.
3. On Android or the Web Console, enter the host IP (`<host-ip>:8765`) + PIN, scan the QR code, or paste the `ainet://pair` link.

## 5. Android Companion App

1. Download `AI_NetController_v0.110.0_arm64-v8a.apk` (or the universal APK) from [GitHub Releases](https://github.com/SemO2077/AI-NetController/releases/tag/v0.110.0) or [GitLab Releases](https://gitlab.com/ryu-group7483245/ai-netcontroller/-/releases/v0.110.0).
2. Install via ADB (`adb install -r AI_NetController_v0.110.0_arm64-v8a.apk`) or directly on device.
3. Connect the phone to the same LAN subnet, follow the 5-step Quick Setup Tour to pick your theme and tap **Scan Wi-Fi**, then open the **AI Companion** tab to configure an API key or scan for local Ollama / LM Studio models.

## 6. Running Tests

```bash
npm run lint
npm test
python -m unittest discover -s agent/tests -v

# Flutter unit and live-daemon integration suite (requires Python with agent/requirements.txt on PATH)
cd apps/mobile
flutter analyze
flutter test test/
```
