export interface CodeSnippetEntry {
  filename: string;
  language: string;
  category: 'backend' | 'crossplatform' | 'android' | 'frontend' | 'docs';
  description: string;
  code: string;
}

export const CODE_SNIPPETS: CodeSnippetEntry[] = [
  {
    filename: 'scripts/ainet.py (Windows Host Agent Build)',
    language: 'bash',
    category: 'backend',
    description: 'Instant Windows Host Agent Builder (Warm-Cache PyInstaller --onedir + Standalone EXE, Zero UPX, Pure-Python Authenticode Sign)',
    code: `# Build Windows Host Agent EXE & portable ZIP (or run: npm run build:exe)
python scripts/ainet.py build --exe

# Sign or package MSIX directly via pure-Python packaging module
python agent/packaging.py sign dist/AI_NetController_HostAgent/AI_NetController_HostAgent.exe
python agent/packaging.py msix
`,
  },
  {
    filename: 'scripts/ainet.py (Android APK Build)',
    language: 'bash',
    category: 'crossplatform',
    description: 'Instant Flutter Split-ABI & Universal Release APK Builder (Auto JDK/SDK + Warm Gradle Cache)',
    code: `# Build Flutter Release APKs (or run: npm run build:apk)
python scripts/ainet.py build --apk

# Build + install directly to connected Android device via ADB
python scripts/ainet.py build --apk --install
`,
  },
  {
    filename: 'scripts/ainet.py (Launch & Live E2E Test)',
    language: 'bash',
    category: 'backend',
    description: 'Unified Cross-Platform Launcher, Firewall/TLS/ADB Provisioner & Live E2E Probe Suite',
    code: `# Start Host Agent + Web Control Console (or run: npm run dev:all)
python scripts/ainet.py start

# Run Daemon + unit tests + live encrypted E2E probe (or run: npm run launch:test)
python scripts/ainet.py test

# Headless CI/CLI E2E verification (or run: npm run verify:daemon)
python scripts/ainet.py verify
`,
  },
  {
    filename: 'apps/mobile/android/app/src/main/AndroidManifest.xml',
    language: 'xml',
    category: 'android',
    description: 'Android Manifest: LAN WebSocket / Multicast Discovery, Keystore & Biometric Auth',
    code: `<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.cst.autonomouslan">
    <uses-permission android:name="android.permission.INTERNET"/>
    <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE"/>
    <uses-permission android:name="android.permission.ACCESS_WIFI_STATE"/>
    <uses-permission android:name="android.permission.CHANGE_WIFI_MULTICAST_STATE"/>
    <uses-permission android:name="android.permission.WAKE_LOCK"/>
    <uses-permission android:name="android.permission.VIBRATE"/>
    <uses-permission android:name="android.permission.USE_BIOMETRIC"/>
</manifest>
`,
  },
  {
    filename: 'docs/ARCHITECTURE.md',
    language: 'markdown',
    category: 'docs',
    description: 'Three-tier system architecture & security containment overview',
    code: `# System Architecture

AI NetController coordinates the Python Host Agent (\`agent/\`), Flutter Mobile Companion (\`apps/mobile/\`),
and local Express + React Control Console (\`apps/web/\`) over a framed binary WebSocket protocol (\`0xC5 0x71\`).
See docs/ARCHITECTURE.md and docs/PROTOCOL.md in the repository for complete module contracts.
`,
  },
  {
    filename: 'docs/PROTOCOL.md',
    language: 'markdown',
    category: 'docs',
    description: 'Canonical 12-byte binary frame format, opcodes (0x01-0xEE) & ECDH AEAD handshake',
    code: `# Binary Wire Protocol

Every binary frame uses a 12-byte big-endian header: magic (0xC571), opcode (uint8), flags (uint8),
seq (uint32), length (uint32 <= 10 MiB), followed by payload bytes.

Opcodes: 0x01 OP_PING, 0x02 OP_TELEMETRY, 0x03 OP_FRAME, 0x04 OP_SHELL, 0x05 OP_HITL,
0x06 OP_AUTH, 0x07 OP_CLIP, 0x08 OP_INPUT, 0x09 OP_AUDIO, 0x0A OP_VIEWPORT_RESIZE,
0x0B OP_LLM_STREAM, 0x0C OP_FILE_TRANSFER, 0x0D OP_DISPLAY_ENUM, 0x0E OP_FRAME_ACK,
0x0F OP_AI_CONTROL, 0xED OP_FRAME_SYNC, 0xEE OP_ERR.
`,
  },
];
