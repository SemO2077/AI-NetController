import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_cli/ainet_cli.dart';
import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/updater.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Uint8List _hexToBytes(String hex) {
  final Uint8List out = Uint8List(hex.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _bytesToHex(List<int> bytes) => bytes
    .map((int b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

void main() {
  final Directory repoRoot = resolveRepoRoot();
  final String? pyBin = which('python') ?? which('python3');

  group('Ed25519Signer RFC 8032 vectors & PEM codec', () {
    test('RFC 8032 Section 7.1 test vector 1 (empty message)', () {
      final Uint8List seed = _hexToBytes(
        '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
      );
      const String expectedPubHex =
          'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a';
      const String expectedSigHex =
          'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
          '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b';

      final Uint8List pub = Ed25519Signer.publicKeyFromSeed(seed);
      expect(_bytesToHex(pub), expectedPubHex);

      final Uint8List sig = Ed25519Signer.sign(
        seed: seed,
        message: Uint8List(0),
      );
      expect(_bytesToHex(sig), expectedSigHex);
      expect(
        Ed25519Verifier.verify(
          publicKey: pub,
          message: Uint8List(0),
          signature: sig,
        ),
        isTrue,
      );
    });

    test('RFC 8032 Section 7.1 test vector 2 (1-byte message 0x72)', () {
      final Uint8List seed = _hexToBytes(
        '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
      );
      const String expectedPubHex =
          '3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c';
      const String expectedSigHex =
          '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
          '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00';

      final Uint8List pub = Ed25519Signer.publicKeyFromSeed(seed);
      expect(_bytesToHex(pub), expectedPubHex);
      final Uint8List msg = Uint8List.fromList(<int>[0x72]);
      final Uint8List sig = Ed25519Signer.sign(seed: seed, message: msg);
      expect(_bytesToHex(sig), expectedSigHex);
      expect(
        Ed25519Verifier.verify(publicKey: pub, message: msg, signature: sig),
        isTrue,
      );
    });

    test('PKCS#8 PEM round-trip works in Dart and Python cryptography', () async {
      final Uint8List seed = Ed25519Signer.generateSeed();
      final String pem = Ed25519Signer.encodePkcs8Pem(seed);
      final Uint8List parsed = Ed25519Signer.parsePrivateKeyBytes(
        Uint8List.fromList(utf8.encode(pem)),
      );
      expect(parsed, equals(seed));

      final String pubB64 = base64Encode(Ed25519Signer.publicKeyFromSeed(seed));
      if (pyBin != null) {
        final ProcessResult res = await Process.run(
          pyBin,
          <String>[
            '-c',
            '''
import base64
from cryptography.hazmat.primitives import serialization
k = serialization.load_pem_private_key(${jsonEncode(pem)}.encode("ascii"), password=None)
pub = k.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
assert base64.b64encode(pub).decode("ascii") == ${jsonEncode(pubB64)}
print("OK")
''',
          ],
        );
        expect(res.exitCode, 0, reason: '${res.stderr}${res.stdout}');
        expect(res.stdout.toString().trim(), 'OK');
      }
    });
  });

  group('Manifest canonical JSON & Ed25519 parity with scripts/ and ainet_core', () {
    test('Dart manifest + signature are byte-identical to Python and verify in both ainet_core and Python', () async {
      final Directory tmpDir =
          Directory.systemTemp.createTempSync('ainet_manifest_parity_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final Uint8List seed = Ed25519Signer.generateSeed();
      final String pubB64 = base64Encode(Ed25519Signer.publicKeyFromSeed(seed));
      final File keyFile = File(p.join(tmpDir.path, 'release_manifest_ed25519.key'))
        ..writeAsStringSync(Ed25519Signer.encodePkcs8Pem(seed));

      const String relTag = 'v0.130.0';
      const String fixedPublishedAt = '2026-12-06T12:00:00+00:00';
      const String fakeCertSha =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

      // Prepare two identical fake repo roots (one for Dart, one for Python)
      final Directory dartFakeRoot = Directory(p.join(tmpDir.path, 'dart_root'));
      final Directory pyFakeRoot = Directory(p.join(tmpDir.path, 'py_root'));

      final Map<String, dynamic> versionJson = <String, dynamic>{
        'semver': '0.130.0',
        'label': '0.130.00-beta',
        'androidVersionCode': 130000,
        'protocolVersion': 3,
        'minCompatibleClient': '0.120.0',
        'minCompatibleAgent': '0.120.0',
        'channel': 'beta',
        'releaseManifestEd25519PubkeyB64': pubB64,
      };

      for (final Directory r in <Directory>[dartFakeRoot, pyFakeRoot]) {
        r.createSync(recursive: true);
        File(p.join(r.path, 'VERSION.json'))
            .writeAsStringSync('${prettyJsonEncode(versionJson)}\n');
        final Directory relDir =
            Directory(p.join(r.path, 'public', 'releases', relTag))
              ..createSync(recursive: true);
        File(p.join(relDir.path, 'AI_NetController_HostAgent_${relTag}_win64.exe'))
            .writeAsBytesSync(utf8.encode('MZ_EXE_PAYLOAD_TEST'));
        File(p.join(relDir.path, 'AI_NetController_${relTag}_arm64-v8a.apk'))
            .writeAsBytesSync(utf8.encode('PK_ARM64_APK_PAYLOAD'));
        File(p.join(relDir.path, 'AI_NetController_$relTag.apk'))
            .writeAsBytesSync(utf8.encode('PK_UNIVERSAL_APK_PAYLOAD'));
      }

      // 1. Generate via Dart CLI
      final Map<String, dynamic> dartManifest = await updateReleaseManifest(
        repoRoot: dartFakeRoot,
        relTag: relTag,
        androidCertSha256: fakeCertSha,
        ed25519KeyPath: keyFile,
        requireSignature: true,
        publishedAt: fixedPublishedAt,
        environment: const <String, String>{},
        out: StringBuffer(),
      );
      expect(dartManifest['schemaVersion'], 2);
      expect(dartManifest['androidVersionCode'], 130000);
      expect(dartManifest['androidCertSha256'], fakeCertSha);

      final Directory dartRelDir =
          Directory(p.join(dartFakeRoot.path, 'public', 'releases', relTag));
      final File dartManifestFile =
          File(p.join(dartRelDir.path, 'RELEASE_MANIFEST.json'));
      final File dartSigFile =
          File(p.join(dartRelDir.path, 'RELEASE_MANIFEST.json.sig'));
      final File dartSumsFile = File(p.join(dartRelDir.path, 'SHA256SUMS.txt'));

      expect(dartManifestFile.existsSync(), isTrue);
      expect(dartSigFile.existsSync(), isTrue);
      expect(dartSumsFile.existsSync(), isTrue);

      // 2. Verify Dart manifest + sig via `ainet_core` verifyAndParseManifest
      final ReleaseManifest verified = verifyAndParseManifest(
        rawManifestBytes: dartManifestFile.readAsBytesSync(),
        signatureB64: dartSigFile.readAsStringSync().trim(),
        publicKeyB64: pubB64,
        sourceMirror: 'local',
      );
      expect(verified.tag, relTag);
      expect(verified.artifacts.length, 3);

      // 3. Verify via `ainet verify` command
      final VerifyResult cliVerify = await verifyReleaseAndRepo(
        repoRoot: dartFakeRoot,
        tag: relTag,
        checkVersionSync: false,
        out: StringBuffer(),
        err: StringBuffer(),
      );
      expect(cliVerify.ok, isTrue, reason: '${cliVerify.errors}');

      // 4. Verify Dart canonical JSON + signature with Python scripts/update_release_manifest.py
      //    AND generate the same manifest with Python to assert byte-for-byte identity!
      expect(pyBin, isNotNull);
      final Directory pyRelDir =
          Directory(p.join(pyFakeRoot.path, 'public', 'releases', relTag));
      final ProcessResult pyRes = await Process.run(
        pyBin!,
        <String>[
          '-c',
          '''
import base64, json, os, sys
from pathlib import Path
from unittest import mock
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

sys.path.insert(0, ${jsonEncode(repoRoot.path)})
import scripts.update_release_manifest as urm

# Step A: Verify Dart-generated manifest + signature using Python canonical_manifest_bytes + cryptography
dart_rel = Path(${jsonEncode(dartRelDir.path)})
loaded = json.loads((dart_rel / "RELEASE_MANIFEST.json").read_text(encoding="utf-8"))
sig = base64.b64decode((dart_rel / "RELEASE_MANIFEST.json.sig").read_text(encoding="utf-8").strip())
pub = Ed25519PublicKey.from_public_bytes(base64.b64decode(${jsonEncode(pubB64)}))
pub.verify(sig, urm.canonical_manifest_bytes(loaded))

# Step B: Generate manifest in py_root with identical inputs
py_root = Path(${jsonEncode(pyFakeRoot.path)})
py_rel = Path(${jsonEncode(pyRelDir.path)})
with (
    mock.patch.object(urm, "ROOT_DIR", py_root),
    mock.patch.object(urm, "resolve_release_dir", return_value=py_rel),
    mock.patch.object(urm, "load_version_manifest", return_value=${jsonEncode(versionJson)}),
    mock.patch.dict(os.environ, {}, clear=True),
):
    urm.update_manifest(
        ${jsonEncode(relTag)},
        android_cert_sha256=${jsonEncode(fakeCertSha)},
        ed25519_key_path=Path(${jsonEncode(keyFile.path)}),
        require_signature=True,
        published_at=${jsonEncode(fixedPublishedAt)},
    )
print("PARITY_OK")
''',
        ],
      );
      expect(
        pyRes.exitCode,
        0,
        reason: 'Python manifest parity check failed: ${pyRes.stderr}${pyRes.stdout}',
      );
      expect(pyRes.stdout.toString(), contains('PARITY_OK'));

      // Assert byte-for-byte identity between Dart and Python outputs!
      expect(
        dartSumsFile.readAsBytesSync(),
        equals(File(p.join(pyRelDir.path, 'SHA256SUMS.txt')).readAsBytesSync()),
        reason: 'SHA256SUMS.txt must be byte-identical',
      );
      expect(
        dartManifestFile.readAsBytesSync(),
        equals(File(p.join(pyRelDir.path, 'RELEASE_MANIFEST.json')).readAsBytesSync()),
        reason: 'RELEASE_MANIFEST.json must be byte-identical',
      );
      expect(
        dartSigFile.readAsBytesSync(),
        equals(File(p.join(pyRelDir.path, 'RELEASE_MANIFEST.json.sig')).readAsBytesSync()),
        reason: 'RELEASE_MANIFEST.json.sig must be byte-identical (RFC 8032 deterministic)',
      );
    });
  });
}
