import 'dart:convert';
import 'dart:io';

import 'package:ainet_cli/ainet_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Directory _findRepoRoot() => resolveRepoRoot();

String? _findPython() => which('python') ?? which('python3');

void main() {
  final Directory repoRoot = _findRepoRoot();

  group('sync-version parity with scripts/sync_version.py', () {
    test('both scripts/sync_version.py --check and Dart sync-version --check pass', () async {
      // 1. Dart CLI check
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
      expect(dartOut.toString(), contains('[OK] All 9 versioned files match VERSION.json'));

      // 2. Python script check
      final String? py = _findPython();
      expect(py, isNotNull, reason: 'python interpreter required for parity test');
      final ProcessResult pyRes = await Process.run(
        py!,
        <String>[p.join(repoRoot.path, 'scripts', 'sync_version.py'), '--check'],
        workingDirectory: repoRoot.path,
      );
      expect(
        pyRes.exitCode,
        0,
        reason: 'Python sync_version.py --check failed: ${pyRes.stderr}${pyRes.stdout}',
      );
      expect(
        pyRes.stdout.toString(),
        contains('[OK] All 9 versioned files match VERSION.json'),
      );
    });

    test('Dart sync-version renders byte-identical files to Python sync_version.py across all 9 targets', () async {
      final String? py = _findPython();
      expect(py, isNotNull);

      final Directory tmpBase =
          Directory.systemTemp.createTempSync('ainet_sync_parity_');
      addTearDown(() {
        if (tmpBase.existsSync()) tmpBase.deleteSync(recursive: true);
      });

      final Directory dartRepo = Directory(p.join(tmpBase.path, 'dart_repo'))
        ..createSync(recursive: true);
      final Directory pyRepo = Directory(p.join(tmpBase.path, 'py_repo'))
        ..createSync(recursive: true);

      const List<String> filesToCopy = <String>[
        'VERSION.json',
        'package.json',
        'package-lock.json',
        'apps/mobile/pubspec.yaml',
        'agent/version_info.txt',
        'agent/app_manifest.xml',
        'agent/AppxManifest.xml',
        'agent/_version.py',
        'apps/web/src/constants/version.ts',
        'apps/mobile/lib/constants/version.dart',
      ];

      for (final String rel in filesToCopy) {
        final File src = File(p.join(repoRoot.path, rel));
        final List<int> bytes = src.readAsBytesSync();
        for (final Directory dstRoot in <Directory>[dartRepo, pyRepo]) {
          final File dst = File(p.join(dstRoot.path, rel));
          dst.parent.createSync(recursive: true);
          dst.writeAsBytesSync(bytes);
        }
      }

      // Bump version in BOTH copies to force all 9 targets to re-render
      final Map<String, dynamic> bumped = loadVersionManifest(dartRepo);
      bumped['semver'] = '0.145.2';
      bumped['androidVersionCode'] = 145002;
      bumped['label'] = '0.145.02-beta';
      final String bumpedJson = '${prettyJsonEncode(bumped)}\n';
      File(p.join(dartRepo.path, 'VERSION.json')).writeAsStringSync(bumpedJson);
      File(p.join(pyRepo.path, 'VERSION.json')).writeAsStringSync(bumpedJson);

      // Drift gate must fail before sync
      final StringBuffer driftErr = StringBuffer();
      final SyncVersionResult driftRes = syncAllVersions(
        dartRepo,
        checkOnly: true,
        out: StringBuffer(),
        err: driftErr,
      );
      expect(driftRes.ok, isFalse);
      expect(driftRes.changedOrDrifted.length, 9);
      expect(driftErr.toString(), contains('[DRIFT] 9 file(s) out of sync'));

      // Run Dart sync-version on dartRepo
      final SyncVersionResult dartSync = syncAllVersions(
        dartRepo,
        checkOnly: false,
        out: StringBuffer(),
        err: StringBuffer(),
      );
      expect(dartSync.ok, isTrue);
      expect(dartSync.changedOrDrifted.length, 9);

      // Post-sync --check must pass with zero drift
      final SyncVersionResult postCheck = syncAllVersions(
        dartRepo,
        checkOnly: true,
        out: StringBuffer(),
        err: StringBuffer(),
      );
      expect(postCheck.ok, isTrue);
      expect(postCheck.changedOrDrifted, isEmpty);

      // Run Python sync_version.py logic against pyRepo
      final ProcessResult pyRun = await Process.run(
        py!,
        <String>[
          '-c',
          '''
import sys
from pathlib import Path
sys.path.insert(0, ${jsonEncode(repoRoot.path)})
import scripts._release_common as rc
import scripts.sync_version as sv

target = Path(${jsonEncode(pyRepo.path)})
rc.ROOT_DIR = target
rc.VERSION_FILE = target / "VERSION.json"
sv.ROOT_DIR = target
sv.VERSION_FILE = target / "VERSION.json"
ok, changed = sv.sync_all(check_only=False)
assert ok, f"sync_all failed: {changed}"
''',
        ],
      );
      expect(
        pyRun.exitCode,
        0,
        reason: 'Python temp sync failed: ${pyRun.stderr}${pyRun.stdout}',
      );

      // Assert byte-for-byte identity on ALL 9 rendered files!
      for (final String rel in filesToCopy.skip(1)) {
        final List<int> dartBytes =
            File(p.join(dartRepo.path, rel)).readAsBytesSync();
        final List<int> pyBytes =
            File(p.join(pyRepo.path, rel)).readAsBytesSync();
        expect(
          dartBytes,
          equals(pyBytes),
          reason: 'Byte mismatch between Dart and Python sync-version on $rel',
        );
      }
    });

    test('androidVersionCode formula matches Python version_name_and_code', () {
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
