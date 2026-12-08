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

    test('PKCS#8 PEM round-trip preserves Ed25519 seed and public key', () {
      final Uint8List seed = Ed25519Signer.generateSeed();
      final String pem = Ed25519Signer.encodePkcs8Pem(seed);
      final Uint8List parsed = Ed25519Signer.parsePrivateKeyBytes(
        Uint8List.fromList(utf8.encode(pem)),
      );
      expect(parsed, equals(seed));
      expect(
        Ed25519Signer.publicKeyFromSeed(parsed),
        equals(Ed25519Signer.publicKeyFromSeed(seed)),
      );
    });
  });

  group('Manifest canonical JSON & Ed25519 verification with ainet_core', () {
    test('Dart manifest + signature are deterministic and verify in ainet_core and ainet verify', () async {
      final Directory tmpDir =
          Directory.systemTemp.createTempSync('ainet_manifest_test_');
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

      final Directory fakeRootA = Directory(p.join(tmpDir.path, 'root_a'));
      final Directory fakeRootB = Directory(p.join(tmpDir.path, 'root_b'));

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

      for (final Directory r in <Directory>[fakeRootA, fakeRootB]) {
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

      // 1. Generate via Dart CLI on both identical fake roots
      final Map<String, dynamic> manifestA = await updateReleaseManifest(
        repoRoot: fakeRootA,
        relTag: relTag,
        androidCertSha256: fakeCertSha,
        ed25519KeyPath: keyFile,
        requireSignature: true,
        publishedAt: fixedPublishedAt,
        environment: const <String, String>{},
        out: StringBuffer(),
      );
      await updateReleaseManifest(
        repoRoot: fakeRootB,
        relTag: relTag,
        androidCertSha256: fakeCertSha,
        ed25519KeyPath: keyFile,
        requireSignature: true,
        publishedAt: fixedPublishedAt,
        environment: const <String, String>{},
        out: StringBuffer(),
      );

      expect(manifestA['schemaVersion'], 2);
      expect(manifestA['androidVersionCode'], 130000);
      expect(manifestA['androidCertSha256'], fakeCertSha);

      final Directory relDirA =
          Directory(p.join(fakeRootA.path, 'public', 'releases', relTag));
      final Directory relDirB =
          Directory(p.join(fakeRootB.path, 'public', 'releases', relTag));
      final File manifestFile =
          File(p.join(relDirA.path, 'RELEASE_MANIFEST.json'));
      final File sigFile =
          File(p.join(relDirA.path, 'RELEASE_MANIFEST.json.sig'));
      final File sumsFile = File(p.join(relDirA.path, 'SHA256SUMS.txt'));

      expect(manifestFile.existsSync(), isTrue);
      expect(sigFile.existsSync(), isTrue);
      expect(sumsFile.existsSync(), isTrue);

      // 2. Assert byte-for-byte reproducibility (RFC 8032 deterministic signing)
      expect(
        sumsFile.readAsBytesSync(),
        equals(File(p.join(relDirB.path, 'SHA256SUMS.txt')).readAsBytesSync()),
      );
      expect(
        manifestFile.readAsBytesSync(),
        equals(File(p.join(relDirB.path, 'RELEASE_MANIFEST.json')).readAsBytesSync()),
      );
      expect(
        sigFile.readAsBytesSync(),
        equals(File(p.join(relDirB.path, 'RELEASE_MANIFEST.json.sig')).readAsBytesSync()),
      );

      // 3. Verify Dart manifest + sig via `ainet_core` verifyAndParseManifest
      final ReleaseManifest verified = verifyAndParseManifest(
        rawManifestBytes: manifestFile.readAsBytesSync(),
        signatureB64: sigFile.readAsStringSync().trim(),
        publicKeyB64: pubB64,
        sourceMirror: 'local',
      );
      expect(verified.tag, relTag);
      expect(verified.artifacts.length, 3);

      // 4. Verify via `ainet verify` command
      final VerifyResult cliVerify = await verifyReleaseAndRepo(
        repoRoot: fakeRootA,
        tag: relTag,
        checkVersionSync: false,
        out: StringBuffer(),
        err: StringBuffer(),
      );
      expect(cliVerify.ok, isTrue, reason: '${cliVerify.errors}');

      // 5. Tamper manifest -> `ainet verify` must fail closed
      final Map<String, dynamic> tampered =
          Map<String, dynamic>.from(jsonDecode(manifestFile.readAsStringSync()) as Map);
      tampered['version'] = '0.999.9';
      manifestFile.writeAsStringSync('${prettyJsonEncode(tampered, sortKeys: true)}\n');

      final VerifyResult tamperedVerify = await verifyReleaseAndRepo(
        repoRoot: fakeRootA,
        tag: relTag,
        checkVersionSync: false,
        out: StringBuffer(),
        err: StringBuffer(),
      );
      expect(tamperedVerify.ok, isFalse);
    });
  });
}
