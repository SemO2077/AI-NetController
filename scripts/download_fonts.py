#!/usr/bin/env python3
"""
AI NetController - Offline Typography Downloader
Downloads self-hosted WOFF2 fonts from Google Fonts with strict host validation,
path-traversal defense, WOFF2 magic-header verification, and atomic file writes.
"""

from __future__ import annotations

import os
import re
import sys
import urllib.request
from pathlib import Path

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import atomic_write_bytes, atomic_write_text, validate_https_url

FONTS_DIR = ROOT_DIR / "apps" / "web" / "public" / "fonts"
FONT_CSS_URL = (
    "https://fonts.googleapis.com/css2?"
    "family=JetBrains+Mono:wght@400;600;700&"
    "family=Onest:wght@400;500;600;700;800&"
    "family=Plus+Jakarta+Sans:wght@500;600;700;800&display=swap"
)
ALLOWED_FONT_HOSTS = ("fonts.gstatic.com", "fonts.googleapis.com")
WANTED_SUBSETS = {"cyrillic", "cyrillic-ext", "latin", "latin-ext"}
HTTP_TIMEOUT_S = 30
MAX_CSS_BYTES = 2 * 1024 * 1024
MAX_FONT_BYTES = 5 * 1024 * 1024
WOFF2_MAGIC = b"wOF2"


def _safe_token(raw: str, fallback: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_-]+", "_", raw.strip()).strip("_")
    return cleaned[:48] if cleaned else fallback


def _download_bounded(url: str, max_bytes: int, headers: dict[str, str]) -> bytes:
    validate_https_url(url, ALLOWED_FONT_HOSTS)
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_S) as resp:
        final_url = resp.geturl()
        validate_https_url(final_url, ALLOWED_FONT_HOSTS)
        data = resp.read(max_bytes + 1)
        if len(data) > max_bytes:
            raise ValueError(f"Response from {url} exceeded {max_bytes} byte limit")
        return data


def main() -> None:
    FONTS_DIR.mkdir(parents=True, exist_ok=True)
    fonts_root = FONTS_DIR.resolve()

    css_bytes = _download_bounded(
        FONT_CSS_URL,
        MAX_CSS_BYTES,
        headers={
            "User-Agent": (
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                "AppleWebKit/537.36 (KHTML, like Gecko) "
                "Chrome/120.0.0.0 Safari/537.36"
            )
        },
    )
    css = css_bytes.decode("utf-8")

    pattern = re.compile(r"/\*\s*([^*]+?)\s*\*/\s*@font-face\s*\{([^}]+)\}", re.MULTILINE)
    blocks = pattern.findall(css)

    local_css_rules: list[str] = []
    downloaded = 0

    for subset, body in blocks:
        subset = subset.strip()
        if subset not in WANTED_SUBSETS:
            continue

        url_match = re.search(r"url\((https://[^)\s'\"]+\.woff2)\)", body)
        if not url_match:
            continue

        remote_url = url_match.group(1)
        validate_https_url(remote_url, ALLOWED_FONT_HOSTS)

        fam_match = re.search(r"font-family:\s*['\"]?([^'\";]+)['\"]?", body)
        weight_match = re.search(r"font-weight:\s*([^;]+);", body)
        style_match = re.search(r"font-style:\s*([^;]+);", body)

        family = _safe_token(fam_match.group(1) if fam_match else "Font", "Font")
        weight = _safe_token(weight_match.group(1) if weight_match else "400", "400")
        style = _safe_token(style_match.group(1) if style_match else "normal", "normal")
        safe_subset = _safe_token(subset, "latin")

        filename = f"{family}_{safe_subset}_{weight}_{style}.woff2"
        filepath = (fonts_root / filename).resolve()
        try:
            filepath.relative_to(fonts_root)
        except ValueError as exc:
            raise ValueError(f"Refusing path traversal filename: {filename!r}") from exc

        if not filepath.is_file() or filepath.stat().st_size < 4:
            print(f"Downloading {filename} from {remote_url}...")
            font_bytes = _download_bounded(remote_url, MAX_FONT_BYTES, headers={"User-Agent": "Mozilla/5.0"})
            if not font_bytes.startswith(WOFF2_MAGIC):
                raise ValueError(f"Downloaded file {filename} is not a valid WOFF2 binary (bad magic bytes)")
            atomic_write_bytes(filepath, font_bytes)
            downloaded += 1

        # Replace exact remote URL with relative path matching Vite base: './'
        new_body = body.replace(f"url({remote_url})", f'url("./fonts/{filename}")')
        local_css_rules.append(f"/* {subset} */\n@font-face {{\n{new_body.strip()}\n}}")

    if not local_css_rules:
        raise RuntimeError("No matching @font-face rules extracted from Google Fonts CSS.")

    css_content = (
        "/* Offline Self-Hosted Typography Engine for AI NetController */\n\n"
        + "\n\n".join(local_css_rules)
        + "\n"
    )
    public_fonts_css_path = ROOT_DIR / "apps" / "web" / "public" / "fonts.css"
    atomic_write_text(public_fonts_css_path, css_content)

    print(
        f"SUCCESS: Downloaded {downloaded} font files into {FONTS_DIR} "
        f"and created {public_fonts_css_path}"
    )


if __name__ == "__main__":
    main()
