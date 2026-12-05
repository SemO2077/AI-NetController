#!/usr/bin/env python3
"""
AI NetController - Native Flutter Android APK Builder
Auto-detects Flutter SDK, JDK 17/21, and Android SDK, configures Gradle plugin repositories,
compiles incremental release/debug native Flutter APKs (arm64-v8a split + Universal multi-ABI),
stages artifacts into public/releases/<tag>/, and updates SHA256SUMS.txt & RELEASE_MANIFEST.json.
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import List

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import (
    atomic_write_text,
    get_keys_dir,
    get_release_tag,
    load_keys_env,
    load_version_manifest,
    parse_version_tuple,
    resolve_release_dir,
    sha256_file,
    version_name_and_code,
)
from scripts.update_release_manifest import update_manifest

IS_WIN = os.name == "nt"


def _resolve_sdk_dir() -> str:
    candidates = [
        os.environ.get("ANDROID_HOME", ""),
        os.environ.get("ANDROID_SDK_ROOT", ""),
    ]
    if IS_WIN:
        local_app_data = os.environ.get("LOCALAPPDATA", "")
        if local_app_data:
            candidates.append(os.path.join(local_app_data, "Android", "Sdk"))
        candidates.append(os.path.expanduser("~/AppData/Local/Android/Sdk"))
    candidates.extend(
        [
            os.path.expanduser("~/Android/Sdk"),
            os.path.expanduser("~/Library/Android/sdk"),
            "/usr/local/lib/android/sdk",
        ]
    )
    for cand in candidates:
        if cand and os.path.isdir(cand):
            return cand
    return (
        os.environ.get("ANDROID_HOME")
        or os.environ.get("ANDROID_SDK_ROOT")
        or (
            os.path.join(os.environ.get("LOCALAPPDATA", ""), "Android", "Sdk")
            if IS_WIN and os.environ.get("LOCALAPPDATA")
            else os.path.expanduser("~/Android/Sdk")
        )
    )


def _resolve_build_tools(sdk_dir: str) -> str:
    bt_root = os.path.join(sdk_dir, "build-tools")
    if os.path.isdir(bt_root):
        versions = sorted(
            [d for d in os.listdir(bt_root) if os.path.isdir(os.path.join(bt_root, d))],
            key=parse_version_tuple,
            reverse=True,
        )
        if versions:
            return os.path.join(bt_root, versions[0])
    return os.path.join(bt_root, "35.0.0")


def _resolve_jdk_dir() -> str:
    env_java = os.environ.get("JAVA_HOME", "")
    if env_java and os.path.isdir(env_java):
        return env_java
    javac_bin = shutil.which("javac")
    if javac_bin:
        return os.path.dirname(os.path.dirname(os.path.realpath(javac_bin)))
    if IS_WIN:
        candidates = [
            r"C:\Program Files\Android\Android Studio\jbr",
            os.path.expandvars(r"%LOCALAPPDATA%\Programs\Temurin-21"),
            os.path.expandvars(r"%LOCALAPPDATA%\Programs\Temurin-17"),
            r"C:\Program Files\Eclipse Adoptium\jdk-21",
        ]
        for cand in candidates:
            if os.path.isfile(os.path.join(cand, "bin", "javac.exe")):
                return cand
    return env_java or ""


def _resolve_flutter_bin() -> str:
    """Locates the Flutter SDK binary, preferring a direct SDK checkout over wrapper shims."""
    exe_name = "flutter.bat" if IS_WIN else "flutter"
    candidates: List[str] = []
    fl_root = os.environ.get("FLUTTER_ROOT", "").strip()
    if fl_root:
        candidates.append(os.path.join(fl_root, "bin", exe_name))

    local_props = ROOT_DIR / "apps" / "mobile" / "android" / "local.properties"
    if local_props.is_file():
        try:
            for line in local_props.read_text(encoding="utf-8").splitlines():
                if line.strip().startswith("flutter.sdk="):
                    sdk_val = line.strip().split("=", 1)[1].replace("\\\\", "\\")
                    candidates.append(os.path.join(sdk_val, "bin", exe_name))
        except OSError:
            pass

    if IS_WIN:
        candidates.extend(
            [
                os.path.expanduser(r"~\flutter\bin\flutter.bat"),
                r"C:\src\flutter\bin\flutter.bat",
                r"C:\flutter\bin\flutter.bat",
            ]
        )
    else:
        candidates.extend(
            [
                os.path.expanduser("~/flutter/bin/flutter"),
                "/opt/flutter/bin/flutter",
                "/usr/local/flutter/bin/flutter",
            ]
        )

    for cand in candidates:
        if cand and os.path.isfile(cand):
            return os.path.abspath(cand)

    return shutil.which("flutter") or ""


SDK_DIR = _resolve_sdk_dir()
JDK_DIR = _resolve_jdk_dir()
BUILD_TOOLS_DIR = _resolve_build_tools(SDK_DIR)


def ensure_flutter_gradle_setup(flutter_bin: str = "") -> None:
    """
    Refreshes project-local apps/mobile/android/local.properties with SDK paths and
    VERSION.json versionCode/versionName without mutating global Flutter SDK or ~/.gradle files.
    """
    fl_root_str = os.environ.get("FLUTTER_ROOT", "").strip()
    if not fl_root_str and flutter_bin:
        fl_root_str = str(Path(flutter_bin).resolve().parent.parent)

    local_props = ROOT_DIR / "apps" / "mobile" / "android" / "local.properties"
    rel_tag = get_release_tag()
    version_meta = load_version_manifest()
    semver = str(version_meta.get("semver") or rel_tag.lstrip("v"))
    _ver_name, ver_code = version_name_and_code(f"v{semver}")
    if version_meta.get("androidVersionCode"):
        ver_code = int(version_meta["androidVersionCode"])

    existing_props: dict[str, str] = {}
    if local_props.is_file():
        try:
            for raw_line in local_props.read_text(encoding="utf-8").splitlines():
                line = raw_line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                existing_props[k.strip()] = v.strip()
        except OSError:
            pass

    if os.path.isdir(SDK_DIR):
        existing_props["sdk.dir"] = SDK_DIR.replace("\\", "\\\\")
    if fl_root_str and os.path.isdir(fl_root_str):
        existing_props["flutter.sdk"] = fl_root_str.replace("\\", "\\\\")

    existing_props.setdefault("flutter.buildMode", "release")
    existing_props["flutter.versionName"] = semver
    existing_props["flutter.versionCode"] = str(ver_code)

    if "sdk.dir" in existing_props and "flutter.sdk" in existing_props:
        lines = [f"{k}={v}" for k, v in existing_props.items()]
        atomic_write_text(local_props, "\n".join(lines) + "\n")


def _configure_release_signing_env(env: dict[str, str]) -> str:
    """
    Populate AI_ANDROID_KEYSTORE* and AI_RELEASE_BUILD=1 from environment or
    persistent %LOCALAPPDATA%\\AI NetController\\keys\\keys.env.
    Returns expected certificate SHA-256 if known.
    """
    keys_dir = get_keys_dir()
    keys_env = load_keys_env(keys_dir)
    for k in ("AI_ANDROID_KEYSTORE", "AI_ANDROID_KEYSTORE_PASS", "AI_ANDROID_KEY_ALIAS", "AI_ANDROID_KEY_PASS"):
        if not env.get(k, "").strip() and keys_env.get(k):
            env[k] = keys_env[k]

    if not env.get("AI_ANDROID_KEYSTORE", "").strip():
        default_p12 = keys_dir / "android_release.p12"
        if default_p12.is_file():
            env["AI_ANDROID_KEYSTORE"] = str(default_p12)

    if not env.get("AI_ANDROID_KEY_PASS", "").strip() and env.get("AI_ANDROID_KEYSTORE_PASS", "").strip():
        env["AI_ANDROID_KEY_PASS"] = env["AI_ANDROID_KEYSTORE_PASS"]

    ks_path = env.get("AI_ANDROID_KEYSTORE", "").strip()
    ks_pass = env.get("AI_ANDROID_KEYSTORE_PASS", "").strip()
    ks_alias = env.get("AI_ANDROID_KEY_ALIAS", "").strip()
    if not (ks_path and ks_pass and ks_alias and os.path.isfile(ks_path)):
        raise RuntimeError(
            "Android release keystore not configured. Set AI_ANDROID_KEYSTORE, AI_ANDROID_KEYSTORE_PASS, "
            "and AI_ANDROID_KEY_ALIAS or run `python scripts/setup_signing_keys.py`."
        )

    env["AI_RELEASE_BUILD"] = "1"
    return (env.get("AI_ANDROID_CERT_SHA256") or keys_env.get("AI_ANDROID_CERT_SHA256") or "").strip().lower()


def verify_apk_signatures(apk_paths: List[Path], env: dict[str, str]) -> str:
    """
    Verify each APK with `apksigner verify --print-certs`, reject debug certificates,
    and assert all APKs in a release share the exact same signer SHA-256 digest.
    """
    import re

    exe_name = "apksigner.bat" if IS_WIN else "apksigner"
    apksigner_candidates = [
        os.path.join(BUILD_TOOLS_DIR, exe_name),
        shutil.which(exe_name) or "",
    ]
    apksigner_bin = next((c for c in apksigner_candidates if c and os.path.isfile(c)), "")
    if not apksigner_bin:
        raise RuntimeError(
            f"Android SDK {exe_name} not found in {BUILD_TOOLS_DIR} or PATH; cannot verify APK signatures."
        )

    digests: dict[str, str] = {}
    for apk in apk_paths:
        if not apk.is_file():
            continue
        res = subprocess.run(
            [apksigner_bin, "verify", "--print-certs", str(apk)],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        if res.returncode != 0:
            detail = (res.stderr or res.stdout or "").strip()
            raise RuntimeError(f"apksigner verify failed for {apk.name}: {detail}")

        out = res.stdout or ""
        if "CN=Android Debug" in out:
            raise RuntimeError(f"Refusing debug-signed release APK: {apk.name} (CN=Android Debug)")

        m = re.search(r"Signer #1 certificate SHA-256 digest:\s*([0-9a-fA-F]{64})", out)
        if not m:
            raise RuntimeError(f"Could not parse Signer #1 SHA-256 digest for {apk.name}:\n{out}")
        digests[apk.name] = m.group(1).lower()

    if not digests:
        raise RuntimeError("No APKs found to verify with apksigner.")

    unique_digests = set(digests.values())
    if len(unique_digests) != 1:
        raise RuntimeError(f"APK signing certificate mismatch across variants: {digests}")

    cert_sha = next(iter(unique_digests))
    print(f"[OK] apksigner verified {len(digests)} APK(s) share release cert SHA-256: {cert_sha}")
    return cert_sha


def _try_adb_install(apk_path: Path) -> bool:
    """Installs the built APK onto connected Android device(s) via ADB with strict timeouts."""
    adb_candidates = [
        os.path.join(SDK_DIR, "platform-tools", "adb.exe" if IS_WIN else "adb"),
        shutil.which("adb") or "",
    ]
    adb_bin = next((c for c in adb_candidates if c and os.path.isfile(c)), "")
    if not adb_bin:
        print("[WARN] adb not found in Android SDK platform-tools or PATH; skipping device install.")
        return False

    try:
        res = subprocess.run([adb_bin, "devices"], capture_output=True, text=True, timeout=30, check=False)
    except subprocess.TimeoutExpired:
        print("[WARN] adb devices timed out; skipping device install.")
        return False

    devices = [
        line.split()[0]
        for line in (res.stdout or "").splitlines()[1:]
        if line.strip() and "\tdevice" in line
    ]
    if not devices:
        print("[INFO] No connected Android device in 'device' state found via adb devices.")
        return False

    for serial in devices:
        print(f"[*] Installing {apk_path.name} onto Android device {serial}...")
        try:
            inst = subprocess.run(
                [adb_bin, "-s", serial, "install", "-r", str(apk_path)],
                timeout=180,
                check=False,
            )
            if inst.returncode == 0:
                print(f"[OK] Installed APK on {serial} and configuring ADB reverse ports (8765, 3000)...")
                subprocess.run([adb_bin, "-s", serial, "reverse", "tcp:8765", "tcp:8765"], timeout=30, check=False)
                subprocess.run([adb_bin, "-s", serial, "reverse", "tcp:3000", "tcp:3000"], timeout=30, check=False)
            else:
                print(f"[WARN] adb install returned exit code {inst.returncode} for {serial}.")
        except subprocess.TimeoutExpired:
            print(f"[WARN] adb install timed out for {serial}.")
    return True


def build_flutter_apks(
    fast_arm64_only: bool = False,
    clean: bool = False,
    debug_mode: bool = False,
    install_adb: bool = False,
) -> Path:
    """
    Incremental Native Flutter Android APK builder for apps/mobile.
    Keeps Gradle & Dart caches warm by default (no flutter clean unless --clean is passed),
    auto-configures JDK 17/21 and Android SDK, compiles arm64-v8a + Universal APKs,
    and publishes artifacts to public/releases/<tag>/.
    """
    t0 = time.perf_counter()
    flutter_bin = _resolve_flutter_bin()
    if not flutter_bin:
        raise RuntimeError("Flutter SDK not found. Install Flutter 3.29+ and add it to PATH or FLUTTER_ROOT.")

    mobile_dir = ROOT_DIR / "apps" / "mobile"
    ensure_flutter_gradle_setup(flutter_bin)

    fl_env = os.environ.copy()
    fl_bin_dir = os.path.dirname(os.path.abspath(flutter_bin))
    fl_root_dir = os.path.dirname(fl_bin_dir)
    fl_env["FLUTTER_ROOT"] = fl_root_dir
    path_parts = [fl_bin_dir]
    if JDK_DIR and os.path.isdir(JDK_DIR):
        fl_env["JAVA_HOME"] = JDK_DIR
        path_parts.append(os.path.join(JDK_DIR, "bin"))
    if SDK_DIR and os.path.isdir(SDK_DIR):
        fl_env["ANDROID_HOME"] = SDK_DIR
        fl_env["ANDROID_SDK_ROOT"] = SDK_DIR
        pt_dir = os.path.join(SDK_DIR, "platform-tools")
        if os.path.isdir(pt_dir):
            path_parts.append(pt_dir)
    fl_env["PATH"] = os.pathsep.join(path_parts) + os.pathsep + fl_env.get("PATH", "")

    mode_label = (
        "FAST arm64-v8a ONLY"
        if fast_arm64_only
        else ("DEBUG arm64-v8a" if debug_mode else "FULL RELEASE (Split-ABI + Universal)")
    )
    print("=================================================================")
    print(" AI NetController — Native Flutter Android APK Builder")
    print("=================================================================")
    print(f"  Flutter SDK : {flutter_bin}")
    print(f"  JAVA_HOME   : {fl_env.get('JAVA_HOME', 'system default')}")
    print(f"  ANDROID_SDK : {fl_env.get('ANDROID_HOME', 'system default')}")
    print(f"  Build Mode  : {mode_label}")
    print("=================================================================")

    if clean:
        print("[*] Running flutter clean (--clean requested)...")
        subprocess.run([flutter_bin, "clean"], cwd=str(mobile_dir), env=fl_env, check=True)

    pkg_cfg = mobile_dir / ".dart_tool" / "package_config.json"
    pubspec = mobile_dir / "pubspec.yaml"
    registrant_java = (
        mobile_dir
        / "android"
        / "app"
        / "src"
        / "main"
        / "java"
        / "io"
        / "flutter"
        / "plugins"
        / "GeneratedPluginRegistrant.java"
    )
    need_pub_get = (
        clean
        or not pkg_cfg.is_file()
        or (pubspec.is_file() and pubspec.stat().st_mtime > pkg_cfg.stat().st_mtime)
    )
    need_registrant_regen = need_pub_get or not registrant_java.is_file()
    if not need_registrant_regen and not debug_mode:
        try:
            reg_src = registrant_java.read_text(encoding="utf-8", errors="ignore")
            if "integration_test" in reg_src or "home_widget" in reg_src:
                need_registrant_regen = True
        except OSError:
            need_registrant_regen = True

    if need_pub_get:
        print("[*] Resolving Dart/Flutter packages (flutter pub get)...")
        subprocess.run([flutter_bin, "pub", "get"], cwd=str(mobile_dir), env=fl_env, check=True)
    elif need_registrant_regen:
        print("[*] Regenerating release plugin registrant (filtering dev_dependencies)...")
    else:
        print("[*] Package config up-to-date (.dart_tool/package_config.json cached; using --no-pub fast path).")

    first_pub_args = [] if need_registrant_regen else ["--no-pub"]

    apk_out_dir = mobile_dir / "build" / "app" / "outputs" / "flutter-apk"
    rel_tag = get_release_tag()
    rel_dir = resolve_release_dir(rel_tag)
    rel_dir.mkdir(parents=True, exist_ok=True)
    dest_arm64 = rel_dir / f"AI_NetController_{rel_tag}_arm64-v8a.apk"
    dest_univ = rel_dir / f"AI_NetController_{rel_tag}.apk"

    if debug_mode:
        print("[*] Building fast debug arm64-v8a APK...")
        subprocess.run(
            [flutter_bin, "build", "apk", "--debug", "--target-platform", "android-arm64", "--no-pub"],
            cwd=str(mobile_dir),
            env=fl_env,
            check=True,
        )
        built_debug = apk_out_dir / "app-debug.apk"
        if not built_debug.is_file():
            raise RuntimeError(f"Expected debug APK not found at {built_debug}")
        elapsed = time.perf_counter() - t0
        print(f"\n[SUCCESS] Debug APK built in {elapsed:.1f}s: {built_debug}")
        if install_adb:
            _try_adb_install(built_debug)
        return built_debug

    expected_cert_sha = _configure_release_signing_env(fl_env)

    if fast_arm64_only:
        print("[*] Compiling Release arm64-v8a Split APK (incremental fast mode)...")
        subprocess.run(
            [
                flutter_bin,
                "build",
                "apk",
                "--release",
                "--split-per-abi",
                "--target-platform",
                "android-arm64",
                *first_pub_args,
            ],
            cwd=str(mobile_dir),
            env=fl_env,
            check=True,
        )
    else:
        print("[1/2] Compiling Release Split-per-ABI APKs (arm64-v8a, armeabi-v7a, x86_64)...")
        subprocess.run(
            [flutter_bin, "build", "apk", "--release", "--split-per-abi", *first_pub_args],
            cwd=str(mobile_dir),
            env=fl_env,
            check=True,
        )
        print("[2/2] Compiling Release Universal Multi-ABI APK...")
        subprocess.run(
            [flutter_bin, "build", "apk", "--release", "--no-pub"],
            cwd=str(mobile_dir),
            env=fl_env,
            check=True,
        )

    src_arm64 = apk_out_dir / "app-arm64-v8a-release.apk"
    src_univ = apk_out_dir / "app-release.apk"

    if not src_arm64.is_file():
        raise RuntimeError(f"Expected Flutter arm64-v8a APK not found at {src_arm64}")

    shutil.copy2(src_arm64, dest_arm64)
    built_apks = [dest_arm64]
    if not fast_arm64_only:
        if src_univ.is_file():
            shutil.copy2(src_univ, dest_univ)
            built_apks.append(dest_univ)
        else:
            print(
                f"[WARN] Universal APK not produced at {src_univ}; "
                "refusing to alias arm64-v8a split APK to avoid mislabeling ABI coverage."
            )

    cert_sha256 = verify_apk_signatures(built_apks, fl_env)
    if expected_cert_sha and cert_sha256 != expected_cert_sha:
        raise RuntimeError(
            f"Built APK cert SHA-256 ({cert_sha256}) does not match expected keystore cert ({expected_cert_sha})"
        )

    update_manifest(rel_tag, android_cert_sha256=cert_sha256)
    elapsed = time.perf_counter() - t0
    arm64_mb = dest_arm64.stat().st_size / (1024 * 1024)
    arm64_sha = sha256_file(dest_arm64)
    print(f"\n[SUCCESS] Flutter Android APK(s) compiled & staged in {elapsed:.1f}s:")
    print(f"  - arm64-v8a : {dest_arm64} ({arm64_mb:.2f} MB | SHA256={arm64_sha[:16]}...)")
    if dest_univ.is_file():
        univ_mb = dest_univ.stat().st_size / (1024 * 1024)
        univ_sha = sha256_file(dest_univ)
        print(f"  - Universal : {dest_univ} ({univ_mb:.2f} MB | SHA256={univ_sha[:16]}...)")

    if install_adb:
        _try_adb_install(dest_arm64)

    return dest_arm64


def main() -> None:
    parser = argparse.ArgumentParser(description="AI NetController — Native Flutter Android APK Builder")
    parser.add_argument(
        "--fast",
        "--arm64-only",
        action="store_true",
        dest="fast",
        help="Build only arm64-v8a release APK for fast turnaround",
    )
    parser.add_argument(
        "--clean",
        action="store_true",
        help="Run flutter clean before building (disables incremental cache)",
    )
    parser.add_argument("--debug", action="store_true", help="Build debug arm64-v8a APK")
    parser.add_argument(
        "--install",
        "--adb",
        action="store_true",
        dest="install",
        help="Auto-install built APK to connected Android device via ADB",
    )
    parser.add_argument(
        "--setup-gradle-only",
        action="store_true",
        help="Configure Gradle plugin repositories and exit (used by CI pipelines)",
    )
    parser.add_argument("--no-pause", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.setup_gradle_only:
        ensure_flutter_gradle_setup(_resolve_flutter_bin())
        print("[OK] Flutter/Gradle pluginManagement repositories configured.")
        return

    build_flutter_apks(
        fast_arm64_only=args.fast,
        clean=args.clean,
        debug_mode=args.debug,
        install_adb=args.install,
    )
    rel_tag = get_release_tag()
    ver_name, _ = version_name_and_code(rel_tag)
    print(f"\n[ALL DONE] AI NetController Android APK ({rel_tag} / {ver_name}) built and verified.")


if __name__ == "__main__":
    main()
