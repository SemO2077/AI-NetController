import 'dart:convert';
import 'dart:io';

import 'package:ainet_cli/ainet_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  final Directory repoRoot = resolveRepoRoot();

  group('sign --setup-keys & manifest tamper verification', () {
    test('setupSigningKeys is idempotent and writes hardened keys.env', () async {
      final Directory tmpDir =
          Directory.systemTemp.createTempSync('ainet_keys_test_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final Directory keysDir = Directory(p.join(tmpDir.path, 'keys'));
      final bool hasPkiTool = findOpenSsl() != null || findKeytool() != null;

      final Map<String, String> first = await setupSigningKeys(
        repoRoot: repoRoot,
        keysDirOverride: keysDir,
        updateVersionJson: false,
        ed25519Only: !hasPkiTool,
      );
      final Map<String, String> second = await setupSigningKeys(
        repoRoot: repoRoot,
        keysDirOverride: keysDir,
        updateVersionJson: false,
        ed25519Only: !hasPkiTool,
      );

      expect(first['ed25519PubkeyB64'], isNotEmpty);
      expect(second['ed25519PubkeyB64'], equals(first['ed25519PubkeyB64']));
      expect(File(first['ed25519Key']!).existsSync(), isTrue);
      expect(File(first['ed25519PubFile']!).existsSync(), isTrue);
      expect(File(first['keysEnv']!).existsSync(), isTrue);

      final Map<String, String> loadedEnv = loadKeysEnv(keysDir);
      expect(
        loadedEnv['AI_MANIFEST_ED25519_PUBKEY_B64'],
        equals(first['ed25519PubkeyB64']),
      );

      if (hasPkiTool) {
        expect(File(first['androidKeystore']!).existsSync(), isTrue);
        expect(File(first['windowsPfx']!).existsSync(), isTrue);
        expect(first['androidCertSha256'], matches(kSha256HexRe));
        expect(second['androidCertSha256'], equals(first['androidCertSha256']));
        expect(
          loadedEnv['AI_ANDROID_CERT_SHA256'],
          equals(first['androidCertSha256']),
        );
      }
    });

    test('sign --manifest signs manifest and verify rejects tampered manifest', () async {
      final Directory tmpDir =
          Directory.systemTemp.createTempSync('ainet_sign_manifest_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final Directory keysDir = Directory(p.join(tmpDir.path, 'keys'));
      final Map<String, String> keys = await setupSigningKeys(
        repoRoot: tmpDir,
        keysDirOverride: keysDir,
        updateVersionJson: false,
        ed25519Only: true,
      );

      File(p.join(tmpDir.path, 'VERSION.json')).writeAsStringSync(
        '${prettyJsonEncode(<String, dynamic>{
          'semver': '0.130.0',
          'androidVersionCode': 130000,
          'releaseManifestEd25519PubkeyB64': keys['ed25519PubkeyB64'],
        })}\n',
      );

      final File manifestFile = File(p.join(tmpDir.path, 'RELEASE_MANIFEST.json'))
        ..writeAsStringSync(
          '${prettyJsonEncode(<String, dynamic>{
            'schemaVersion': 2,
            'version': '0.130.0',
            'tag': 'v0.130.0',
            'releaseName': 'AI NetController v0.130.0 (Beta 0.130.00)',
            'channel': 'beta',
            'protocolVersion': 3,
            'minCompatibleClient': '0.120.0',
            'minCompatibleAgent': '0.120.0',
            'androidVersionCode': 130000,
            'androidCertSha256': '',
            'publishedAt': '2026-12-06T00:00:00Z',
            'mirrors': <String, String>{},
            'artifacts': <Object>[],
          }, sortKeys: true)}\n',
        );

      final AinetCliRunner runner = AinetCliRunner(
        out: StringBuffer(),
        err: StringBuffer(),
      );
      final int signCode = await runner.run(<String>[
        'sign',
        '--manifest',
        manifestFile.path,
        '--ed25519-key',
        keys['ed25519Key']!,
        '--root',
        tmpDir.path,
      ]);
      expect(signCode, 0);
      expect(File('${manifestFile.path}.sig').existsSync(), isTrue);

      // Verify passes before tampering
      final StringBuffer verOut = StringBuffer();
      final int okCode = await AinetCliRunner(out: verOut, err: StringBuffer())
          .run(<String>[
        'verify',
        '--manifest',
        manifestFile.path,
        '--skip-version-sync',
        '--root',
        tmpDir.path,
      ]);
      expect(okCode, 0);
      expect(verOut.toString(), contains('manifest-signature: OK'));

      // Tamper manifest content -> verify MUST fail!
      final Map<String, dynamic> tampered =
          Map<String, dynamic>.from(jsonDecode(manifestFile.readAsStringSync()) as Map);
      tampered['version'] = '0.999.9';
      manifestFile.writeAsStringSync('${prettyJsonEncode(tampered, sortKeys: true)}\n');

      final StringBuffer failErr = StringBuffer();
      final int failCode = await AinetCliRunner(out: StringBuffer(), err: failErr)
          .run(<String>[
        'verify',
        '--manifest',
        manifestFile.path,
        '--skip-version-sync',
        '--root',
        tmpDir.path,
      ]);
      expect(failCode, 1);
      expect(failErr.toString(), contains('Ed25519 signature verification failed'));
    });
  });
}
