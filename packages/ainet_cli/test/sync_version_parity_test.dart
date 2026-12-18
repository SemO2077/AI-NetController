import 'dart:io';

import 'package:ainet_cli/ainet_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Directory _findRepoRoot() => resolveRepoRoot();

void main() {
  final Directory repoRoot = _findRepoRoot();

  group('sync-version across all 5 repository targets', () {
    test('Dart sync-version --check passes on repo root', () async {
      final StringBuffer dartOut = StringBuffer();
      final StringBuffer dartErr = StringBuffer();
      final AinetCliRunner runner = AinetCliRunner(out: dartOut, err: dartErr);
      final int dartCode = await runner.run(<String>[
        'sync-version',
        '--check',
        '--root',
        repoRoot.path,
      ]);
      expect(
        dartCode,
        0,
        reason: 'Dart sync-version --check failed: $dartErr$dartOut',
      );
      expect(
        dartOut.toString(),
        contains('[OK] All 11 versioned files match VERSION.json'),
      );
    });

    test('Dart sync-version detects drift, updates all 5 targets, and verifies zero drift', () {
      final Directory tmpBase =
          Directory.systemTemp.createTempSync('ainet_sync_test_');
      addTearDown(() {
        if (tmpBase.existsSync()) tmpBase.deleteSync(recursive: true);
      });

      final Directory tempRepo = Directory(p.join(tmpBase.path, 'repo'))
        ..createSync(recursive: true);

      const List<String> filesToCopy = <String>[
        'VERSION.json',
        'package.json',
        'package-lock.json',
        'apps/mobile/pubspec.yaml',
        'apps/web/src/constants/version.ts',
        'apps/mobile/lib/constants/version.dart',
      ];

      for (final String rel in filesToCopy) {
        final File src = File(p.join(repoRoot.path, rel));
        final File dst = File(p.join(tempRepo.path, rel));
        dst.parent.createSync(recursive: true);
        dst.writeAsBytesSync(src.readAsBytesSync());
      }

      // Bump version in temp copy to force all 5 targets to re-render
      final Map<String, dynamic> bumped = loadVersionManifest(tempRepo);
      bumped['semver'] = '0.145.2';
      bumped['androidVersionCode'] = 145002;
      bumped['label'] = '0.145.02-beta';
      File(p.join(tempRepo.path, 'VERSION.json')).writeAsStringSync(
        '${prettyJsonEncode(bumped)}\n',
      );

      // Drift gate must fail before sync
      final StringBuffer driftErr = StringBuffer();
      final SyncVersionResult driftRes = syncAllVersions(
        tempRepo,
        checkOnly: true,
        out: StringBuffer(),
        err: driftErr,
      );
      expect(driftRes.ok, isFalse);
      expect(driftRes.totalTargets, 5);
      expect(driftRes.changedOrDrifted.length, 5);
      expect(driftErr.toString(), contains('[DRIFT] 5 file(s) out of sync'));

      // Run Dart sync-version on tempRepo
      final SyncVersionResult dartSync = syncAllVersions(
        tempRepo,
        checkOnly: false,
        out: StringBuffer(),
        err: StringBuffer(),
      );
      expect(dartSync.ok, isTrue);
      expect(dartSync.changedOrDrifted.length, 5);

      // Post-sync --check must pass with zero drift
      final SyncVersionResult postCheck = syncAllVersions(
        tempRepo,
        checkOnly: true,
        out: StringBuffer(),
        err: StringBuffer(),
      );
      expect(postCheck.ok, isTrue);
      expect(postCheck.changedOrDrifted, isEmpty);

      // Verify updated version strings in rendered files
      expect(
        File(p.join(tempRepo.path, 'apps/mobile/pubspec.yaml')).readAsStringSync(),
        contains('version: 0.145.2+145002'),
      );
      expect(
        File(p.join(tempRepo.path, 'apps/web/src/constants/version.ts')).readAsStringSync(),
        contains("export const APP_VERSION = '0.145.2';"),
      );
      expect(
        File(p.join(tempRepo.path, 'apps/mobile/lib/constants/version.dart')).readAsStringSync(),
        contains("const String kAppVersion = '0.145.2';"),
      );
    });

    test('androidVersionCode formula and beta label formatting are consistent', () {
      final ({String versionName, int versionCode}) v130 =
          versionNameAndCode('v0.130.0');
      expect(v130.versionName, '0.130.00-beta');
      expect(v130.versionCode, 130000);
      expect(versionNameAndCode('v0.120.10').versionCode, 120010);
      expect(versionNameAndCode('v1.20.0').versionCode, 1020000);
      expect(formatBetaLabel('v0.130.0'), 'Beta 0.130.00');
      expect(formatBetaLabel('v1.2.3'), 'v1.2.3');
    });
  });
}
