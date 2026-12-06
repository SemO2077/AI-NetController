import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../common.dart';
import 'build_command.dart';

enum SuiteStatus { passed, failed, skipped }

class SuiteResult {
  const SuiteResult({
    required this.name,
    required this.status,
    required this.durationMs,
    required this.detail,
    this.exitCode = 0,
  });

  final String name;
  final SuiteStatus status;
  final int durationMs;
  final String detail;
  final int exitCode;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'status': status.name,
    'durationMs': durationMs,
    'exitCode': exitCode,
    'detail': detail,
  };
}

class SuiteSpec {
  const SuiteSpec({
    required this.name,
    required this.workingDir,
    required this.executable,
    required this.arguments,
    this.runInShell = false,
    this.skipReason,
  });

  final String name;
  final String workingDir;
  final String executable;
  final List<String> arguments;
  final bool runInShell;
  final String? skipReason;
}

String? _resolvePythonBin(Directory repoRoot) {
  final List<File> venvCands = <File>[
    File(
      p.join(
        repoRoot.path,
        '.venv',
        Platform.isWindows ? 'Scripts' : 'bin',
        Platform.isWindows ? 'python.exe' : 'python',
      ),
    ),
    File(
      p.join(
        repoRoot.path,
        'agent',
        '.venv',
        Platform.isWindows ? 'Scripts' : 'bin',
        Platform.isWindows ? 'python.exe' : 'python',
      ),
    ),
  ];
  for (final File f in venvCands) {
    if (f.existsSync()) return f.path;
  }
  return which('python') ?? which('python3');
}

/// Discovers runnable test suites across the repository.
List<SuiteSpec> discoverTestSuites(
  Directory repoRoot, {
  Set<String>? filter,
}) {
  final String dartBin = which('dart') ?? Platform.resolvedExecutable;
  final String? flutterBin = resolveFlutterBin(repoRoot);
  final String npmCmd = Platform.isWindows ? 'npm.cmd' : 'npm';
  final String? npmBin = which(npmCmd);
  final String? pyBin = _resolvePythonBin(repoRoot);
  final String? ctestBin = which('ctest');

  bool wanted(String id) => filter == null || filter.isEmpty || filter.contains(id);

  final List<SuiteSpec> specs = <SuiteSpec>[];

  if (wanted('core')) {
    final Directory dir = Directory(p.join(repoRoot.path, 'packages', 'ainet_core'));
    specs.add(
      SuiteSpec(
        name: 'core',
        workingDir: dir.path,
        executable: dartBin,
        arguments: const <String>['test'],
        skipReason: dir.existsSync() ? null : 'packages/ainet_core not found',
      ),
    );
  }

  if (wanted('cli')) {
    final Directory dir = Directory(p.join(repoRoot.path, 'packages', 'ainet_cli'));
    specs.add(
      SuiteSpec(
        name: 'cli',
        workingDir: dir.path,
        executable: dartBin,
        arguments: const <String>['test'],
        skipReason: dir.existsSync() ? null : 'packages/ainet_cli not found',
      ),
    );
  }

  if (wanted('host-daemon')) {
    final Directory dir = Directory(p.join(repoRoot.path, 'apps', 'host', 'daemon'));
    specs.add(
      SuiteSpec(
        name: 'host-daemon',
        workingDir: dir.path,
        executable: dartBin,
        arguments: const <String>['test'],
        skipReason: File(p.join(dir.path, 'pubspec.yaml')).existsSync()
            ? null
            : 'apps/host/daemon not present in workspace',
      ),
    );
  }

  if (wanted('host-ui')) {
    final Directory dir = Directory(p.join(repoRoot.path, 'apps', 'host', 'desktop_ui'));
    final bool exists = File(p.join(dir.path, 'pubspec.yaml')).existsSync();
    specs.add(
      SuiteSpec(
        name: 'host-ui',
        workingDir: dir.path,
        executable: flutterBin ?? 'flutter',
        arguments: const <String>['test', '--no-pub'],
        runInShell:
            Platform.isWindows && (flutterBin ?? '').toLowerCase().endsWith('.bat'),
        skipReason: !exists
            ? 'apps/host/desktop_ui not present in workspace'
            : (flutterBin == null ? 'flutter SDK not found' : null),
      ),
    );
  }

  if (wanted('mobile')) {
    final Directory dir = Directory(p.join(repoRoot.path, 'apps', 'mobile'));
    final bool exists = File(p.join(dir.path, 'pubspec.yaml')).existsSync();
    specs.add(
      SuiteSpec(
        name: 'mobile',
        workingDir: dir.path,
        executable: flutterBin ?? 'flutter',
        arguments: const <String>['test', '--no-pub'],
        runInShell:
            Platform.isWindows && (flutterBin ?? '').toLowerCase().endsWith('.bat'),
        skipReason: !exists
            ? 'apps/mobile not found'
            : (flutterBin == null ? 'flutter SDK not found' : null),
      ),
    );
  }

  if (wanted('web')) {
    final bool hasNodeModules =
        Directory(p.join(repoRoot.path, 'node_modules')).existsSync();
    specs.add(
      SuiteSpec(
        name: 'web',
        workingDir: repoRoot.path,
        executable: npmBin ?? npmCmd,
        arguments: const <String>['test'],
        runInShell: Platform.isWindows,
        skipReason: npmBin == null
            ? '$npmCmd not found in PATH'
            : (!hasNodeModules ? 'node_modules not installed' : null),
      ),
    );
  }

  if (wanted('native')) {
    for (final String nativeTarget in <String>['launcher_shim', 'ainet_native']) {
      final Directory buildDir = Directory(
        p.join(repoRoot.path, 'native', 'win', nativeTarget, 'build'),
      );
      specs.add(
        SuiteSpec(
          name: 'native:$nativeTarget',
          workingDir: buildDir.path,
          executable: ctestBin ?? 'ctest',
          arguments: const <String>['--output-on-failure'],
          skipReason: !buildDir.existsSync()
              ? 'native/win/$nativeTarget/build not built'
              : (ctestBin == null ? 'ctest not found in PATH' : null),
        ),
      );
    }
  }

  if (wanted('python')) {
    final File pipelineTests = File(
      p.join(repoRoot.path, 'scripts', 'test_release_pipeline.py'),
    );
    specs.add(
      SuiteSpec(
        name: 'python:release-pipeline',
        workingDir: repoRoot.path,
        executable: pyBin ?? 'python',
        arguments: const <String>['-m', 'unittest', 'scripts/test_release_pipeline.py', '-v'],
        skipReason: !pipelineTests.existsSync()
            ? 'scripts/test_release_pipeline.py not found'
            : (pyBin == null ? 'python interpreter not found' : null),
      ),
    );
  }

  return specs;
}

/// Runs discovered test suites and returns structured results.
Future<List<SuiteResult>> runTestSuites(
  List<SuiteSpec> specs, {
  BuildProcessRunner runner = defaultBuildProcessRunner,
  bool verbose = false,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final List<SuiteResult> results = <SuiteResult>[];

  for (final SuiteSpec spec in specs) {
    if (spec.skipReason != null) {
      results.add(
        SuiteResult(
          name: spec.name,
          status: SuiteStatus.skipped,
          durationMs: 0,
          detail: spec.skipReason!,
        ),
      );
      continue;
    }

    stdoutSink.writeln('[*] Running suite ${spec.name}...');
    final Stopwatch sw = Stopwatch()..start();
    try {
      final ProcessResult res = await runner(
        spec.executable,
        spec.arguments,
        workingDirectory: spec.workingDir,
        runInShell: spec.runInShell,
      );
      sw.stop();
      final String combined = '${res.stdout}\n${res.stderr}'.trim();
      if (verbose && combined.isNotEmpty) {
        stdoutSink.writeln(combined);
      }
      final String summaryLine = combined.isEmpty
          ? 'exit ${res.exitCode}'
          : combined
              .split(RegExp(r'\r?\n'))
              .where((String l) => l.trim().isNotEmpty)
              .last;
      results.add(
        SuiteResult(
          name: spec.name,
          status: res.exitCode == 0 ? SuiteStatus.passed : SuiteStatus.failed,
          durationMs: sw.elapsedMilliseconds,
          exitCode: res.exitCode,
          detail: summaryLine,
        ),
      );
    } catch (e) {
      sw.stop();
      results.add(
        SuiteResult(
          name: spec.name,
          status: SuiteStatus.failed,
          durationMs: sw.elapsedMilliseconds,
          exitCode: 1,
          detail: '$e',
        ),
      );
    }
  }

  return results;
}

class TestCommand extends Command<int> {
  TestCommand({
    this.processRunner = defaultBuildProcessRunner,
    this.out,
    this.err,
  }) {
    argParser
      ..addMultiOption(
        'suite',
        defaultsTo: const <String>['all'],
        help:
            'Suites to run: all, core, cli, host-daemon, host-ui, mobile, web, native, python.',
      )
      ..addFlag('verbose', abbr: 'v', negatable: false, help: 'Print full test output.')
      ..addFlag('json', negatable: false, help: 'Emit JSON summary.')
      ..addOption('root', help: 'Override repository root directory.');
  }

  final BuildProcessRunner processRunner;
  final StringSink? out;
  final StringSink? err;

  @override
  String get name => 'test';

  @override
  String get description =>
      'Run all repository test suites (Dart, Flutter, Web, Native CTest, Python) and summarize results.';

  @override
  Future<int> run() async {
    final StringSink stdoutSink = out ?? stdout;
    final StringSink stderrSink = err ?? stderr;
    try {
      final Directory repoRoot = resolveRepoRoot(argResults!['root'] as String?);
      final List<String> suiteArg = argResults!['suite'] as List<String>;
      final Set<String>? filter =
          suiteArg.contains('all') ? null : suiteArg.toSet();
      final bool asJson = argResults!['json'] as bool;
      final bool verbose = argResults!['verbose'] as bool;

      final List<SuiteSpec> specs = discoverTestSuites(repoRoot, filter: filter);
      final List<SuiteResult> results = await runTestSuites(
        specs,
        runner: processRunner,
        verbose: verbose,
        out: asJson ? StringBuffer() : stdoutSink,
      );

      final int passed =
          results.where((SuiteResult r) => r.status == SuiteStatus.passed).length;
      final int failed =
          results.where((SuiteResult r) => r.status == SuiteStatus.failed).length;
      final int skipped =
          results.where((SuiteResult r) => r.status == SuiteStatus.skipped).length;

      if (asJson) {
        stdoutSink.writeln(
          jsonEncode(<String, dynamic>{
            'ok': failed == 0,
            'passed': passed,
            'failed': failed,
            'skipped': skipped,
            'suites': results.map((SuiteResult r) => r.toJson()).toList(),
          }),
        );
      } else {
        stdoutSink.writeln('\n=== AI NetController Test Suite Summary ===');
        for (final SuiteResult r in results) {
          final String badge = switch (r.status) {
            SuiteStatus.passed => 'PASS',
            SuiteStatus.failed => 'FAIL',
            SuiteStatus.skipped => 'SKIP',
          };
          stdoutSink.writeln(
            '  [$badge] ${r.name.padRight(24)} (${r.durationMs} ms) - ${r.detail}',
          );
        }
        stdoutSink.writeln(
          'Totals: $passed passed, $failed failed, $skipped skipped.',
        );
      }
      return failed == 0 ? 0 : 1;
    } catch (e) {
      stderrSink.writeln('[ERROR] $e');
      return 2;
    }
  }
}
