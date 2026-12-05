#!/usr/bin/env python3
"""
Unit tests for single-source versioning, persistent signing key setup,
schema-v2 Ed25519 manifest signing, and release script helpers.
"""

from __future__ import annotations

import base64
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from scripts._release_common import load_keys_env, version_name_and_code
from scripts.setup_signing_keys import setup_signing_keys
from scripts.sync_version import sync_all
from scripts.update_release_manifest import canonical_manifest_bytes, update_manifest


class TestReleasePipeline(unittest.TestCase):
    def test_monotonic_android_version_code(self):
        name, code = version_name_and_code("v0.130.0")
        self.assertEqual(name, "0.130.00-beta")
        self.assertEqual(code, 130000)

        _, c_0_120_10 = version_name_and_code("v0.120.10")
        _, c_0_130_0 = version_name_and_code("v0.130.0")
        _, c_1_20_0 = version_name_and_code("v1.20.0")
        self.assertLess(c_0_120_10, c_0_130_0)
        self.assertLess(c_0_130_0, c_1_20_0)

    def test_sync_version_check_passes(self):
        ok, drifted = sync_all(check_only=True)
        self.assertTrue(ok, f"Version drift detected: {drifted}")
        self.assertEqual(drifted, [])

    def test_setup_signing_keys_idempotent(self):
        with tempfile.TemporaryDirectory() as tmp:
            keys_dir = Path(tmp) / "keys"
            first = setup_signing_keys(keys_dir=keys_dir, update_version_json=False)
            second = setup_signing_keys(keys_dir=keys_dir, update_version_json=False)
            self.assertEqual(first["androidCertSha256"], second["androidCertSha256"])
            self.assertEqual(first["ed25519PubkeyB64"], second["ed25519PubkeyB64"])
            self.assertTrue(Path(first["androidKeystore"]).is_file())
            self.assertTrue(Path(first["windowsPfx"]).is_file())
            self.assertTrue(Path(first["ed25519Key"]).is_file())
            env_map = load_keys_env(keys_dir)
            self.assertEqual(env_map["AI_ANDROID_CERT_SHA256"], first["androidCertSha256"])
            self.assertEqual(env_map["AI_MANIFEST_ED25519_PUBKEY_B64"], first["ed25519PubkeyB64"])

    def test_schema_v2_manifest_and_ed25519_signature(self):
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            keys_dir = tmp_path / "keys"
            key_info = setup_signing_keys(keys_dir=keys_dir, update_version_json=False)

            fake_releases = tmp_path / "releases"
            rel_tag = "v0.130.0"
            rel_dir = fake_releases / rel_tag
            rel_dir.mkdir(parents=True)
            (rel_dir / f"AI_NetController_HostAgent_{rel_tag}_win64.exe").write_bytes(b"MZ_EXE_DATA")
            (rel_dir / f"AI_NetController_{rel_tag}_arm64-v8a.apk").write_bytes(b"PK_ARM64_APK")
            (rel_dir / f"AI_NetController_{rel_tag}.apk").write_bytes(b"PK_UNIV_APK")

            with (
                mock.patch("scripts.update_release_manifest.resolve_release_dir", return_value=rel_dir),
                mock.patch.dict(
                    os.environ,
                    {
                        "AI_KEYS_DIR": str(keys_dir),
                        "AI_ANDROID_CERT_SHA256": key_info["androidCertSha256"],
                    },
                    clear=False,
                ),
                mock.patch("scripts.update_release_manifest.load_version_manifest", return_value={
                    "semver": "0.130.0",
                    "channel": "beta",
                    "protocolVersion": 3,
                    "minCompatibleClient": "0.120.0",
                    "minCompatibleAgent": "0.120.0",
                    "androidVersionCode": 130000,
                    "releaseManifestEd25519PubkeyB64": key_info["ed25519PubkeyB64"],
                }),
            ):
                manifest = update_manifest(
                    rel_tag,
                    ed25519_key_path=Path(key_info["ed25519Key"]),
                    require_signature=True,
                )

            self.assertEqual(manifest["schemaVersion"], 2)
            self.assertEqual(manifest["version"], "0.130.0")
            self.assertEqual(manifest["protocolVersion"], 3)
            self.assertEqual(manifest["androidVersionCode"], 130000)
            self.assertEqual(manifest["androidCertSha256"], key_info["androidCertSha256"])
            self.assertIn("github", manifest["mirrors"])
            self.assertIn("gitlab", manifest["mirrors"])
            self.assertIn("local", manifest["mirrors"])
            abis = {a["filename"]: a["abi"] for a in manifest["artifacts"]}
            self.assertEqual(abis[f"AI_NetController_{rel_tag}_arm64-v8a.apk"], "arm64-v8a")
            self.assertEqual(abis[f"AI_NetController_{rel_tag}.apk"], "universal")

            sig_path = rel_dir / "RELEASE_MANIFEST.json.sig"
            self.assertTrue(sig_path.is_file())
            sig_bytes = base64.b64decode(sig_path.read_text(encoding="utf-8").strip())
            pub = Ed25519PublicKey.from_public_bytes(base64.b64decode(key_info["ed25519PubkeyB64"]))
            loaded_manifest = json.loads((rel_dir / "RELEASE_MANIFEST.json").read_text(encoding="utf-8"))
            pub.verify(sig_bytes, canonical_manifest_bytes(loaded_manifest))


if __name__ == "__main__":
    unittest.main()
