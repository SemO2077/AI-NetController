#!/usr/bin/env python3
"""
AI NetController - Release Publisher Dispatcher
Forwards release publishing calls to GitHub (default), GitLab, or both (`all`/`both`),
filtering platform-specific CLI flags so combined invocations never fail.

Usage:
    python scripts/publish_release.py [--tag v0.120.0] [--platform github|gitlab|all] [--dry-run]
"""

from __future__ import annotations

import os
import subprocess
import sys
from typing import List, Set

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
GITHUB_PUB = os.path.join(SCRIPT_DIR, "publish_github_release.py")
GITLAB_PUB = os.path.join(SCRIPT_DIR, "publish_gitlab_release.py")

GITHUB_ONLY_FLAGS: Set[str] = {"--prerelease"}
GITHUB_ONLY_VALUE_OPTS: Set[str] = {"--repo"}
GITLAB_ONLY_FLAGS: Set[str] = {"--packages-only"}
GITLAB_ONLY_VALUE_OPTS: Set[str] = {"--project", "--project-id", "--host"}


def _filter_args_for_platform(args: List[str], target: str) -> List[str]:
    drop_flags = GITLAB_ONLY_FLAGS if target == "github" else GITHUB_ONLY_FLAGS
    drop_value_opts = GITLAB_ONLY_VALUE_OPTS if target == "github" else GITHUB_ONLY_VALUE_OPTS
    out: List[str] = []
    i = 0
    while i < len(args):
        arg = args[i]
        if arg in drop_flags:
            i += 1
            continue
        if arg in drop_value_opts:
            i += 2
            continue
        if any(arg.startswith(f"{opt}=") for opt in drop_value_opts):
            i += 1
            continue
        out.append(arg)
        i += 1
    return out


def main() -> int:
    platform = "github"
    filtered_args: List[str] = []
    i = 1
    while i < len(sys.argv):
        arg = sys.argv[i]
        if arg == "--platform":
            if i + 1 >= len(sys.argv) or sys.argv[i + 1].startswith("-"):
                print("[!] Missing value for --platform. Choose from: github, gitlab, all, both.", file=sys.stderr)
                return 2
            platform = sys.argv[i + 1].lower()
            i += 2
            continue
        if arg.startswith("--platform="):
            platform = arg.split("=", 1)[1].lower()
            i += 1
            continue
        filtered_args.append(arg)
        i += 1

    if platform in ("all", "both"):
        targets = [("github", GITHUB_PUB), ("gitlab", GITLAB_PUB)]
    elif platform == "gitlab":
        targets = [("gitlab", GITLAB_PUB)]
    elif platform == "github":
        targets = [("github", GITHUB_PUB)]
    else:
        print(f"[!] Unsupported platform '{platform}'. Choose from: github, gitlab, all, both.", file=sys.stderr)
        return 2

    exit_code = 0
    for name, target_script in targets:
        print(f"[*] Dispatching release publisher for platform: {name}", flush=True)
        plat_args = _filter_args_for_platform(filtered_args, name)
        rc = subprocess.run([sys.executable, target_script, *plat_args], check=False).returncode
        if rc != 0:
            print(f"[!] Release publisher failed for platform '{name}' (exit code {rc}).", flush=True)
            exit_code = rc

    return exit_code


if __name__ == "__main__":
    sys.exit(main())
