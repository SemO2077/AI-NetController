#!/usr/bin/env python3
"""
AI NetController — Unified Cross-Platform CLI Entrypoint
Replaces platform-specific .bat and .sh launchers/builders with one portable Python CLI.

Usage:
    python scripts/ainet.py start   [--headless] [--daemon-only] [--port 8765]
    python scripts/ainet.py test    [--full-tests] [--with-mobile-tests] [--use-exe]
    python scripts/ainet.py verify  [--full-tests]
    python scripts/ainet.py build   [--exe | --apk | --all] [--fast] [--clean] [--onedir-only] [--debug] [--install]
    python scripts/ainet.py publish [--platform github|gitlab|all] [--tag v0.130.0] [--dry-run]
    python scripts/ainet.py manifest [--tag v0.130.0]
    python scripts/ainet.py benchmark
"""

from __future__ import annotations

import argparse
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
import webbrowser
from pathlib import Path
from typing import List, Optional

ROOT_DIR = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = ROOT_DIR / "scripts"
AGENT_DIR = ROOT_DIR / "agent"
IS_WIN = os.name == "nt"

if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import format_beta_label, get_release_tag


def _resolve_python() -> str:
    """Prefer the repository virtualenv Python over the system interpreter."""
    candidates = [
        ROOT_DIR / ".venv" / ("Scripts/python.exe" if IS_WIN else "bin/python"),
        AGENT_DIR / ".venv" / ("Scripts/python.exe" if IS_WIN else "bin/python"),
    ]
    for cand in candidates:
        if cand.is_file():
            return str(cand)
    return sys.executable


def _run_script(script_name: str, extra_args: List[str]) -> int:
    py = _resolve_python()
    script_path = SCRIPTS_DIR / script_name
    if not script_path.is_file():
        print(f"[ERROR] Script not found: {script_path}", file=sys.stderr)
        return 1
    return subprocess.run([py, str(script_path), *extra_args], cwd=str(ROOT_DIR), check=False).returncode


def _open_browser_when_ready(port: int = 3000, url: str = "http://localhost:3000/?setup=1") -> None:
    def _wait() -> None:
        for _ in range(40):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.4):
                    webbrowser.open(url)
                    return
            except OSError:
                time.sleep(0.5)

    threading.Thread(target=_wait, name="ainet-browser-open", daemon=True).start()


def _configure_lan_firewall(ws_port: int = 8765, disc_port: int = 8766) -> None:
    if IS_WIN:
        rules = [
            ("AI NetController Daemon", "TCP", str(ws_port)),
            ("AI NetController Discovery", "UDP", str(disc_port)),
            ("AI NetController Web", "TCP", "3000"),
            ("AI NetController WoL", "UDP", "9"),
        ]
        for name, proto, port_str in rules:
            chk = subprocess.run(
                ["netsh", "advfirewall", "firewall", "show", "rule", f"name={name}"],
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            if chk.returncode != 0:
                subprocess.run(
                    [
                        "netsh",
                        "advfirewall",
                        "firewall",
                        "add",
                        "rule",
                        f"name={name}",
                        "dir=in",
                        "action=allow",
                        f"protocol={proto}",
                        f"localport={port_str}",
                        "profile=private",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
    elif shutil.which("ufw") and shutil.which("sudo"):
        status = subprocess.run(
            ["sudo", "-n", "ufw", "status"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if status.returncode == 0 and "Status: active" in status.stdout:
            for subnet in ("192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12"):
                for port_proto, comment in (
                    (f"{ws_port}/tcp", "AI NetController Daemon (LAN)"),
                    (f"{disc_port}/udp", "AI NetController Discovery (LAN)"),
                    ("3000/tcp", "AI NetController Web (LAN)"),
                ):
                    port_num, proto = port_proto.split("/")
                    subprocess.run(
                        [
                            "sudo",
                            "-n",
                            "ufw",
                            "allow",
                            "from",
                            subnet,
                            "to",
                            "any",
                            "port",
                            port_num,
                            "proto",
                            proto,
                            "comment",
                            comment,
                        ],
                        capture_output=True,
                        timeout=10,
                        check=False,
                    )


def cmd_start(args: argparse.Namespace) -> int:
    tag = get_release_tag()
    print("=" * 76)
    print(f"  AI NetController {tag} ({format_beta_label(tag)}) — Unified PC & Phone Launcher")
    print("=" * 76)

    py = _resolve_python()
    ws_port = args.port if args.port is not None else 8765
    if not (1 <= ws_port <= 65535):
        print(f"[ERROR] Invalid --port {ws_port}: must be between 1 and 65535.", file=sys.stderr)
        return 2

    npm_bin = shutil.which("npm.cmd" if IS_WIN else "npm")
    if not args.daemon_only and not npm_bin:
        print("[ERROR] Node.js / npm not found in PATH. Install Node.js 22+ LTS from https://nodejs.org/", file=sys.stderr)
        return 1

    # 1. Verify Python dependencies
    req_file = AGENT_DIR / "requirements.txt"
    if req_file.is_file():
        chk = subprocess.run(
            [py, "-c", "import websockets, psutil, mss, PIL, cryptography, numpy, zeroconf"],
            capture_output=True,
            check=False,
        )
        if chk.returncode != 0:
            print("[1/4] Installing Python dependencies (agent/requirements.txt)...")
            pip_res = subprocess.run([py, "-m", "pip", "install", "-r", str(req_file), "--quiet"], check=False)
            if pip_res.returncode != 0:
                print(
                    f"[ERROR] Failed to install Python dependencies from {req_file} (exit code {pip_res.returncode}).",
                    file=sys.stderr,
                )
                return pip_res.returncode
        else:
            print(f"[1/4] Python environment ready ({py}).")

    # 2. Private LAN firewall rules
    print(f"[2/4] Verifying Private LAN firewall rules (TCP {ws_port}, UDP 8766, TCP 3000, UDP 9)...")
    _configure_lan_firewall(ws_port=ws_port)

    # 3. Launch Host Agent Daemon
    daemon_env = os.environ.copy()
    daemon_env["PYTHONPATH"] = os.pathsep.join(
        [p for p in (str(ROOT_DIR), str(AGENT_DIR), daemon_env.get("PYTHONPATH", "")) if p]
    )
    daemon_cmd: Optional[List[str]] = None
    agent_py = AGENT_DIR / "agent.py"
    onedir_exe = AGENT_DIR / "dist" / "AI_NetController_HostAgent" / "AI_NetController_HostAgent.exe"
    standalone_exe = AGENT_DIR / "dist" / "AI_NetController_HostAgent_standalone.exe"

    if agent_py.is_file():
        daemon_cmd = [py, str(agent_py)]
    elif IS_WIN and onedir_exe.is_file():
        daemon_cmd = [str(onedir_exe)]
    elif IS_WIN and standalone_exe.is_file():
        daemon_cmd = [str(standalone_exe)]

    daemon_proc: Optional[subprocess.Popen] = None
    if daemon_cmd:
        if args.port is not None:
            daemon_cmd.extend(["--port", str(ws_port)])
        if args.headless:
            daemon_cmd.append("--headless")
        print(f"[3/4] Starting AI NetController Host Agent ({'headless' if args.headless else 'desktop'})...")
        daemon_proc = subprocess.Popen(daemon_cmd, cwd=str(ROOT_DIR), env=daemon_env)
    else:
        print("[!] Host Agent skipped: agent/agent.py and prebuilt executable unavailable.")

    try:
        if args.daemon_only:
            if daemon_proc is None:
                return 1
            print("[READY] Host Agent running. Press Ctrl+C to stop.")
            return daemon_proc.wait()

        # 4. Install node_modules if needed and start Web Console
        if not (ROOT_DIR / "node_modules").is_dir():
            print("[4/4] Installing Node.js dependencies (first-time setup)...")
            install_res = subprocess.run([npm_bin, "install"], cwd=str(ROOT_DIR), check=False)
            if install_res.returncode != 0:
                print("[ERROR] npm install failed.", file=sys.stderr)
                return install_res.returncode

        print("[4/4] Starting Web & Phone Controller Server on http://localhost:3000 ...")
        if not args.no_browser:
            _open_browser_when_ready(port=3000, url="http://localhost:3000/?setup=1")
        return subprocess.run([npm_bin, "run", "dev"], cwd=str(ROOT_DIR), check=False).returncode
    except KeyboardInterrupt:
        print("\n[*] Shutting down AI NetController...")
        return 0
    finally:
        if daemon_proc is not None and daemon_proc.poll() is None:
            daemon_proc.terminate()
            try:
                daemon_proc.wait(timeout=4.0)
            except subprocess.TimeoutExpired:
                daemon_proc.kill()


def cmd_build(args: argparse.Namespace, passthrough: List[str]) -> int:
    if args.apk and not args.exe and not args.all:
        apk_args: List[str] = []
        if args.fast:
            apk_args.append("--fast")
        if args.clean:
            apk_args.append("--clean")
        if args.debug:
            apk_args.append("--debug")
        if args.install:
            apk_args.append("--install")
        return _run_script("build_android_app.py", [*apk_args, *passthrough])

    rel_args: List[str] = []
    if args.exe and not args.apk and not args.all:
        rel_args.append("--exe-only")
    if args.fast:
        rel_args.append("--fast")
    if args.clean:
        rel_args.append("--clean")
    if args.onedir_only:
        rel_args.append("--onedir-only")
    if args.force:
        rel_args.append("--force")
    return _run_script("build_release_binaries.py", [*rel_args, *passthrough])


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        prog="ainet",
        description="AI NetController — Unified Cross-Platform Launcher, Builder & Release CLI",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_start = sub.add_parser("start", help="Launch Host Agent Daemon + Web & Phone Controller")
    p_start.add_argument("--headless", action="store_true", help="Run Host Agent without desktop GUI")
    p_start.add_argument("--daemon-only", action="store_true", help="Start only the Host Agent Daemon")
    p_start.add_argument("--no-browser", action="store_true", help="Do not auto-open the web browser")
    p_start.add_argument("--port", type=int, default=None, help="Override Host Agent WebSocket port")

    sub.add_parser("test", help="Provision environment, run tests, launch daemon & run live E2E probe")
    sub.add_parser("verify", help="Non-interactive headless self-test & live daemon E2E verification")

    p_build = sub.add_parser("build", help="Build Windows Host Agent (.EXE/.ZIP) and/or Android (.APK)")
    p_build.add_argument("--exe", action="store_true", help="Build Windows Host Agent .EXE & portable .ZIP")
    p_build.add_argument("--apk", action="store_true", help="Build native Flutter Android .APK(s)")
    p_build.add_argument("--all", action="store_true", help="Build all release artifacts (EXE + ZIP + APKs)")
    p_build.add_argument("--fast", action="store_true", help="Fast incremental build (arm64-only / skip Defender)")
    p_build.add_argument("--clean", action="store_true", help="Clean PyInstaller / Flutter caches first")
    p_build.add_argument("--onedir-only", action="store_true", help="Skip PyInstaller --onefile SFX packaging")
    p_build.add_argument("--debug", action="store_true", help="Build debug arm64-v8a APK (with --apk)")
    p_build.add_argument("--install", action="store_true", help="Install built APK via ADB (with --apk)")
    p_build.add_argument("--force", action="store_true", help="Force rebuild even when artifacts are fresh")

    sub.add_parser("publish", help="Publish SHA-256 verified release artifacts to GitHub / GitLab")
    sub.add_parser("manifest", help="Regenerate public/releases/<tag>/SHA256SUMS.txt & RELEASE_MANIFEST.json")
    sub.add_parser("sign", help="Authenticode-sign Windows Host Agent PE/MSIX binaries via agent/packaging.py")
    sub.add_parser("msix", help="Build and sign Windows MSIX package via agent/packaging.py")
    sub.add_parser("benchmark", help="Run Host Agent cryptographic & pipeline performance benchmarks")

    args, unknown = parser.parse_known_args(argv)

    if args.command == "start":
        if unknown:
            parser.error(f"Unrecognized arguments for start: {' '.join(unknown)}")
        return cmd_start(args)
    if args.command == "test":
        return _run_script("launch_and_test_daemon.py", unknown)
    if args.command == "verify":
        return _run_script("launch_and_test_daemon.py", ["--verify-only", *unknown])
    if args.command == "build":
        return cmd_build(args, unknown)
    if args.command == "publish":
        return _run_script("publish_release.py", unknown)
    if args.command == "manifest":
        return _run_script("update_release_manifest.py", unknown)
    if args.command in ("sign", "msix"):
        py = _resolve_python()
        pkg_script = AGENT_DIR / "packaging.py"
        return subprocess.run([py, str(pkg_script), args.command, *unknown], cwd=str(ROOT_DIR), check=False).returncode
    if args.command == "benchmark":
        return _run_script("measure_baseline.py", unknown)
    return 2


if __name__ == "__main__":
    sys.exit(main())
