"""
AI NetController — Host-Side AI Companion Engine
================================================================================
Provides safe, authenticated, cross-platform PC introspection, verified app
discovery & launching, structured per-PC persistent memory (`ai_memory.json`),
and rich host health telemetry for `OP_AI_CONTROL` (opcode `0x0F`).

Security invariants:
- Never executes arbitrary shell strings when launching applications; uses
  `subprocess.Popen([executable, ...], shell=False)` exclusively against
  discovered or verified on-disk executable paths.
- URL launches are strictly allowlisted to `http://` and `https://` schemes
  with control-character rejection.
- Per-PC memory writes are atomic, schema-validated, bounded in size, and
  stored with user-only ACLs inside `daemon_config.get_config_dir()`.
================================================================================
"""

from __future__ import annotations

import heapq
import ipaddress
import json
import logging
import os
import platform
import re
import secrets
import shutil
import subprocess
import threading
import time
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlparse

try:
    import psutil
except ImportError:
    psutil = None

try:
    from daemon_config import get_config_dir, _restrict_file_permissions
except (ImportError, ModuleNotFoundError):
    try:
        from agent.daemon_config import get_config_dir, _restrict_file_permissions
    except (ImportError, ModuleNotFoundError):
        def get_config_dir() -> str:
            base = os.path.join(os.path.expanduser("~"), ".ai_netcontroller")
            os.makedirs(base, exist_ok=True)
            return base

        def _restrict_file_permissions(path: str, is_dir: bool = False) -> None:
            try:
                os.chmod(path, 0o700 if is_dir else 0o600)
            except Exception:
                pass

logger = logging.getLogger("AI_Host_Companion")

IS_WINDOWS = platform.system() == "Windows"
IS_MACOS = platform.system() == "Darwin"
IS_LINUX = platform.system() == "Linux"

_MEMORY_LOCK = threading.RLock()
_VALID_CATEGORIES = ("browser", "editor", "terminal", "media", "communication", "utility")
_MAX_FACTS = 200
_MAX_SESSION_RULES = 100
_MAX_ALIASES = 64
_MAX_FACT_LEN = 500
_APP_CACHE_LOCK = threading.RLock()
_APP_CACHE: Tuple[float, List[Dict[str, Any]]] = (0.0, [])
_APP_CACHE_TTL_SEC = 12.0


# =====================================================================
# CURATED CROSS-PLATFORM APP SIGNATURES (BROWSERS, EDITORS, TERMINALS, MEDIA)
# =====================================================================
_BROWSER_SPECS: List[Dict[str, Any]] = [
    {
        "id": "zen",
        "name": "Zen Browser",
        "win_exes": ["zen.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\Zen Browser\zen.exe",
            r"%LOCALAPPDATA%\Zen Browser\zen.exe",
            r"%LOCALAPPDATA%\Programs\Zen Browser\zen.exe",
            r"%LOCALAPPDATA%\zen\zen.exe",
            r"%PROGRAMFILES(X86)%\Zen Browser\zen.exe",
        ],
        "posix_bins": ["zen-browser", "zen"],
        "flatpak_ids": ["io.github.zen_browser.zen", "app.zen_browser.zen"],
        "mac_apps": ["Zen Browser.app", "Zen.app"],
    },
    {
        "id": "chrome",
        "name": "Google Chrome",
        "win_exes": ["chrome.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\Google\Chrome\Application\chrome.exe",
            r"%PROGRAMFILES(X86)%\Google\Chrome\Application\chrome.exe",
            r"%LOCALAPPDATA%\Google\Chrome\Application\chrome.exe",
        ],
        "posix_bins": ["google-chrome", "google-chrome-stable", "chrome"],
        "flatpak_ids": ["com.google.Chrome"],
        "mac_apps": ["Google Chrome.app"],
    },
    {
        "id": "firefox",
        "name": "Mozilla Firefox",
        "win_exes": ["firefox.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\Mozilla Firefox\firefox.exe",
            r"%PROGRAMFILES(X86)%\Mozilla Firefox\firefox.exe",
            r"%LOCALAPPDATA%\Mozilla Firefox\firefox.exe",
        ],
        "posix_bins": ["firefox", "firefox-esr"],
        "flatpak_ids": ["org.mozilla.firefox"],
        "mac_apps": ["Firefox.app"],
    },
    {
        "id": "brave",
        "name": "Brave Browser",
        "win_exes": ["brave.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\BraveSoftware\Brave-Browser\Application\brave.exe",
            r"%PROGRAMFILES(X86)%\BraveSoftware\Brave-Browser\Application\brave.exe",
            r"%LOCALAPPDATA%\BraveSoftware\Brave-Browser\Application\brave.exe",
        ],
        "posix_bins": ["brave-browser", "brave"],
        "flatpak_ids": ["com.brave.Browser"],
        "mac_apps": ["Brave Browser.app"],
    },
    {
        "id": "edge",
        "name": "Microsoft Edge",
        "win_exes": ["msedge.exe"],
        "win_paths": [
            r"%PROGRAMFILES(X86)%\Microsoft\Edge\Application\msedge.exe",
            r"%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe",
            r"%LOCALAPPDATA%\Microsoft\Edge\Application\msedge.exe",
        ],
        "posix_bins": ["microsoft-edge", "microsoft-edge-stable"],
        "flatpak_ids": ["com.microsoft.Edge"],
        "mac_apps": ["Microsoft Edge.app"],
    },
    {
        "id": "vivaldi",
        "name": "Vivaldi",
        "win_exes": ["vivaldi.exe"],
        "win_paths": [
            r"%LOCALAPPDATA%\Vivaldi\Application\vivaldi.exe",
            r"%PROGRAMFILES%\Vivaldi\Application\vivaldi.exe",
        ],
        "posix_bins": ["vivaldi", "vivaldi-stable"],
        "flatpak_ids": ["com.vivaldi.Vivaldi"],
        "mac_apps": ["Vivaldi.app"],
    },
    {
        "id": "opera",
        "name": "Opera",
        "win_exes": ["opera.exe", "launcher.exe"],
        "win_paths": [
            r"%LOCALAPPDATA%\Programs\Opera\opera.exe",
            r"%LOCALAPPDATA%\Programs\Opera\launcher.exe",
            r"%PROGRAMFILES%\Opera\opera.exe",
        ],
        "posix_bins": ["opera"],
        "flatpak_ids": ["com.opera.Opera"],
        "mac_apps": ["Opera.app"],
    },
    {
        "id": "opera-gx",
        "name": "Opera GX",
        "win_exes": ["opera.exe"],
        "win_paths": [
            r"%LOCALAPPDATA%\Programs\Opera GX\opera.exe",
            r"%LOCALAPPDATA%\Programs\Opera GX\launcher.exe",
        ],
        "posix_bins": [],
        "flatpak_ids": [],
        "mac_apps": ["Opera GX.app"],
    },
    {
        "id": "arc",
        "name": "Arc Browser",
        "win_exes": ["Arc.exe"],
        "win_paths": [
            r"%LOCALAPPDATA%\Microsoft\WindowsApps\Arc.exe",
            r"%LOCALAPPDATA%\Programs\Arc\Arc.exe",
        ],
        "posix_bins": [],
        "flatpak_ids": [],
        "mac_apps": ["Arc.app"],
    },
    {
        "id": "librewolf",
        "name": "LibreWolf",
        "win_exes": ["librewolf.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\LibreWolf\librewolf.exe",
            r"%LOCALAPPDATA%\LibreWolf\librewolf.exe",
        ],
        "posix_bins": ["librewolf"],
        "flatpak_ids": ["io.gitlab.librewolf-community"],
        "mac_apps": ["LibreWolf.app"],
    },
    {
        "id": "floorp",
        "name": "Floorp",
        "win_exes": ["floorp.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\Ablaze Floorp\floorp.exe",
            r"%LOCALAPPDATA%\Ablaze Floorp\floorp.exe",
        ],
        "posix_bins": ["floorp"],
        "flatpak_ids": ["one.ablaze.floorp"],
        "mac_apps": ["Floorp.app"],
    },
    {
        "id": "waterfox",
        "name": "Waterfox",
        "win_exes": ["waterfox.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\Waterfox\waterfox.exe",
            r"%LOCALAPPDATA%\Waterfox\waterfox.exe",
        ],
        "posix_bins": ["waterfox"],
        "flatpak_ids": ["net.waterfox.waterfox"],
        "mac_apps": ["Waterfox.app"],
    },
    {
        "id": "chromium",
        "name": "Chromium",
        "win_exes": ["chromium.exe"],
        "win_paths": [
            r"%LOCALAPPDATA%\Chromium\Application\chrome.exe",
        ],
        "posix_bins": ["chromium", "chromium-browser"],
        "flatpak_ids": ["org.chromium.Chromium"],
        "mac_apps": ["Chromium.app"],
    },
]

_OTHER_APP_SPECS: List[Dict[str, Any]] = [
    # Editors / IDEs
    {
        "id": "vscode",
        "name": "Visual Studio Code",
        "category": "editor",
        "win_exes": ["Code.exe"],
        "win_paths": [
            r"%LOCALAPPDATA%\Programs\Microsoft VS Code\Code.exe",
            r"%PROGRAMFILES%\Microsoft VS Code\Code.exe",
        ],
        "posix_bins": ["code"],
        "mac_apps": ["Visual Studio Code.app"],
    },
    {
        "id": "cursor",
        "name": "Cursor",
        "category": "editor",
        "win_exes": ["Cursor.exe"],
        "win_paths": [
            r"%LOCALAPPDATA%\Programs\cursor\Cursor.exe",
            r"%LOCALAPPDATA%\Programs\Cursor\Cursor.exe",
        ],
        "posix_bins": ["cursor"],
        "mac_apps": ["Cursor.app"],
    },
    {
        "id": "windsurf",
        "name": "Windsurf",
        "category": "editor",
        "win_exes": ["Windsurf.exe"],
        "win_paths": [r"%LOCALAPPDATA%\Programs\Windsurf\Windsurf.exe"],
        "posix_bins": ["windsurf"],
        "mac_apps": ["Windsurf.app"],
    },
    {
        "id": "notepadpp",
        "name": "Notepad++",
        "category": "editor",
        "win_exes": ["notepad++.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\Notepad++\notepad++.exe",
            r"%PROGRAMFILES(X86)%\Notepad++\notepad++.exe",
        ],
        "posix_bins": [],
    },
    {
        "id": "notepad",
        "name": "Notepad",
        "category": "editor",
        "win_exes": ["notepad.exe"],
        "win_paths": [r"%WINDIR%\System32\notepad.exe"],
        "posix_bins": ["gedit", "kate", "mousepad"],
    },
    {
        "id": "sublime",
        "name": "Sublime Text",
        "category": "editor",
        "win_exes": ["sublime_text.exe"],
        "win_paths": [r"%PROGRAMFILES%\Sublime Text\sublime_text.exe"],
        "posix_bins": ["subl"],
        "mac_apps": ["Sublime Text.app"],
    },
    # Terminals
    {
        "id": "windows-terminal",
        "name": "Windows Terminal",
        "category": "terminal",
        "win_exes": ["wt.exe"],
        "win_paths": [r"%LOCALAPPDATA%\Microsoft\WindowsApps\wt.exe"],
        "posix_bins": [],
    },
    {
        "id": "pwsh",
        "name": "PowerShell 7",
        "category": "terminal",
        "win_exes": ["pwsh.exe"],
        "win_paths": [r"%PROGRAMFILES%\PowerShell\7\pwsh.exe"],
        "posix_bins": ["pwsh"],
    },
    {
        "id": "powershell",
        "name": "Windows PowerShell",
        "category": "terminal",
        "win_exes": ["powershell.exe"],
        "win_paths": [r"%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe"],
        "posix_bins": [],
    },
    {
        "id": "cmd",
        "name": "Command Prompt",
        "category": "terminal",
        "win_exes": ["cmd.exe"],
        "win_paths": [r"%WINDIR%\System32\cmd.exe"],
        "posix_bins": [],
    },
    {
        "id": "gnome-terminal",
        "name": "GNOME Terminal",
        "category": "terminal",
        "win_exes": [],
        "win_paths": [],
        "posix_bins": ["gnome-terminal", "kgx", "konsole", "alacritty", "kitty", "wezterm", "xterm"],
    },
    # Media
    {
        "id": "spotify",
        "name": "Spotify",
        "category": "media",
        "win_exes": ["Spotify.exe"],
        "win_paths": [
            r"%APPDATA%\Spotify\Spotify.exe",
            r"%LOCALAPPDATA%\Microsoft\WindowsApps\Spotify.exe",
        ],
        "posix_bins": ["spotify"],
        "flatpak_ids": ["com.spotify.Client"],
        "mac_apps": ["Spotify.app"],
    },
    {
        "id": "vlc",
        "name": "VLC Media Player",
        "category": "media",
        "win_exes": ["vlc.exe"],
        "win_paths": [
            r"%PROGRAMFILES%\VideoLAN\VLC\vlc.exe",
            r"%PROGRAMFILES(X86)%\VideoLAN\VLC\vlc.exe",
        ],
        "posix_bins": ["vlc"],
        "flatpak_ids": ["org.videolan.VLC"],
        "mac_apps": ["VLC.app"],
    },
    # Communication / Utilities
    {
        "id": "discord",
        "name": "Discord",
        "category": "communication",
        "win_exes": ["Update.exe"],
        "win_paths": [r"%LOCALAPPDATA%\Discord\Update.exe"],
        "win_args": ["--processStart", "Discord.exe"],
        "posix_bins": ["discord"],
        "flatpak_ids": ["com.discordapp.Discord"],
        "mac_apps": ["Discord.app"],
    },
    {
        "id": "telegram",
        "name": "Telegram",
        "category": "communication",
        "win_exes": ["Telegram.exe"],
        "win_paths": [r"%APPDATA%\Telegram Desktop\Telegram.exe"],
        "posix_bins": ["telegram-desktop", "Telegram"],
        "flatpak_ids": ["org.telegram.desktop"],
        "mac_apps": ["Telegram.app"],
    },
    {
        "id": "steam",
        "name": "Steam",
        "category": "utility",
        "win_exes": ["steam.exe"],
        "win_paths": [
            r"%PROGRAMFILES(X86)%\Steam\steam.exe",
            r"%PROGRAMFILES%\Steam\steam.exe",
        ],
        "posix_bins": ["steam"],
        "flatpak_ids": ["com.valvesoftware.Steam"],
        "mac_apps": ["Steam.app"],
    },
    {
        "id": "obs",
        "name": "OBS Studio",
        "category": "media",
        "win_exes": ["obs64.exe"],
        "win_paths": [r"%PROGRAMFILES%\obs-studio\bin\64bit\obs64.exe"],
        "posix_bins": ["obs"],
        "flatpak_ids": ["com.obsproject.Studio"],
        "mac_apps": ["OBS.app"],
    },
    {
        "id": "explorer",
        "name": "File Explorer",
        "category": "utility",
        "win_exes": ["explorer.exe"],
        "win_paths": [r"%WINDIR%\explorer.exe"],
        "posix_bins": ["nautilus", "dolphin", "thunar", "nemo"],
    },
    {
        "id": "calculator",
        "name": "Calculator",
        "category": "utility",
        "win_exes": ["calc.exe"],
        "win_paths": [r"%WINDIR%\System32\calc.exe"],
        "posix_bins": ["gnome-calculator", "kcalc", "galculator"],
    },
    {
        "id": "taskmgr",
        "name": "Task Manager",
        "category": "utility",
        "win_exes": ["Taskmgr.exe"],
        "win_paths": [r"%WINDIR%\System32\Taskmgr.exe"],
        "posix_bins": ["gnome-system-monitor", "plasma-systemmonitor", "htop"],
    },
]


def _expand_win_path(template: str) -> str:
    return os.path.expandvars(template)


def _query_windows_app_paths(exe_names: List[str]) -> Optional[str]:
    """Queries HKCU / HKLM App Paths registry keys on Windows."""
    if not IS_WINDOWS or not exe_names:
        return None
    try:
        import winreg  # type: ignore
    except Exception:
        return None

    hives = (winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE)
    sub_base = r"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths"
    for exe in exe_names:
        for hive in hives:
            try:
                with winreg.OpenKey(hive, f"{sub_base}\\{exe}") as key:
                    val, _ = winreg.QueryValueEx(key, None)
                    if isinstance(val, str):
                        cleaned = os.path.expandvars(val.strip().strip('"'))
                        if cleaned and os.path.isfile(cleaned):
                            return cleaned
            except OSError:
                continue
    return None


def _query_windows_registered_browsers() -> List[Dict[str, Any]]:
    """Discovers browsers registered under Windows StartMenuInternet registry keys."""
    if not IS_WINDOWS:
        return []
    try:
        import winreg  # type: ignore
    except Exception:
        return []

    found: List[Dict[str, Any]] = []
    seen_exes: set[str] = set()
    hives = (winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE)
    for hive in hives:
        try:
            with winreg.OpenKey(hive, r"SOFTWARE\Clients\StartMenuInternet") as root:
                idx = 0
                while True:
                    try:
                        sub_name = winreg.EnumKey(root, idx)
                        idx += 1
                    except OSError:
                        break
                    try:
                        display_name = sub_name
                        with winreg.OpenKey(root, sub_name) as bk:
                            try:
                                val, _ = winreg.QueryValueEx(bk, None)
                                if isinstance(val, str) and val.strip():
                                    display_name = val.strip()
                            except OSError:
                                pass
                            with winreg.OpenKey(bk, r"shell\open\command") as cmd_key:
                                raw_cmd, _ = winreg.QueryValueEx(cmd_key, None)
                                if not isinstance(raw_cmd, str):
                                    continue
                                raw_cmd = raw_cmd.strip()
                                exe_path = ""
                                if raw_cmd.startswith('"'):
                                    end_q = raw_cmd.find('"', 1)
                                    if end_q > 1:
                                        exe_path = raw_cmd[1:end_q]
                                else:
                                    expanded_raw = os.path.expandvars(raw_cmd)
                                    if os.path.isfile(expanded_raw):
                                        exe_path = expanded_raw
                                    else:
                                        exe_match = re.match(r"^(.+?\.exe)(?:\s|$)", expanded_raw, re.IGNORECASE)
                                        exe_path = exe_match.group(1) if exe_match else raw_cmd.split(" ")[0]
                                exe_path = os.path.expandvars(exe_path.strip())
                                norm = os.path.normcase(os.path.abspath(exe_path)) if exe_path else ""
                                if exe_path and os.path.isfile(exe_path) and norm not in seen_exes:
                                    seen_exes.add(norm)
                                    slug = re.sub(r"[^a-z0-9]+", "-", display_name.lower()).strip("-") or "browser"
                                    found.append({
                                        "id": slug[:48],
                                        "name": display_name[:80],
                                        "category": "browser",
                                        "executable": exe_path,
                                        "args": [],
                                        "source": "windows_registry",
                                    })
                    except OSError:
                        continue
        except OSError:
            continue
    return found


def _has_flatpak_app(app_id: str) -> bool:
    if not IS_LINUX or not app_id or not shutil.which("flatpak"):
        return False
    for root in (
        "/var/lib/flatpak/app",
        os.path.expanduser("~/.local/share/flatpak/app"),
    ):
        if os.path.isdir(os.path.join(root, app_id)):
            return True
    return False


def _resolve_spec(spec: Dict[str, Any], category: str) -> Optional[Dict[str, Any]]:
    exe_path: Optional[str] = None
    launch_args: List[str] = []
    source = "path"

    if IS_WINDOWS:
        for tpl in spec.get("win_paths", []):
            candidate = _expand_win_path(tpl)
            if candidate and os.path.isfile(candidate):
                exe_path = candidate
                source = "standard_path"
                break
        if not exe_path:
            reg_path = _query_windows_app_paths(spec.get("win_exes", []))
            if reg_path:
                exe_path = reg_path
                source = "windows_app_paths"
        if not exe_path:
            for bin_name in spec.get("win_exes", []):
                # Avoid matching generic Update.exe on PATH
                if bin_name.lower() == "update.exe":
                    continue
                found = shutil.which(bin_name)
                if found and os.path.isfile(found):
                    exe_path = found
                    source = "env_path"
                    break
        if exe_path and spec.get("win_args"):
            launch_args = list(spec["win_args"])
    elif IS_MACOS:
        for app_bundle in spec.get("mac_apps", []):
            for root in ("/Applications", os.path.expanduser("~/Applications")):
                bundle_path = os.path.join(root, app_bundle)
                if os.path.isdir(bundle_path):
                    exe_path = "/usr/bin/open"
                    launch_args = ["-a", bundle_path]
                    source = "macos_bundle"
                    break
            if exe_path:
                break
        if not exe_path:
            for bin_name in spec.get("posix_bins", []):
                found = shutil.which(bin_name)
                if found:
                    exe_path = found
                    source = "env_path"
                    break
    else:
        for bin_name in spec.get("posix_bins", []):
            found = shutil.which(bin_name)
            if found:
                exe_path = found
                source = "env_path"
                break
        if not exe_path:
            for fp_id in spec.get("flatpak_ids", []):
                if _has_flatpak_app(fp_id):
                    exe_path = shutil.which("flatpak")
                    launch_args = ["run", fp_id]
                    source = "flatpak"
                    break

    if not exe_path:
        return None

    return {
        "id": spec["id"],
        "name": spec["name"],
        "category": category,
        "executable": exe_path,
        "args": launch_args,
        "source": source,
    }


def discover_installed_apps(
    category: Optional[str] = None,
    force_refresh: bool = False,
) -> List[Dict[str, Any]]:
    """
    Discovers installed browsers, editors, terminals, media players, and utilities
    on this PC cleanly without spawning shells. Cached for 12s for low latency.
    """
    global _APP_CACHE
    now = time.monotonic()
    with _APP_CACHE_LOCK:
        cached_ts, cached_apps = _APP_CACHE
        if not force_refresh and cached_ts > 0.0 and (now - cached_ts) < _APP_CACHE_TTL_SEC:
            apps = [dict(a) for a in cached_apps]
        else:
            apps = []
            seen_ids: set[str] = set()
            seen_exes: set[str] = set()

            def _add_app(entry: Optional[Dict[str, Any]]) -> None:
                if not entry:
                    return
                app_id = str(entry.get("id") or "").strip().lower()
                exe_key = os.path.normcase(os.path.abspath(entry["executable"])) if entry.get("executable") else ""
                if entry.get("args"):
                    exe_key = f"{exe_key}|{' '.join(entry['args'])}"
                if not app_id or app_id in seen_ids or (exe_key and exe_key in seen_exes):
                    return
                seen_ids.add(app_id)
                if exe_key:
                    seen_exes.add(exe_key)
                apps.append(entry)

            for spec in _BROWSER_SPECS:
                _add_app(_resolve_spec(spec, "browser"))
            for reg_browser in _query_windows_registered_browsers():
                # Avoid duplicate entries when a curated browser spec already matched the same executable
                _add_app(reg_browser)
            for spec in _OTHER_APP_SPECS:
                _add_app(_resolve_spec(spec, str(spec.get("category") or "utility")))

            _APP_CACHE = (now, [dict(a) for a in apps])

    if category:
        cat_clean = str(category).strip().lower()
        return [a for a in apps if a.get("category") == cat_clean]
    return apps


# =====================================================================
# STRUCTURED PER-PC PERSISTENT MEMORY STORE (`ai_memory.json`)
# =====================================================================
def get_memory_path() -> str:
    return os.path.join(get_config_dir(), "ai_memory.json")


def _default_memory() -> Dict[str, Any]:
    return {
        "version": 1,
        "host_name": platform.node() or "HOST-PC",
        "updated_at": int(time.time()),
        "defaults": {},
        "aliases": {},
        "facts": [],
        "session": [],
    }


def _sanitize_app_ref(raw: Any) -> Optional[Dict[str, Any]]:
    if isinstance(raw, str):
        clean = raw.strip()
        if not clean:
            return None
        return {"id": re.sub(r"[^a-z0-9._-]+", "-", clean.lower()).strip("-") or "app", "name": clean[:120], "executable": ""}
    if not isinstance(raw, dict):
        return None
    app_id = str(raw.get("id") or "").strip().lower()[:64]
    name = str(raw.get("name") or app_id or "").strip()[:120]
    executable = str(raw.get("executable") or "").strip()[:512]
    raw_args = raw.get("args")
    args = [str(a)[:200] for a in raw_args[:16]] if isinstance(raw_args, list) else []
    if not app_id and name:
        app_id = re.sub(r"[^a-z0-9._-]+", "-", name.lower()).strip("-")[:64]
    if not app_id and not name:
        return None
    return {
        "id": app_id or "app",
        "name": name or app_id,
        "executable": executable,
        "args": args,
    }


def _sanitize_string_list(raw: Any, limit: int) -> List[str]:
    if not isinstance(raw, list):
        return []
    out: List[str] = []
    seen: set[str] = set()
    for item in raw:
        text = str(item or "").strip()
        if not text or len(text) > _MAX_FACT_LEN:
            continue
        key = text.lower()
        if key in seen:
            continue
        seen.add(key)
        out.append(text)
        if len(out) >= limit:
            break
    return out


def _sanitize_memory_doc(raw: Any) -> Dict[str, Any]:
    base = _default_memory()
    if not isinstance(raw, dict):
        return base

    if isinstance(raw.get("host_name"), str) and raw["host_name"].strip():
        base["host_name"] = raw["host_name"].strip()[:120]

    ts = raw.get("updated_at")
    if isinstance(ts, (int, float)) and ts > 0:
        base["updated_at"] = int(ts)

    defaults_in = raw.get("defaults")
    if isinstance(defaults_in, dict):
        clean_defaults: Dict[str, Dict[str, Any]] = {}
        for cat, val in defaults_in.items():
            cat_key = re.sub(r"[^a-z0-9_-]+", "", str(cat or "").strip().lower())[:32]
            if not cat_key:
                continue
            ref = _sanitize_app_ref(val)
            if ref:
                clean_defaults[cat_key] = ref
            if len(clean_defaults) >= 32:
                break
        base["defaults"] = clean_defaults

    aliases_in = raw.get("aliases")
    if isinstance(aliases_in, dict):
        clean_aliases: Dict[str, Dict[str, Any]] = {}
        for alias, val in aliases_in.items():
            alias_key = re.sub(r"[^a-z0-9._ -]+", "", str(alias or "").strip().lower())[:48]
            if not alias_key:
                continue
            ref = _sanitize_app_ref(val)
            if ref:
                clean_aliases[alias_key] = ref
            if len(clean_aliases) >= _MAX_ALIASES:
                break
        base["aliases"] = clean_aliases

    facts_raw = raw.get("facts")
    if facts_raw is None and isinstance(raw.get("persistent"), list):
        facts_raw = raw.get("persistent")
    base["facts"] = _sanitize_string_list(facts_raw, _MAX_FACTS)
    base["session"] = _sanitize_string_list(raw.get("session"), _MAX_SESSION_RULES)
    return base


def load_host_memory() -> Dict[str, Any]:
    with _MEMORY_LOCK:
        mem_path = get_memory_path()
        if os.path.isfile(mem_path):
            try:
                with open(mem_path, "r", encoding="utf-8") as fh:
                    data = json.load(fh)
                return _sanitize_memory_doc(data)
            except Exception as exc:
                logger.warning("Failed reading host AI memory %s: %s", mem_path, exc)
        return _default_memory()


def save_host_memory(doc: Dict[str, Any]) -> Dict[str, Any]:
    with _MEMORY_LOCK:
        sanitized = _sanitize_memory_doc(doc)
        sanitized["updated_at"] = int(time.time())
        mem_path = get_memory_path()
        mem_dir = os.path.dirname(mem_path)
        tmp_path = f"{mem_path}.tmp.{secrets.token_hex(4)}"
        os.makedirs(mem_dir, exist_ok=True)
        _restrict_file_permissions(mem_dir, is_dir=True)
        try:
            if os.name != "nt":
                fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                try:
                    fh = os.fdopen(fd, "w", encoding="utf-8")
                except Exception:
                    os.close(fd)
                    raise
                with fh:
                    json.dump(sanitized, fh, indent=2, ensure_ascii=False)
                    fh.flush()
                    os.fsync(fh.fileno())
            else:
                with open(tmp_path, "w", encoding="utf-8") as fh:
                    json.dump(sanitized, fh, indent=2, ensure_ascii=False)
                    fh.flush()
                    os.fsync(fh.fileno())
            _restrict_file_permissions(tmp_path, is_dir=False)
            last_err: Optional[OSError] = None
            for attempt in range(5):
                try:
                    os.replace(tmp_path, mem_path)
                    _restrict_file_permissions(mem_path, is_dir=False)
                    last_err = None
                    break
                except OSError as exc:
                    last_err = exc
                    time.sleep(0.02 * (attempt + 1))
            if last_err is not None:
                raise last_err
        except Exception as exc:
            logger.error("Failed saving host AI memory: %s", exc)
            try:
                if os.path.exists(tmp_path):
                    os.remove(tmp_path)
            except OSError:
                pass
            raise
        return sanitized


def update_host_memory(patch: Dict[str, Any]) -> Dict[str, Any]:
    """
    Applies a structured update to this PC's persistent memory.
    Supported ops:
      - `op: "set_default", category, app`
      - `op: "clear_default", category`
      - `op: "add_fact", fact`
      - `op: "remove_fact", fact` (exact/substring match or integer `index`)
      - `op: "set_facts", facts: [...]`
      - `op: "set_session", session: [...]`
      - `op: "set_alias", alias, app`
      - `op: "remove_alias", alias`
      - `op: "replace"` or `"merge"` with full `{defaults, aliases, facts, session}`
    """
    with _MEMORY_LOCK:
        mem = load_host_memory()
        op = str(patch.get("op") or "merge").strip().lower()

        if op == "set_default":
            cat = re.sub(r"[^a-z0-9_-]+", "", str(patch.get("category") or "").strip().lower())
            app_ref = _sanitize_app_ref(patch.get("app"))
            if cat and app_ref:
                mem["defaults"][cat] = app_ref
        elif op == "clear_default":
            cat = re.sub(r"[^a-z0-9_-]+", "", str(patch.get("category") or "").strip().lower())
            if cat:
                mem["defaults"].pop(cat, None)
        elif op == "set_alias":
            alias = re.sub(r"[^a-z0-9._ -]+", "", str(patch.get("alias") or "").strip().lower())
            app_ref = _sanitize_app_ref(patch.get("app"))
            if alias and app_ref:
                mem["aliases"][alias] = app_ref
        elif op == "remove_alias":
            alias = re.sub(r"[^a-z0-9._ -]+", "", str(patch.get("alias") or "").strip().lower())
            if alias:
                mem["aliases"].pop(alias, None)
        elif op == "add_fact":
            fact = str(patch.get("fact") or "").strip()
            if fact and len(fact) <= _MAX_FACT_LEN:
                if not any(f.lower() == fact.lower() for f in mem["facts"]):
                    mem["facts"] = (mem["facts"] + [fact])[:_MAX_FACTS]
        elif op == "remove_fact":
            raw_idx = patch.get("index")
            if isinstance(raw_idx, int) and not isinstance(raw_idx, bool):
                idx = raw_idx
                if 0 <= idx < len(mem["facts"]):
                    mem["facts"].pop(idx)
            else:
                needle = str(patch.get("fact") or "").strip().lower()
                if needle:
                    mem["facts"] = [f for f in mem["facts"] if needle not in f.lower()]
        elif op == "set_facts":
            mem["facts"] = _sanitize_string_list(patch.get("facts") or patch.get("persistent"), _MAX_FACTS)
        elif op == "set_session":
            mem["session"] = _sanitize_string_list(patch.get("session"), _MAX_SESSION_RULES)
        elif op == "replace":
            mem = _sanitize_memory_doc(patch.get("memory") if isinstance(patch.get("memory"), dict) else patch)
        else:
            # Smart merge
            incoming = _sanitize_memory_doc(patch.get("memory") if isinstance(patch.get("memory"), dict) else patch)
            if isinstance(patch.get("defaults"), dict) or (isinstance(patch.get("memory"), dict) and "defaults" in patch["memory"]):
                mem["defaults"].update(incoming["defaults"])
            if isinstance(patch.get("aliases"), dict) or (isinstance(patch.get("memory"), dict) and "aliases" in patch["memory"]):
                mem["aliases"].update(incoming["aliases"])
            if "facts" in patch or "persistent" in patch or (isinstance(patch.get("memory"), dict) and ("facts" in patch["memory"] or "persistent" in patch["memory"])):
                mem["facts"] = _sanitize_string_list(mem["facts"] + incoming["facts"], _MAX_FACTS)
            if "session" in patch or (isinstance(patch.get("memory"), dict) and "session" in patch["memory"]):
                mem["session"] = incoming["session"]

        return save_host_memory(mem)


# =====================================================================
# SAFE VERIFIED APP & BROWSER LAUNCHER (ZERO SHELL EXECUTION)
# =====================================================================
_VALID_HOSTNAME_RE = re.compile(
    r"^(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$"
)


def _is_valid_url_host(hostname: Optional[str]) -> bool:
    if not hostname:
        return False
    if hostname.startswith("-"):
        return False
    try:
        ipaddress.ip_address(hostname)
        return True
    except ValueError:
        return bool(_VALID_HOSTNAME_RE.fullmatch(hostname))


def _validate_safe_url(raw_url: Optional[str]) -> Tuple[bool, str, str]:
    if not raw_url:
        return True, "", ""
    cleaned = str(raw_url).strip()
    if not cleaned:
        return True, "", ""
    if len(cleaned) > 2048:
        return False, "", "URL exceeds 2048 character limit"
    if any(ord(ch) < 32 or ord(ch) == 127 or ch.isspace() for ch in cleaned):
        return False, "", "URL contains disallowed control or whitespace characters"
    if cleaned.startswith("-"):
        return False, "", "URL must not start with a CLI flag prefix"
    scheme_match = re.match(r"^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$", cleaned)
    if scheme_match:
        scheme_lower = scheme_match.group(1).lower()
        rest = scheme_match.group(2)
        if scheme_lower in ("http", "https") and rest.startswith("//"):
            pass
        elif re.match(r"^\d+(?:/.*)?$", rest):
            cleaned = f"https://{cleaned}"
        else:
            return False, "", "Only http:// and https:// URLs are permitted"
    else:
        cleaned = f"https://{cleaned}"
    parsed = urlparse(cleaned)
    if parsed.scheme.lower() not in ("http", "https") or not parsed.netloc:
        return False, "", "Only http:// and https:// URLs are permitted"
    if parsed.username is not None or parsed.password is not None:
        return False, "", "URLs with embedded credentials are not permitted"
    if not _is_valid_url_host(parsed.hostname):
        return False, "", "URL contains an invalid hostname"
    try:
        _ = parsed.port
    except ValueError:
        return False, "", "URL contains an invalid port"
    if len(cleaned) > 2048:
        return False, "", "URL exceeds 2048 character limit"
    return True, cleaned, ""


def _spawn_detached(argv: List[str]) -> Tuple[bool, Optional[int], str]:
    """Spawns a verified desktop application detached from the daemon process."""
    if not argv or not argv[0]:
        return False, None, "Missing executable path"
    try:
        kwargs: Dict[str, Any] = {
            "stdin": subprocess.DEVNULL,
            "stdout": subprocess.DEVNULL,
            "stderr": subprocess.DEVNULL,
            "close_fds": True,
        }
        if IS_WINDOWS:
            DETACHED_PROCESS = 0x00000008
            CREATE_NEW_PROCESS_GROUP = 0x00000200
            CREATE_BREAKAWAY_FROM_JOB = 0x01000000
            try:
                kwargs["creationflags"] = DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | CREATE_BREAKAWAY_FROM_JOB
                proc = subprocess.Popen(argv, **kwargs)
                return True, proc.pid, ""
            except OSError:
                kwargs["creationflags"] = DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP
                proc = subprocess.Popen(argv, **kwargs)
                return True, proc.pid, ""
        else:
            kwargs["start_new_session"] = True
            proc = subprocess.Popen(argv, **kwargs)
            return True, proc.pid, ""
    except Exception as exc:
        return False, None, str(exc)


def _match_discovered_app(
    apps: List[Dict[str, Any]],
    app_id: str = "",
    app_name: str = "",
    executable: str = "",
) -> Optional[Dict[str, Any]]:
    id_low = app_id.strip().lower()
    name_low = app_name.strip().lower()
    exe_norm = os.path.normcase(os.path.abspath(executable.strip())) if executable.strip() else ""

    for app in apps:
        if id_low and app["id"].lower() == id_low:
            return app
    for app in apps:
        if exe_norm and os.path.normcase(os.path.abspath(app["executable"])) == exe_norm:
            return app
    for app in apps:
        if name_low and app["name"].lower() == name_low:
            return app
    if name_low and len(name_low) >= 2:
        for app in apps:
            app_name_low = app["name"].lower()
            app_id_low = app["id"].lower()
            if name_low in app_name_low or bool(re.search(rf"(?<![a-z0-9]){re.escape(app_id_low)}(?![a-z0-9])", name_low)):
                return app
    return None


def launch_verified_app(
    *,
    category: Optional[str] = None,
    app_id: Optional[str] = None,
    app_name: Optional[str] = None,
    url: Optional[str] = None,
    remember: bool = False,
    dry_run: bool = False,
) -> Dict[str, Any]:
    """
    Resolves and launches a verified application or category default cleanly:
    - If `app_id` or `app_name` is explicitly given, finds that installed app
      (or saved alias), optionally saves it as default for `category` if `remember=True`,
      and launches ONLY that app.
    - If only `category` (e.g. `"browser"`) is given:
      1. Checks `ai_memory.json` `defaults[category]` first -> launches ONLY that default!
      2. Otherwise inspects installed apps in `category`:
         - 0 installed -> error
         - 1 installed -> launches it (and reports `auto_selected: True`)
         - 2+ installed -> returns `needs_choice: True` + full `choices` list so the
           AI Companion UI displays an inline Disambiguation Choice Card!
    """
    ok_url, safe_url, url_err = _validate_safe_url(url)
    if not ok_url:
        return {"ok": False, "error": url_err}

    cat = str(category or "").strip().lower()
    req_id = str(app_id or "").strip().lower()
    req_name = str(app_name or "").strip()

    all_apps = discover_installed_apps()
    mem = load_host_memory()

    chosen: Optional[Dict[str, Any]] = None
    used_default = False

    # 1. Explicit app_id / app_name / alias resolution
    if req_id or req_name:
        alias_key = (req_id or req_name).strip().lower()
        alias_ref = mem.get("aliases", {}).get(alias_key)
        if alias_ref:
            # Security invariant: aliases may ONLY resolve to a verified discovered app (never arbitrary unverified paths/args)
            chosen = _match_discovered_app(
                all_apps,
                app_id=alias_ref.get("id", ""),
                app_name=alias_ref.get("name", ""),
                executable=alias_ref.get("executable", ""),
            )
        if not chosen:
            pool = [a for a in all_apps if not cat or a["category"] == cat] or all_apps
            chosen = _match_discovered_app(pool, app_id=req_id, app_name=req_name)
        if not chosen:
            return {
                "ok": False,
                "error": f"Application '{req_name or req_id}' is not installed on this PC.",
                "available": [
                    {"id": a["id"], "name": a["name"], "category": a["category"]}
                    for a in (([a for a in all_apps if a["category"] == cat] if cat else all_apps)[:20])
                ],
            }
        if not cat:
            cat = str(chosen.get("category") or "utility")
    else:
        # 2. Category resolution (e.g. "browser", "editor", "terminal", "media")
        if not cat:
            cat = "browser" if safe_url else ""
        if not cat:
            return {"ok": False, "error": "Specify either an app_id/app_name or a category (e.g. 'browser')."}

        # 2a. Check host's persistent default first (must resolve to a verified discovered app)
        saved_def = mem.get("defaults", {}).get(cat)
        if saved_def:
            matched_def = _match_discovered_app(
                all_apps,
                app_id=saved_def.get("id", ""),
                app_name=saved_def.get("name", ""),
                executable=saved_def.get("executable", ""),
            )
            if matched_def:
                chosen = matched_def
                used_default = True

        # 2b. No valid default saved -> inspect installed candidates in category
        if not chosen:
            candidates = [a for a in all_apps if a["category"] == cat]
            if len(candidates) == 0:
                return {
                    "ok": False,
                    "error": f"No installed {cat} applications detected on this PC.",
                    "category": cat,
                }
            if len(candidates) > 1:
                return {
                    "ok": False,
                    "needs_choice": True,
                    "category": cat,
                    "url": safe_url or None,
                    "host_name": platform.node() or "HOST-PC",
                    "choices": [
                        {
                            "id": c["id"],
                            "name": c["name"],
                            "category": c["category"],
                            "executable": c["executable"],
                            "source": c.get("source", ""),
                        }
                        for c in candidates
                    ],
                    "message": f"Multiple {cat} apps are installed on this PC ({', '.join(c['name'] for c in candidates)}). Choose which one to open and remember as default.",
                }
            chosen = candidates[0]

    if safe_url and str(chosen.get("category") or "").lower() != "browser":
        return {
            "ok": False,
            "error": f"URLs can only be opened with a verified browser application, not '{chosen['name']}'.",
        }

    # Save default into per-PC persistent memory if requested (never mutate disk during dry_run)
    memory_saved = False
    if remember and not dry_run and cat and chosen:
        update_host_memory({
            "op": "set_default",
            "category": cat,
            "app": {
                "id": chosen["id"],
                "name": chosen["name"],
                "executable": chosen["executable"],
                "args": list(chosen.get("args") or []),
            },
        })
        memory_saved = True

    argv: List[str] = [chosen["executable"], *list(chosen.get("args") or [])]
    if safe_url:
        argv.append(safe_url)

    if dry_run:
        return {
            "ok": True,
            "dry_run": True,
            "category": cat,
            "app": {
                "id": chosen["id"],
                "name": chosen["name"],
                "executable": chosen["executable"],
            },
            "url": safe_url or None,
            "used_default": used_default,
            "memory_saved": memory_saved,
            "summary": f"Would launch {chosen['name']}" + (f" ({safe_url})" if safe_url else ""),
        }

    spawned, pid, err = _spawn_detached(argv)
    if not spawned:
        return {
            "ok": False,
            "error": f"Failed to launch {chosen['name']}: {err}",
            "app": {"id": chosen["id"], "name": chosen["name"]},
        }

    return {
        "ok": True,
        "pid": pid,
        "category": cat,
        "app": {
            "id": chosen["id"],
            "name": chosen["name"],
            "executable": chosen["executable"],
        },
        "url": safe_url or None,
        "used_default": used_default,
        "memory_saved": memory_saved,
        "summary": f"Launched {chosen['name']}"
        + (f" at {safe_url}" if safe_url else "")
        + (" (remembered default)" if used_default else (" (saved as default)" if memory_saved else "")),
    }


# =====================================================================
# HOST HEALTH & ANOMALY DIAGNOSTIC SNAPSHOT
# =====================================================================
def collect_host_health_snapshot() -> Dict[str, Any]:
    """Collects detailed live CPU, RAM, disk, battery, and top process health metrics."""
    snap: Dict[str, Any] = {
        "hostname": platform.node() or "HOST-PC",
        "os": f"{platform.system()} {platform.release()}",
        "arch": platform.machine(),
        "timestamp": int(time.time()),
        "anomalies": [],
    }
    if psutil is None:
        snap["note"] = "psutil unavailable; minimal health data returned"
        return snap

    try:
        # Prime both system-wide and per-process CPU counters across one 100ms window
        psutil.cpu_percent(interval=None)
        primed_procs: List[Any] = []
        for proc in psutil.process_iter(["pid", "name", "memory_percent"]):
            try:
                info = proc.info
                name = str(info.get("name") or "")
                if not name or name.lower() in ("system idle process", "idle"):
                    continue
                proc.cpu_percent(interval=None)
                primed_procs.append((proc, int(info.get("pid") or 0), name[:64], float(info.get("memory_percent") or 0.0)))
            except Exception:
                continue

        time.sleep(0.1)
        cpu_pct = float(psutil.cpu_percent(interval=None))
        vm = psutil.virtual_memory()
        disk_root = os.path.abspath(os.sep)
        du = psutil.disk_usage(disk_root)
        boot_ts = psutil.boot_time()
        uptime_sec = max(0, int(time.time() - boot_ts))

        snap.update({
            "cpu_percent": round(cpu_pct, 1),
            "cpu_cores": psutil.cpu_count(logical=True) or 1,
            "ram_percent": round(float(vm.percent), 1),
            "ram_used_gb": round((vm.total - vm.available) / (1024 ** 3), 2),
            "ram_total_gb": round(vm.total / (1024 ** 3), 2),
            "disk_percent": round(float(du.percent), 1),
            "disk_free_gb": round(du.free / (1024 ** 3), 2),
            "uptime_sec": uptime_sec,
        })

        try:
            batt = psutil.sensors_battery()
            if batt is not None:
                snap["battery_percent"] = round(float(batt.percent), 1)
                snap["power_plugged"] = bool(batt.power_plugged)
                if batt.percent < 20 and not batt.power_plugged:
                    snap["anomalies"].append(f"Low battery ({round(batt.percent)}%, unplugged)")
        except Exception:
            pass

        if cpu_pct >= 85.0:
            snap["anomalies"].append(f"High CPU load ({round(cpu_pct, 1)}%)")
        if vm.percent >= 88.0:
            snap["anomalies"].append(f"High memory pressure ({round(vm.percent, 1)}%)")
        if du.percent >= 90.0:
            snap["anomalies"].append(f"Low disk space ({round(du.percent, 1)}% used, {round(du.free / (1024 ** 3), 1)} GB free)")

        procs: List[Dict[str, Any]] = []
        for proc, pid, name, mem_pct in primed_procs:
            try:
                p_cpu = float(proc.cpu_percent(interval=None) or 0.0)
                procs.append({
                    "pid": pid,
                    "name": name,
                    "cpu_percent": round(p_cpu, 1),
                    "memory_percent": round(mem_pct, 1),
                })
            except Exception:
                continue

        snap["top_memory_processes"] = heapq.nlargest(5, procs, key=lambda p: p["memory_percent"])
        snap["top_cpu_processes"] = heapq.nlargest(5, procs, key=lambda p: p["cpu_percent"])
    except Exception as exc:
        snap["error"] = str(exc)

    return snap
