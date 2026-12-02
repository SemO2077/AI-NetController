# AI NetController Beta 0.110.00 (`v0.110.0`) — Patch Notes

**AI NetController Beta 0.110.00 (`v0.110.0`)** delivers three major milestones across the **Python Host Agent (`agent/`)**, **Flutter Mobile Companion (`apps/mobile/`)**, and **React + Express Web Console (`apps/web/`)**: the **AI Companion with multi-PC orchestration & per-PC persistent memory**, a **complete line-by-line security/performance hardening & language consolidation pass**, and a **ground-up Guided Onboarding & QOL overhaul** built for first-time users.

---

## What's New & Changed in Update `0.110.00` (`v0.110.0`)

### 1. Guided First-Run Onboarding & Cross-Platform QOL Overhaul
- **Web Control Console 6-Step Guided Setup (`apps/web/src/components/modals/OnboardingModal.tsx`, `App.tsx`, `QuickSetupModal.tsx`, `FleetDashboard.tsx`, `AddHostModal.tsx`)**:
  - Automatically launches on genuine first visit (after session auth settles and without colliding with deep-link setup/pairing URLs), plus remains accessible anytime from Quick Setup (`Guided Tour`) and Fleet (`Guided Wizard`).
  - Interactive steps cover: **1) Bilingual Language (`EN`/`BG`) + Obsidian/Daylight Theme + Accent Swatches**, **2) Live Local Host Agent Detection + 1-Click `Pair This PC Now` + Download `.EXE` + LAN mDNS Scan + Inline IP/PIN Form**, **3) Dual Phone QR (`Android App` & `Phone Web Console`) + Live 6-Digit PIN Copy + APK Download**, **4) Live AI Provider Key Storage / Local Ollama & LM Studio Scan + Safety Preset**, **5) 4-Tab Tour + Broadcast & Per-PC Memory Example**, and **6) Live Readiness Checklist**.
  - Promoted standalone Windows `.EXE` to Option A in `QuickSetupModal.tsx`, added **1-Click `ainet://` Pair Link Auto-Fill** and clearer optional WoL MAC / PIN hints in `AddHostModal.tsx`, added a dismissible **Getting Started Checklist** + **1-2-3 Empty-State Guide** in `FleetDashboard.tsx`, added an inline **AI Setup Readiness Strip** + **4 1-Tap Starter Prompt Chips** in `AiCompanionTab.tsx`, and fixed Daylight contrast across badges and status pills.
- **Flutter Mobile Companion 5-Step Interactive Onboarding & Simplified Pairing (`apps/mobile/lib/ui/onboarding_sheet.dart`, `main.dart`, `ai_companion_tab.dart`)**:
  - Rebuilt `AdaptiveOnboardingSheet` as a reactive `ConsumerStatefulWidget` featuring live Obsidian/Daylight theme and accent switching, actionable **Scan Wi-Fi Now** and **Add PC / Paste Link** buttons, compact gesture cheat-sheet cards, AI Companion + per-PC memory walkthrough, and a live readiness summary.
  - Upgraded the Fleet onboarding banner into a live progress card, added a 1-2-3 checklist to the empty fleet card, simplified `_HostEditorDialog` with **1-Tap Paste `ainet://` Link** upfront and Port / Optional WoL MAC / WSS TLS tucked inside an expandable `Advanced & Wake-on-LAN (Optional)` section, and added an inline AI setup banner + horizontal starter prompt chips inside `AiCompanionTab`.
- **PC Host Agent 4-Step Guided Setup & Documentation (`agent/agent_gui.py`, `README.md`, `docs/`)**:
  - Overhauled `_open_setup_wizard()` with plain-English explanations, live Dark/Light theme hot-swap inside Step 1, an embedded scannable **`ainet://pair` QR code** + **Copy PIN / Copy Pair Link / New PIN** buttons inside Step 2, everyday feature toggles in Step 3, and 3 clear safety presets (**Balanced (Recommended)**, **Strict Security**, **View-Only Screen**) in Step 4.
  - Added a **"Start in 60 Seconds"** quick start guide in `README.md`.

### 2. Multi-PC AI Companion & Per-PC Persistent Memory
- **Dedicated AI Companion Tab (`AiCompanionTab.tsx`, `ai_companion_tab.dart`, `server.ts`, `agent/ai_host_companion.py`)**:
  - Supports **Bring-Your-Own API Keys** (Gemini, OpenAI, Anthropic) stored encrypted (Windows DPAPI / Android Keystore) plus **Open-Source Free-Tier & Self-Hosted Engines** (Ollama, LM Studio, llama.cpp, Host-PC Relay, and custom OpenAI-compatible endpoints).
  - Supports **Single PC**, **Selected Subset**, **All PCs (Broadcast)**, and **Saved Host Groups** scopes with confirmation plans and AST/HITL safety gates.
  - Persists **Per-PC Memory** (`ai_memory.json` synced to each Host Agent + local offline cache) so each PC remembers its own default browser (e.g., Zen Browser on Desktop, Chrome on Laptop), custom app aliases, and persistent instructions.
  - Includes **See Screen (Vision)**, **Health Audit**, **Saved AI Routines**, and **Cross-PC Smart Clipboard Relay**.

### 3. Codebase Line-by-Line Hardening & Consolidation
- Hardened protocol framing, anti-downgrade mutual ECDH verification, SSRF LAN validation guards, DPAPI buffer zeroization, Windows Job Object process sandboxing, command AST evasion normalization, isolated runtime packaging (`test_standalone_import_isolation.py`), and single-source-of-truth `v0.110.0` version constants (`apps/web/src/constants/version.ts`).

---

## Release Deliverables (`v0.110.0` / `0.110.00`)

| File | Target Platform | Description |
| :--- | :--- | :--- |
| `AI_NetController_HostAgent_v0.110.0_win64.exe` | Windows 10/11 x64 | Standalone signed Host Agent executable with GUI, tray & 4-step Guided Setup |
| `AI_NetController_HostAgent_v0.110.0_win64_portable.zip` | Windows x64 | Signed `--onedir` archive containing Host Agent build, source, and MSIX manifest |
| `AI_NetController_v0.110.0_arm64-v8a.apk` | Android 7.0–16 (`arm64-v8a`) | Compact 64-bit native Flutter Android APK (`0.110.00-beta`, `versionCode 1100`) |
| `AI_NetController_v0.110.0.apk` | Android Universal (`arm64-v8a`, `armeabi-v7a`, `x86_64`) | Multi-ABI universal native Flutter Android APK (`0.110.00-beta`, `versionCode 1100`) |
| `SHA256SUMS.txt` | All Platforms | Authoritative SHA-256 cryptographic digests for release validation |
| `RELEASE_MANIFEST.json` | All Platforms | Machine-readable release metadata, file sizes, and SHA-256 asset manifest |
| `PATCH_NOTES.md` | All Platforms | Detailed changelog and release notes for `v0.110.0` (`Beta 0.110.00`) |
