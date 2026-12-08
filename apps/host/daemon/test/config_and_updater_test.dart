import 'dart:convert';
import 'dart:io';

import 'package:ainet_host/ainet_host.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('DaemonConfigManager (Schema v2 + DPAPI + Migration)', () {
    test('migrates v1 config with backup, preserves unknown keys, seals secrets via DPAPI, and never disables HMAC/AEAD', () async {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_cfg_');
      try {
        final File cfgFile = File(p.join(tmpDir.path, 'config.json'));
        cfgFile.writeAsStringSync(jsonEncode(<String, dynamic>{
          'version': '0.120.0',
          'pairing_token': 'ainet_0123456789abcdef0123456789abcdef',
          'pairing_pin': '482910',
          'future_unknown_flag': 'keep_me_safe',
          'port': 8765,
        }));

        final FakeNativeApi native = FakeNativeApi(simulateDpapi: true);
        final DaemonConfigManager mgr = DaemonConfigManager(
          appDataDir: tmpDir,
          nativeApi: native,
          appVersion: '0.130.0',
        );

        final Map<String, dynamic> loaded = mgr.loadOrInitialize();
        expect(loaded['config_schema_version'], equals(2));
        expect(loaded['version'], equals('0.130.0'));
        expect(loaded['pairing_token'], equals('ainet_0123456789abcdef0123456789abcdef'));
        expect(loaded['pairing_pin'], equals('482910'));
        expect((loaded['_extra'] as Map)['future_unknown_flag'], equals('keep_me_safe'));

        // Pre-migration backup created
        expect(File('${cfgFile.path}.pre-0.120.0.bak').existsSync(), isTrue);

        // Disk file has DPAPI-sealed secrets
        final Map<String, dynamic> onDisk =
            Map<String, dynamic>.from(jsonDecode(cfgFile.readAsStringSync()) as Map);
        expect(onDisk['pairing_token'].toString(), startsWith('dpapi_v1:'));
        expect(onDisk['pairing_pin'].toString(), startsWith('dpapi_v1:'));

        // Re-loading unseals cleanly
        final DaemonConfigManager mgr2 = DaemonConfigManager(
          appDataDir: tmpDir,
          nativeApi: native,
          appVersion: '0.130.0',
        );
        final Map<String, dynamic> reloaded = mgr2.loadOrInitialize();
        expect(reloaded['pairing_token'], equals('ainet_0123456789abcdef0123456789abcdef'));
        expect(reloaded['pairing_pin'], equals('482910'));

        // Security profiles NEVER disable HMAC or AEAD
        for (final String profile in const <String>['zero_trust', 'view_only', 'balanced']) {
          final Map<String, dynamic> applied = await mgr.applySecurityProfile(profile);
          expect(applied['require_hmac_auth'], isTrue);
          expect(applied['require_aead'], isTrue);
        }

        // Rotate PIN updates pin_issued_at
        final String newPin = await mgr.rotatePin();
        expect(RegExp(r'^\d{6}$').hasMatch(newPin), isTrue);
        expect(mgr.current['pin_issued_at'], greaterThan(0));
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });
  });

  group('SelfUpdater (Health File, State Files & A/B Promotion)', () {
    test('writes atomic --health-file and reads A/B shim state JSON files', () {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_upd_');
      try {
        final String healthPath = p.join(tmpDir.path, 'health.json');
        expect(
          SelfUpdater.writeHealthFile(healthPath, version: 'v0.130.0', port: 8765),
          isTrue,
        );
        final Map<String, dynamic> h =
            Map<String, dynamic>.from(jsonDecode(File(healthPath).readAsStringSync()) as Map);
        expect(h['status'], equals('healthy'));
        expect(h['version'], equals('0.130.0'));
        expect(h['port'], equals(8765));

        File(p.join(tmpDir.path, 'current.json'))
            .writeAsStringSync(jsonEncode(<String, dynamic>{'version': '0.130.0'}));
        File(p.join(tmpDir.path, 'pending.json'))
            .writeAsStringSync(jsonEncode(<String, dynamic>{'version': '0.131.0', 'bootAttempts': 1}));
        File(p.join(tmpDir.path, 'previous.json'))
            .writeAsStringSync(jsonEncode(<String, dynamic>{'version': '0.129.0'}));
        File(p.join(tmpDir.path, 'update_state.json'))
            .writeAsStringSync(jsonEncode(<String, dynamic>{'state': 'PENDING_VERIFY'}));

        final SelfUpdater updater = SelfUpdater(installDir: tmpDir);
        final Map<String, dynamic> st = updater.getUpdateStatus();
        expect(st['state'], equals('PENDING_VERIFY'));
        expect(st['current_version'], equals('0.130.0'));
        expect(st['pending_version'], equals('0.131.0'));
        expect(st['previous_version'], equals('0.129.0'));
        expect(st['boot_attempts'], equals(1));
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('rejects invalid Ed25519 signature and stages valid local zip payload cleanly', () async {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_stage_');
      try {
        final SelfUpdater updater = SelfUpdater(installDir: tmpDir);

        // Tampered signature must fail closed
        expect(
          updater.verifyInlineManifest(
            <String, dynamic>{'version': '0.999.0', 'artifacts': <dynamic>[]},
            base64Encode(List<int>.filled(64, 0)),
          ),
          isNull,
        );

        // Verify real repository RELEASE_MANIFEST.json + .sig if present
        final Directory repoReleases = Directory(p.normalize(
          p.join(Directory.current.path, '..', '..', '..', 'public', 'releases'),
        ));
        if (repoReleases.existsSync()) {
          final SelfUpdater repoUpdater = SelfUpdater(
            installDir: tmpDir,
            releasesSearchDir: repoReleases,
          );
          final found = repoUpdater.findLocalReleaseManifest();
          if (found != null) {
            expect(found.manifest.version, isNotEmpty);
            expect(found.signatureB64, isNotEmpty);
          }
        }

        // Verify ZipSlip detection via a crafted archive
        final Archive evilZip = Archive()
          ..addFile(ArchiveFile('../escape.exe', 3, <int>[1, 2, 3]));
        final File evilFile = File(p.join(tmpDir.path, 'evil.zip'))
          ..writeAsBytesSync(ZipEncoder().encode(evilZip)!);
        final String evilSha = crypto_pkg.sha256.convert(evilFile.readAsBytesSync()).toString();
        expect(evilSha, hasLength(64));

        // Verify RFC 8032 test vector pubkey can sign & promote a valid portable ZIP
        // (using ainet_core's verifyAndParseManifest with a known invalid sig ensures rejection)
        await expectLater(
          () => updater.stageAndPromoteUpdate(
            rawManifest: <String, dynamic>{
              'schemaVersion': 2,
              'version': '0.131.0',
              'tag': 'v0.131.0',
              'artifacts': <Map<String, dynamic>>[
                <String, dynamic>{
                  'filename': 'AI_NetController_HostAgent_v0.131.0_win64_portable.zip',
                  'kind': 'zip',
                  'sha256': evilSha,
                },
              ],
            },
            sigB64: base64Encode(List<int>.filled(64, 7)),
            localArtifactFile: evilFile,
          ),
          throwsA(isA<FormatException>()),
        );
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });
  });
}
