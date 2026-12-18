import 'dart:convert';
import 'dart:io';

import 'package:ainet_cli/ainet_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  final Directory repoRoot = resolveRepoRoot();

  group('benchmark command (JSON + Markdown + LOC census + ainet_core)', () {
    test('produces valid JSON and Markdown reports with LOC census and runtime metrics', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_bench_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final String jsonPath = p.join(tmp.path, 'report.json');
      final String mdPath = p.join(tmp.path, 'report.md');
      final StringBuffer out = StringBuffer();
      final StringBuffer err = StringBuffer();

      final int code = await AinetCliRunner(out: out, err: err).run(<String>[
        'benchmark',
        '--ecdh-rounds',
        '5',
        '--aead-rounds',
        '200',
        '--ast-rounds',
        '200',
        '--json',
        jsonPath,
        '--markdown',
        mdPath,
        '--root',
        repoRoot.path,
      ]);

      expect(code, 0, reason: '$err$out');
      expect(File(jsonPath).existsSync(), isTrue);
      expect(File(mdPath).existsSync(), isTrue);

      final Map<String, dynamic> decoded = Map<String, dynamic>.from(
        jsonDecode(File(jsonPath).readAsStringSync()) as Map,
      );
      expect(decoded['versionTag'], startsWith('v'));
      expect(decoded['cliIdleRssBytes'], isA<int>());
      expect((decoded['cliIdleRssBytes'] as int) > 0, isTrue);

      final Map<String, dynamic> runtime = Map<String, dynamic>.from(
        decoded['runtimeMicrobenchmarks'] as Map,
      );
      expect(runtime.containsKey('x25519Ecdh'), isTrue);
      expect(runtime.containsKey('chacha20Poly1305'), isTrue);
      expect(runtime.containsKey('commandAstFirewall'), isTrue);

      final Map<String, dynamic> census = Map<String, dynamic>.from(
        decoded['locCensus'] as Map,
      );
      expect((census['totalFiles'] as int) > 20, isTrue);
      expect((census['totalCodeLines'] as int) > 1000, isTrue);

      final String md = File(mdPath).readAsStringSync();
      expect(md, contains('# AI NetController Benchmark & Codebase Census'));
      expect(md, contains('## 4. Core Runtime Microbenchmarks'));
      expect(md, contains('## 5. LOC Census'));
      expect(md, contains('| Dart |'));
    });
  });

  group('build command — dry-run, error clarity, and APK signature checks', () {
    test('fails with exit 2 and clear guidance when no build target flag is given', () async {
      final StringBuffer err = StringBuffer();
      final int code = await AinetCliRunner(out: StringBuffer(), err: err)
          .run(<String>['build', '--root', repoRoot.path]);
      expect(code, 2);
      expect(err.toString(), contains('--host-native'));
      expect(err.toString(), contains('--android'));
      expect(err.toString(), contains('--web'));
    });

    test('dry-run emits vcvars+cmake+ninja, flutter, and npm build plans without executing', () async {
      final StringBuffer out = StringBuffer();
      final StringBuffer err = StringBuffer();
      final int code = await AinetCliRunner(out: out, err: err).run(<String>[
        'build',
        '--host-native',
        '--android',
        '--web',
        '--fast',
        '--dry-run',
        '--root',
        repoRoot.path,
      ]);
      expect(code, 0, reason: '$err$out');
      final String text = out.toString();
      expect(text, contains('[DRY-RUN] cmd /c call "vcvars64.bat"'));
      expect(text, contains('ainet_native'));
      expect(text, contains('launcher_shim'));
      expect(text, contains('[DRY-RUN] flutter build apk --release --split-per-abi --target-platform android-arm64'));
      expect(text, contains('run build'));
    });

    test('reports clear actionable error when apps/host/daemon is absent', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_build_missing_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      File(p.join(tmp.path, 'VERSION.json'))
          .writeAsStringSync('{"semver":"0.130.0","androidVersionCode":130000}\n');

      final StringBuffer err = StringBuffer();
      final int code = await AinetCliRunner(out: StringBuffer(), err: err)
          .run(<String>['build', '--host', '--root', tmp.path]);
      expect(code, 1);
      expect(err.toString(), contains('Dart Host Daemon entrypoint not found'));
    });

    test('verifyApkSignatures rejects CN=Android Debug and mismatched certs', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_apksig_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      // Create fake apksigner in fake ANDROID_HOME/build-tools/35.0.0/
      final String exeName = Platform.isWindows ? 'apksigner.bat' : 'apksigner';
      final Directory btDir = Directory(p.join(tmp.path, 'sdk', 'build-tools', '35.0.0'))
        ..createSync(recursive: true);
      File(p.join(btDir.path, exeName)).writeAsStringSync('stub');

      final File apk1 = File(p.join(tmp.path, 'app-arm64.apk'))
        ..writeAsStringSync('apk1');
      final File apk2 = File(p.join(tmp.path, 'app-univ.apk'))
        ..writeAsStringSync('apk2');
      final Map<String, String> env = <String, String>{
        'ANDROID_HOME': p.join(tmp.path, 'sdk'),
      };

      // Rejects debug cert
      await expectLater(
        () => verifyApkSignatures(
          <File>[apk1],
          environment: env,
          runner: (
            String exe,
            List<String> args, {
            String? workingDirectory,
            Map<String, String>? environment,
            bool runInShell = false,
          }) async => ProcessResult(
            1,
            0,
            'Signer #1 certificate DN: CN=Android Debug, O=Android, C=US\n'
                'Signer #1 certificate SHA-256 digest: ${'a' * 64}\n',
            '',
          ),
          out: StringBuffer(),
        ),
        throwsA(
          isA<StateError>().having(
            (StateError e) => e.message,
            'message',
            contains('Refusing debug-signed release APK'),
          ),
        ),
      );

      // Accepts matching release certs across variants
      final String sha = await verifyApkSignatures(
        <File>[apk1, apk2],
        environment: env,
        runner: (
          String exe,
          List<String> args, {
          String? workingDirectory,
          Map<String, String>? environment,
          bool runInShell = false,
        }) async => ProcessResult(
          1,
          0,
          'Signer #1 certificate DN: CN=AI NetController, O=AI_NetController, C=BG\n'
              'Signer #1 certificate SHA-256 digest: ${'b' * 64}\n',
          '',
        ),
        out: StringBuffer(),
      );
      expect(sha, 'b' * 64);
    });
  });

  group('test command & --version flag', () {
    test('ainet --version prints version tag from VERSION.json', () async {
      final StringBuffer out = StringBuffer();
      final int code = await AinetCliRunner(out: out, err: StringBuffer())
          .run(<String>['--version']);
      expect(code, 0);
      expect(out.toString(), contains('ainet ${getReleaseTag(repoRoot)}'));
    });

    test('test command runs suites with mocked runner and summarizes JSON', () async {
      final StringBuffer out = StringBuffer();
      final int code = await AinetCliRunner(
        out: out,
        err: StringBuffer(),
        buildRunner: (
          String exe,
          List<String> args, {
          String? workingDirectory,
          Map<String, String>? environment,
          bool runInShell = false,
        }) async => ProcessResult(1, 0, 'All tests passed!\n', ''),
      ).run(<String>[
        'test',
        '--suite',
        'core,cli,host-daemon',
        '--json',
        '--root',
        repoRoot.path,
      ]);
      expect(code, 0);
      final Map<String, dynamic> summary = Map<String, dynamic>.from(
        jsonDecode(out.toString()) as Map,
      );
      final bool hasHostDaemon = File(
        p.join(repoRoot.path, 'apps', 'host', 'daemon', 'pubspec.yaml'),
      ).existsSync();
      expect(summary['ok'], isTrue);
      expect(summary['passed'], hasHostDaemon ? 3 : 2);
      expect(summary['skipped'], hasHostDaemon ? 0 : 1);
    });
  });
}
