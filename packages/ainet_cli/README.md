# `ainet_cli` — AI NetController Typed Dart CLI

Cross-platform typed Dart CLI (`bin/ainet.dart`) porting the repository release, versioning, signing, build, publishing, benchmarking, and test-orchestration scripts (`scripts/*.py`) while sharing canonical manifest & cryptographic primitives from `packages/ainet_core`.

## Commands

- `ainet sync-version [--check] [--root <dir>]`
  Synchronizes all 9 versioned files from root `VERSION.json` byte-compatibly with `scripts/sync_version.py`, preserving original file EOLs and writing atomically.
- `ainet manifest [--tag vX.Y.Z] [--android-cert-sha256 <hex>] [--ed25519-key <path>] [--require-signature]`
  Regenerates `public/releases/<tag>/SHA256SUMS.txt`, schema-v2 `RELEASE_MANIFEST.json`, and `RELEASE_MANIFEST.json.sig` (canonical JSON signed with pure-Dart RFC 8032 Ed25519 and verified against `ainet_core`).
- `ainet sign`
  - `--setup-keys [--keys-dir <dir>] [--force] [--no-update-version-json] [--ed25519-only]`: Initializes persistent signing material outside git (`%LOCALAPPDATA%\AI NetController\keys\` on Windows, `$XDG_DATA_HOME/AI NetController/keys` on POSIX).
  - `--manifest <path|tag> [--ed25519-key <path>]`: Signs a `RELEASE_MANIFEST.json` file with Ed25519.
  - `<target_path> [--thumbprint | --pfx | --allow-self-signed] [--skip-timestamp] [--skip-defender]`: Authenticode-signs Windows `.exe`/`.dll`/`.pyd`/`.msix` binaries via Windows SDK `signtool.exe`.
- `ainet verify [--tag vX.Y.Z] [--manifest <path>] [--pubkey <b64>] [--json]`
  Verifies `VERSION.json` drift, schema-v2 `RELEASE_MANIFEST.json` Ed25519 signature via `ainet_core`, `SHA256SUMS.txt`, and artifact SHA-256 digests.
- `ainet build [--host-native] [--host|--exe] [--desktop-ui] [--android|--apk] [--web] [--all] [--fast] [--clean] [--debug] [--install] [--dry-run]`
  Invokes native build toolchains as subprocesses with clear actionable errors when a target or SDK is absent.
- `ainet publish [--platform github|gitlab|all] [--tag vX.Y.Z] [--dry-run] [--packages-only] [--skip-checksum-verify]`
  Symmetric GitHub Releases + GitLab Generic Packages/Releases publisher using SHA-256 pre-flight validation and streaming HTTP uploads (`http.StreamedRequest`).
- `ainet benchmark [--json <path>] [--markdown <path>] [--format markdown|json] [--skip-runtime]`
  Measures executable/bundle sizes, cold-start latency, idle RSS, repository LOC census, and `ainet_core` X25519 / ChaCha20-Poly1305 / CommandAstFirewall microbenchmarks.
- `ainet test [--suite all|core|cli|host-daemon|host-ui|mobile|web|native|python] [--json] [--verbose]`
  Discovers and executes repository test suites and prints a pass/fail/skip summary.

## Platform / External Tool Dependencies

Where the Dart standard library does not provide native OS PKI or compiler primitives, `ainet_cli` shells out cleanly to documented platform tools:

| Capability | Implementation / External Tool |
| :--- | :--- |
| Ed25519 manifest keygen, PKCS#8 PEM codec, RFC 8032 signing & verification | **Pure Dart** (`Ed25519Signer` + `ainet_core` `Ed25519Verifier`) |
| Android RSA-4096 PKCS#12 (`android_release.p12`) & Windows RSA-3072 Code Signing PFX (`windows_dev_codesign.pfx`) | `openssl` (bundled with Git for Windows / standard POSIX) or JDK `keytool` |
| Windows Authenticode PE/MSIX signing & Defender verification | Windows SDK `signtool.exe` and `MpCmdRun.exe` |
| Windows C++20 native DLL & launcher shim (`--host-native`) | Visual Studio `vcvars64.bat` + `cmake` + `ninja` |
| Dart Host Daemon (`--host`) | `dart compile exe` |
| Flutter Desktop UI (`--desktop-ui`) & Android APKs (`--android`) | `flutter`, JDK, Android SDK `apksigner`, optional `adb` |
| Web Console bundle (`--web`) | `npm.cmd run build` (Windows) / `npm run build` (POSIX) |
| GitHub / GitLab release upload | Native Dart streaming `http.StreamedRequest` (optionally prefers `gh` / `glab` when available) |
