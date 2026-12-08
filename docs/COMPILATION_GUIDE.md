# Compilation & Release Packaging Guide

Instructions for building **AI NetController** (`v0.130.0` / Beta `0.130.00`) across C++20 native targets, the Dart Host Daemon, Flutter Desktop UI, Android APKs, and the slim Web Console SPA using the typed Dart CLI (`packages/ainet_cli/bin/ainet.dart`).

## 1. Prerequisites

| Target | Required Tooling |
| :--- | :--- |
| **Dart Core, Host Daemon & CLI** | Dart SDK `>= 3.5.0` |
| **Windows C++20 Native (`ainet_native`, `launcher_shim`)** | Visual Studio 2022+ (`vcvars64.bat`, MSVC C++20), CMake, Ninja, Windows 10/11 SDK (`signtool.exe`) |
| **Flutter Desktop UI & Android APK** | Flutter `>= 3.29`, JDK 17+ (`JAVA_HOME`), Android SDK (`ANDROID_HOME`) |
| **Slim Web Console SPA** | Node.js `>= 22.0`, npm `>= 10.0` |

## 2. Slim Web Console SPA (`apps/web/`)

```bash
npm install
npm run lint
npm test
npm run build
```

Compiled static files plus pre-compressed `.br` and `.gz` sidecars are emitted to `apps/web/dist/` and served automatically by `ainet_host` (`--web-dist apps/web/dist`).

## 3. Windows C++20 Native Targets (`native/win/`)

Builds `native/win/ainet_native/build/Release/ainet_native.dll` and `native/win/launcher_shim/build/Release/AI_NetController.exe` with `/W4 /WX`:

```bash
dart run packages/ainet_cli/bin/ainet.dart build --host-native
```

Run C++20 unit tests:

```powershell
ctest --test-dir native/win/ainet_native/build --output-on-failure
ctest --test-dir native/win/launcher_shim/build --output-on-failure
```

*(If Windows Smart App Control blocks unsigned test binaries locally, sign them with your persistent dev certificate using `ainet sign <path> --allow-self-signed --skip-timestamp --skip-defender`.)*

## 4. Dart Host Daemon & Flutter Desktop UI (`apps/host/`)

```bash
# Compile standalone AOT Host Daemon executable (stages to public/releases/<tag>/ on Windows)
dart run packages/ainet_cli/bin/ainet.dart build --host

# Build Flutter Windows Desktop Control Center
dart run packages/ainet_cli/bin/ainet.dart build --desktop-ui
```

To Authenticode-sign Windows executables/DLLs:

```bash
# Initialize persistent local signing keys outside git (Ed25519 + Android PKCS#12 + Windows PFX)
dart run packages/ainet_cli/bin/ainet.dart sign --setup-keys

# Sign with configured cert (AI_CODESIGN_THUMBPRINT / --pfx) or local dev cert
dart run packages/ainet_cli/bin/ainet.dart sign apps/host/daemon/build/ainet_host.exe --allow-self-signed --skip-timestamp
```

## 5. Android Companion Application (`apps/mobile/`)

```bash
# Full Split-ABI + Universal Release APK build
dart run packages/ainet_cli/bin/ainet.dart build --android
# or via npm
npm run build:apk

# Fast arm64-v8a-only build (+ optional ADB install to connected phone)
dart run packages/ainet_cli/bin/ainet.dart build --android --fast --install
```

Generated APKs are placed under `apps/mobile/build/app/outputs/flutter-apk/` and staged to `public/releases/<tag>/` (gitignored) alongside updated `SHA256SUMS.txt`, `RELEASE_MANIFEST.json`, and `RELEASE_MANIFEST.json.sig`.

## 6. Version Synchronization, Verification & Benchmarks

```bash
# Check or sync all 5 versioned files from root VERSION.json
dart run packages/ainet_cli/bin/ainet.dart sync-version --check
dart run packages/ainet_cli/bin/ainet.dart sync-version

# Verify version sync, Ed25519 manifest signature, and SHA256SUMS.txt
dart run packages/ainet_cli/bin/ainet.dart verify

# Run all repository test suites
dart run packages/ainet_cli/bin/ainet.dart test

# Generate binary size, cold start, RSS, LOC census, and ainet_core microbenchmark report
dart run packages/ainet_cli/bin/ainet.dart benchmark --json bench.json --markdown bench.md
```

## 7. Publishing Releases (GitHub & GitLab)

```bash
# Preview release artifacts, checksums, and metadata without uploading
dart run packages/ainet_cli/bin/ainet.dart publish --platform all --dry-run

# Regenerate signed schema-v2 manifest and publish to GitHub + GitLab
dart run packages/ainet_cli/bin/ainet.dart manifest --tag v0.130.0 --require-signature
dart run packages/ainet_cli/bin/ainet.dart publish --platform all --tag v0.130.0
```
