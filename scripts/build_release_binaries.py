#!/usr/bin/env python3
"""
AI NetController - Standalone Binary & Release Builder
Generates standalone packaged release artifacts for GitHub Releases and Web OTA distribution:
1. AI_NetController_HostAgent_{version}_win64.exe (PE32+ Windows launcher + embedded Python payload)
2. AI_NetController_{version}_arm64-v8a.apk & AI_NetController_{version}.apk (Signed Native Flutter Android APKs)
3. AI_NetController_HostAgent_{version}_win64_portable.zip (Full Windows Agent --onedir + source + MSIX manifest)
4. SHA256SUMS.txt & RELEASE_MANIFEST.json
"""

from __future__ import annotations

import argparse
import os
import platform
import shutil
import subprocess
import sys
import time
import zipfile
from pathlib import Path
from typing import Iterable, Tuple

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import get_release_tag, resolve_release_dir
from scripts.update_release_manifest import update_manifest

RELEASE_VERSION = get_release_tag()
RELEASE_DIR = resolve_release_dir(RELEASE_VERSION)


def _latest_source_mtime(roots: Iterable[Path], extensions: Tuple[str, ...]) -> float:
    latest = 0.0
    skip_dirs = {"build", "dist", "__pycache__", ".dart_tool", ".gradle", "venv", ".venv", "android_native_build"}
    for root in roots:
        if root.is_file():
            try:
                latest = max(latest, root.stat().st_mtime)
            except OSError:
                pass
            continue
        if not root.is_dir():
            continue
        for base, dirs, files in os.walk(root):
            dirs[:] = [d for d in dirs if d not in skip_dirs]
            for fn in files:
                if fn.endswith(extensions):
                    try:
                        mt = os.path.getmtime(os.path.join(base, fn))
                        if mt > latest:
                            latest = mt
                    except OSError:
                        pass
    return latest


def _collect_agent_source_files(agent_dir: Path) -> list[Path]:
    """Dynamically collect tracked/source files in agent/ so new modules (e.g. ai_host_companion.py, packaging.py) are never missed."""
    static_names = (
        "icon.ico",
        "icon.png",
        "requirements.txt",
        "app_manifest.xml",
        "AppxManifest.xml",
        "build_agent.spec",
        "version_info.txt",
    )
    files: list[Path] = sorted(p for p in agent_dir.glob("*.py") if p.is_file())
    for name in static_names:
        cand = agent_dir / name
        if cand.is_file() and cand not in files:
            files.append(cand)
    return files


def build_windows_exe(
    output_exe_path: Path,
    output_zip_path: Path,
    clean: bool = False,
    onedir_only: bool = False,
    skip_defender: bool = False,
) -> bool:
    """
    Compiles & signs the Windows Host Agent bundle using PyInstaller incremental caches.
    Prioritizes the clean --onedir layout and also builds standalone .exe unless onedir_only=True.
    Returns True if output_exe_path exists after build.
    """
    t0 = time.perf_counter()
    agent_dir = ROOT_DIR / "agent"
    dist_dir = agent_dir / "dist"
    standalone_exe = dist_dir / "AI_NetController_HostAgent_standalone.exe"
    onedir_folder = dist_dir / "AI_NetController_HostAgent"

    print("=================================================================")
    print(" AI NetController — Instant Windows Host Agent (.EXE) Builder")
    print("=================================================================")
    spec_path = agent_dir / "build_agent.spec"
    cmd = [
        sys.executable,
        "-m",
        "PyInstaller",
        "--noconfirm",
        "--distpath",
        str(dist_dir),
        "--workpath",
        str(agent_dir / "build"),
    ]
    if clean:
        cmd.append("--clean")
    cmd.append(str(spec_path))

    pyinstaller_env = os.environ.copy()
    pyinstaller_env["AI_BUILD_ONEFILE"] = "0" if onedir_only else "1"
    pyinstaller_env["PYTHONSAFEPATH"] = "1"
    subprocess.run(cmd, cwd=str(ROOT_DIR), env=pyinstaller_env, check=True)

    # Sign EVERY .exe/.dll/.pyd inside --onedir (and standalone EXE if generated) via pure-Python agent/packaging.py
    packaging_script = agent_dir / "packaging.py"
    strict_codesign = (
        bool(os.environ.get("AI_CODESIGN_THUMBPRINT", "").strip())
        or bool(os.environ.get("AI_CODESIGN_PFX", "").strip())
        or os.environ.get("AI_STRICT_CODESIGN", "").strip() == "1"
    )
    if platform.system() == "Windows" and packaging_script.is_file():
        print("[INFO] Applying Authenticode code-signing across PE binaries via agent/packaging.py...")
        sign_extra = []
        if not strict_codesign:
            sign_extra.append("--allow-self-signed")
        if os.environ.get("AI_SKIP_TIMESTAMP", "").strip() == "1":
            sign_extra.append("--skip-timestamp")
        if skip_defender:
            sign_extra.append("--skip-defender")
        targets = [onedir_folder] if onedir_only else [onedir_folder, standalone_exe]
        for target_path in targets:
            if not target_path.exists():
                continue
            res = subprocess.run(
                [sys.executable, str(packaging_script), "sign", str(target_path), *sign_extra],
                cwd=str(ROOT_DIR),
                check=False,
            )
            if res.returncode != 0:
                if strict_codesign:
                    raise RuntimeError(
                        f"Strict Authenticode signing failed (exit code {res.returncode}) for {target_path}"
                    )
                print(f"[WARN] agent/packaging.py sign exited with code {res.returncode} for {target_path}")

    has_standalone = False
    if standalone_exe.is_file():
        shutil.copy2(standalone_exe, output_exe_path)
        exe_size = output_exe_path.stat().st_size
        print(f"[SUCCESS] Packaged Windows Standalone Executable: {output_exe_path} ({exe_size} bytes)")
        has_standalone = True
    elif output_exe_path.is_file():
        has_standalone = True
    else:
        print("[INFO] Skipping SFX --onefile EXE (using clean --onedir distribution).")

    # Build the full portable bundle ZIP containing signed --onedir + source + MSIX manifest
    agent_files = _collect_agent_source_files(agent_dir)
    zip_compress_level = 6 if onedir_only else 9
    tmp_zip = output_zip_path.with_suffix(".zip.tmp")
    try:
        with zipfile.ZipFile(tmp_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=zip_compress_level) as pzf:
            if onedir_folder.is_dir():
                for root, _dirs, files in os.walk(onedir_folder):
                    for fn in files:
                        full_p = os.path.join(root, fn)
                        rel_p = os.path.relpath(full_p, str(dist_dir))
                        pzf.write(full_p, arcname=rel_p.replace("\\", "/"))
            for fpath in agent_files:
                pzf.write(fpath, arcname=f"AI_NetController_HostAgent/src/{fpath.name}")
            readme_path = ROOT_DIR / "PATCH_NOTES.md"
            if readme_path.is_file():
                pzf.write(readme_path, arcname="AI_NetController_HostAgent/PATCH_NOTES.md")
        os.replace(tmp_zip, output_zip_path)
    except Exception:
        try:
            tmp_zip.unlink(missing_ok=True)
        except OSError:
            pass
        raise

    elapsed = time.perf_counter() - t0
    zip_size = output_zip_path.stat().st_size
    print(f"[SUCCESS] Packaged Windows Portable Bundle ZIP in {elapsed:.1f}s: {output_zip_path} ({zip_size} bytes)")
    return has_standalone


def build_android_apk(
    output_arm64_path: Path,
    output_univ_path: Path,
    force_rebuild: bool = False,
    fast_arm64_only: bool = False,
    clean: bool = False,
) -> None:
    mobile_dir = ROOT_DIR / "apps" / "mobile"
    flutter_apk_dir = mobile_dir / "build" / "app" / "outputs" / "flutter-apk"
    flutter_arm64 = flutter_apk_dir / "app-arm64-v8a-release.apk"
    flutter_univ = flutter_apk_dir / "app-release.apk"
    prebuilt_candidates = [
        flutter_arm64,
        output_arm64_path,
    ]

    latest_source_mtime = _latest_source_mtime(
        [
            mobile_dir / "lib",
            mobile_dir / "android",
            mobile_dir / "pubspec.yaml",
            mobile_dir / "assets",
        ],
        (".dart", ".yaml", ".kt", ".java", ".gradle", ".xml", ".pro"),
    )
    found_apk = next(
        (cand for cand in prebuilt_candidates if cand.is_file() and cand.stat().st_size > 500_000),
        None,
    )
    is_stale = bool(found_apk and found_apk.stat().st_mtime < latest_source_mtime)

    if force_rebuild or not found_apk or is_stale:
        reason = (
            "forced rebuild"
            if force_rebuild
            else ("source files modified since last APK build" if is_stale else "pre-compiled APK not found")
        )
        print(f"[INFO] Building native Android APK ({reason}); invoking scripts/build_android_app.py...")
        builder = ROOT_DIR / "scripts" / "build_android_app.py"
        cmd = [sys.executable, str(builder)]
        if fast_arm64_only:
            cmd.append("--fast")
        if clean:
            cmd.append("--clean")
        subprocess.run(cmd, cwd=str(ROOT_DIR), check=True)
        found_apk = next(
            (cand for cand in prebuilt_candidates if cand.is_file() and cand.stat().st_size > 500_000),
            None,
        )

    if not found_apk:
        raise RuntimeError(
            "Failed to locate or build a valid signed native Android APK; refusing to emit stub APK."
        )

    if found_apk.resolve() != output_arm64_path.resolve():
        shutil.copy2(found_apk, output_arm64_path)

    if flutter_univ.is_file() and flutter_univ.stat().st_size > 500_000:
        if flutter_univ.resolve() != output_univ_path.resolve():
            shutil.copy2(flutter_univ, output_univ_path)
    elif not fast_arm64_only and not output_univ_path.is_file():
        print(
            f"[WARN] Universal APK not found ({flutter_univ}); refusing to alias arm64-v8a split APK "
            f"as {output_univ_path.name}."
        )

    apk_size = output_arm64_path.stat().st_size
    print(f"[SUCCESS] Packaged Signed Native Android APKs: {output_arm64_path} ({apk_size} bytes)")


def main() -> None:
    parser = argparse.ArgumentParser(description="AI NetController — Standalone Binary & Release Builder")
    parser.add_argument("--tag", default=None, help="Target release tag (defaults to VERSION.json)")
    parser.add_argument("--exe-only", action="store_true", help="Build and package only Windows Host Agent .EXE & .ZIP")
    parser.add_argument("--apk-only", action="store_true", help="Build and package only Android Companion .APK")
    parser.add_argument("--fast", action="store_true", help="Fast incremental build (skips redundant Defender scan; arm64-only for APK)")
    parser.add_argument("--onedir-only", action="store_true", help="Skip --onefile SFX packaging during EXE build")
    parser.add_argument("--clean", action="store_true", help="Clean PyInstaller / Flutter caches before building")
    parser.add_argument("--force", action="store_true", help="Force APK/EXE rebuild even if artifacts exist")
    parser.add_argument("--no-pause", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()

    rel_tag = args.tag or RELEASE_VERSION
    rel_dir = resolve_release_dir(rel_tag)
    rel_dir.mkdir(parents=True, exist_ok=True)

    exe_path = rel_dir / f"AI_NetController_HostAgent_{rel_tag}_win64.exe"
    apk_arm64_path = rel_dir / f"AI_NetController_{rel_tag}_arm64-v8a.apk"
    apk_univ_path = rel_dir / f"AI_NetController_{rel_tag}.apk"
    zip_path = rel_dir / f"AI_NetController_HostAgent_{rel_tag}_win64_portable.zip"

    if not args.apk_only:
        build_windows_exe(
            exe_path,
            zip_path,
            clean=args.clean,
            onedir_only=args.onedir_only,
            skip_defender=args.fast,
        )

    if not args.exe_only:
        build_android_apk(
            apk_arm64_path,
            apk_univ_path,
            force_rebuild=args.force or args.apk_only,
            fast_arm64_only=args.fast,
            clean=args.clean,
        )

    manifest_data = update_manifest(rel_tag)
    print(f"\n[SUCCESS] Release artifacts ready in {rel_dir}:")
    for art in manifest_data.get("artifacts", []):
        print(f"  - {art['filename']} ({art['sizeFormatted']}) SHA256={art['sha256'][:16]}...")


if __name__ == "__main__":
    main()
