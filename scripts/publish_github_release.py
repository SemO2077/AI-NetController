#!/usr/bin/env python3
"""
AI NetController - GitHub Release Publisher
Creates/updates a GitHub Release and uploads verified standalone binaries via `gh` CLI
or Python stdlib `urllib.request` using `GITHUB_TOKEN` / `GH_TOKEN` / git credential helper.

Usage:
    python scripts/publish_github_release.py [--tag v0.120.0] [--repo SemO2077/AI-NetController] [--prerelease]
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Dict, Optional

REPO_DIR = Path(__file__).resolve().parent.parent
if str(REPO_DIR) not in sys.path:
    sys.path.insert(0, str(REPO_DIR))

from scripts._release_common import (
    GITHUB_REPO_RE,
    format_beta_label,
    get_release_tag,
    resolve_release_dir,
    validate_https_url,
    verify_release_checksums,
)


def get_github_token() -> Optional[str]:
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        return token.strip()
    try:
        res = subprocess.run(
            ["git", "credential", "fill"],
            input="protocol=https\nhost=github.com\n\n",
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if res.returncode == 0:
            for line in res.stdout.splitlines():
                if line.startswith("password="):
                    val = line.split("=", 1)[1].strip()
                    if val:
                        return val
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def _github_request(
    url: str,
    token: str,
    method: str = "GET",
    payload: Optional[Dict] = None,
    file_path: Optional[Path] = None,
    content_type: str = "application/json",
) -> Dict:
    validate_https_url(url, ("api.github.com", "uploads.github.com"))
    headers = {
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "User-Agent": f"AINetController-Release-Publisher/{get_release_tag().lstrip('v')}",
        "X-GitHub-Api-Version": "2022-11-28",
    }

    if file_path is not None:
        file_size = file_path.stat().st_size
        headers["Content-Type"] = content_type
        headers["Content-Length"] = str(file_size)
        with file_path.open("rb") as fh:
            req = urllib.request.Request(url, data=fh, headers=headers, method=method)
            with urllib.request.urlopen(req, timeout=300) as resp:
                body = resp.read().decode("utf-8")
                return json.loads(body) if body else {}

    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = content_type

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=180) as resp:
        body = resp.read().decode("utf-8")
        return json.loads(body) if body else {}


def main() -> None:
    parser = argparse.ArgumentParser(description="Publish AI NetController to GitHub Releases")
    parser.add_argument(
        "--repo",
        default=os.environ.get("GITHUB_REPOSITORY", "SemO2077/AI-NetController"),
        help="GitHub repo (owner/name)",
    )
    parser.add_argument("--tag", default=None, help="Target release tag (e.g. v0.120.0)")
    parser.add_argument("--title", default=None, help="Release title override")
    parser.add_argument("--prerelease", action="store_true", help="Mark GitHub release as prerelease (beta)")
    parser.add_argument("--skip-checksum-verify", action="store_true", help="Skip pre-upload SHA256SUMS.txt validation")
    parser.add_argument("--dry-run", action="store_true", help="Simulate release publication")
    args = parser.parse_args()

    if not GITHUB_REPO_RE.match(args.repo):
        print(f"[ERROR] Invalid GitHub repository slug: {args.repo!r}", file=sys.stderr)
        sys.exit(2)

    target_tag = args.tag or get_release_tag()
    try:
        release_dir = resolve_release_dir(target_tag)
    except ValueError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        sys.exit(2)

    if not release_dir.is_dir():
        print(f"[!] Release directory not found: {release_dir}", file=sys.stderr)
        sys.exit(1)

    release_title = args.title or f"AI NetController {target_tag} ({format_beta_label(target_tag)})"
    is_prerelease = bool(args.prerelease or "beta" in release_title.lower() or target_tag.startswith("v0."))

    artifacts = sorted(
        p
        for p in release_dir.iterdir()
        if p.is_file() and p.suffix.lower() in (".exe", ".apk", ".zip", ".msix", ".txt", ".json", ".sig")
    )
    if not artifacts:
        print(f"[!] No release artifacts found in {release_dir}", file=sys.stderr)
        sys.exit(1)

    if not args.skip_checksum_verify:
        ok, errs = verify_release_checksums(release_dir, [p.name for p in artifacts])
        if not ok:
            print("[ERROR] Release SHA-256 verification failed before publishing:", file=sys.stderr)
            for err in errs:
                print(f"  - {err}", file=sys.stderr)
            sys.exit(1)

    print(f"[*] Preparing GitHub Release for {target_tag} (Repo: {args.repo})...")
    print(f"[*] Verified {len(artifacts)} release artifacts in {release_dir}")

    notes_file = REPO_DIR / "PATCH_NOTES.md"
    if not notes_file.is_file():
        notes_file = release_dir / "PATCH_NOTES.md"
    notes_body = f"# {release_title}\n\nAI NetController {target_tag} binaries and checksums."
    if notes_file.is_file():
        notes_body = notes_file.read_text(encoding="utf-8")

    if args.dry_run:
        print(f"[DRY-RUN] Release Title: {release_title} (prerelease={is_prerelease})")
        for path in artifacts:
            print(f"[DRY-RUN] Artifact: {path.name} ({path.stat().st_size} bytes)")
        return

    # If gh CLI is available, check if release already exists and create or update cleanly
    gh_bin = shutil.which("gh")
    if gh_bin:
        print("[*] Using GitHub CLI (gh) to create/update release...")
        exists_res = subprocess.run(
            [gh_bin, "release", "view", target_tag, "--repo", args.repo],
            capture_output=True,
            text=True,
            check=False,
        )
        if exists_res.returncode == 0:
            edit_cmd = [gh_bin, "release", "edit", target_tag, "--repo", args.repo, "--title", release_title]
            edit_cmd.append(f"--prerelease={'true' if is_prerelease else 'false'}")
            if notes_file.is_file():
                edit_cmd.extend(["--notes-file", str(notes_file)])
            edit_res = subprocess.run(edit_cmd, check=False)
            up_res = subprocess.run(
                [gh_bin, "release", "upload", target_tag, *(str(p) for p in artifacts), "--repo", args.repo, "--clobber"],
                check=False,
            )
            if edit_res.returncode == 0 and up_res.returncode == 0:
                print(f"[SUCCESS] GitHub Release updated: https://github.com/{args.repo}/releases/tag/{target_tag}")
                return
        else:
            cmd = [
                gh_bin,
                "release",
                "create",
                target_tag,
                *(str(p) for p in artifacts),
                "--repo",
                args.repo,
                "--title",
                release_title,
            ]
            if is_prerelease:
                cmd.append("--prerelease")
            if notes_file.is_file():
                cmd.extend(["--notes-file", str(notes_file)])
            res = subprocess.run(cmd, check=False)
            if res.returncode == 0:
                print(f"[SUCCESS] GitHub Release created: https://github.com/{args.repo}/releases/tag/{target_tag}")
                return
        print("[WARN] gh CLI returned non-zero, falling back to GitHub REST API...")

    token = get_github_token()
    if not token:
        print("[!] No GitHub access token found in GITHUB_TOKEN/GH_TOKEN or git credential manager.", file=sys.stderr)
        sys.exit(1)

    api_base = f"https://api.github.com/repos/{args.repo}"
    release_obj: Optional[Dict] = None

    try:
        try:
            release_obj = _github_request(
                f"{api_base}/releases/tags/{urllib.parse.quote(target_tag, safe='')}",
                token,
            )
            print(f"[*] Existing GitHub Release #{release_obj['id']} found for {target_tag}; updating...")
            release_obj = _github_request(
                f"{api_base}/releases/{release_obj['id']}",
                token,
                method="PATCH",
                payload={
                    "tag_name": target_tag,
                    "name": release_title,
                    "body": notes_body,
                    "draft": False,
                    "prerelease": is_prerelease,
                },
            )
        except urllib.error.HTTPError as e:
            if e.code != 404:
                err_body = e.read().decode("utf-8", errors="ignore")
                print(f"[ERROR] GitHub API failed checking release {target_tag}: {e.code} {err_body}", file=sys.stderr)
                sys.exit(1)
            print(f"[*] Creating new GitHub Release for {target_tag}...")
            release_obj = _github_request(
                f"{api_base}/releases",
                token,
                method="POST",
                payload={
                    "tag_name": target_tag,
                    "name": release_title,
                    "body": notes_body,
                    "draft": False,
                    "prerelease": is_prerelease,
                },
            )

        existing_assets: Dict[str, int] = {
            a["name"]: a["id"] for a in release_obj.get("assets", []) if "name" in a and "id" in a
        }
        upload_base = str(release_obj.get("upload_url", "")).split("{", 1)[0]
        validate_https_url(upload_base, ("uploads.github.com",))

        for artifact_path in artifacts:
            fname = artifact_path.name
            if fname in existing_assets:
                asset_id = existing_assets[fname]
                print(f"[*] Replacing existing asset {fname} (id={asset_id})...")
                _github_request(f"{api_base}/releases/assets/{asset_id}", token, method="DELETE")

            size_mb = artifact_path.stat().st_size / (1024 * 1024)
            print(f"[*] Streaming upload {fname} ({size_mb:.2f} MB)...")
            upload_url = f"{upload_base}?name={urllib.parse.quote(fname, safe='')}"
            uploaded = _github_request(
                upload_url,
                token,
                method="POST",
                file_path=artifact_path,
                content_type="application/octet-stream",
            )
            print(f"    [OK] Uploaded -> {uploaded.get('browser_download_url', fname)}")

        print(f"[SUCCESS] GitHub Release published: {release_obj.get('html_url')}")
    except (urllib.error.URLError, TimeoutError, ValueError) as exc:
        print(f"[ERROR] GitHub release publication failed: {exc}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
