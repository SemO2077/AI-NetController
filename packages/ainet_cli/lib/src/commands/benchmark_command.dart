import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/security.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../common.dart';

const Set<String> _kSkipCensusDirs = <String>{
  '.git',
  '.dart_tool',
  '.gradle',
  '.idea',
  '.vs',
  '.venv',
  'venv',
  'node_modules',
  'build',
  'dist',
  '__pycache__',
  'android_native_build',
  '.cache',
};

const Map<String, String> _kExtLanguage = <String, String>{
  '.dart': 'Dart',
  '.cpp': 'C/C++',
  '.cc': 'C/C++',
  '.c': 'C/C++',
  '.hpp': 'C/C++',
  '.h': 'C/C++',
  '.ts': 'TypeScript',
  '.tsx': 'TypeScript',
  '.js': 'JavaScript',
  '.mjs': 'JavaScript',
  '.py': 'Python',
  '.kt': 'Kotlin',
  '.java': 'Java',
  '.cmake': 'CMake',
  '.yaml': 'YAML/Config',
  '.yml': 'YAML/Config',
};

/// LOC census stats for a single language.
class LanguageLocStats {
  LanguageLocStats({
    required this.language,
    this.files = 0,
    this.totalLines = 0,
    this.codeLines = 0,
  });

  final String language;
  int files;
  int totalLines;
  int codeLines;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'language': language,
    'files': files,
    'totalLines': totalLines,
    'codeLines': codeLines,
  };
}

/// Measured binary or bundle artifact entry.
class ArtifactSizeEntry {
  const ArtifactSizeEntry({
    required this.label,
    required this.relativePath,
    required this.bytes,
    required this.isDirectory,
  });

  final String label;
  final String relativePath;
  final int bytes;
  final bool isDirectory;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'label': label,
    'path': relativePath,
    'bytes': bytes,
    'formatted': formatSize(bytes),
    'isDirectory': isDirectory,
  };
}

/// Cold-start latency & idle RSS probe result for an executable.
class ProcessProbeResult {
  const ProcessProbeResult({
    required this.label,
    required this.path,
    required this.coldStartMs,
    required this.rssBytes,
    required this.rssSource,
    required this.exitCode,
  });

  final String label;
  final String path;
  final double coldStartMs;
  final int rssBytes;
  final String rssSource;
  final int exitCode;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'label': label,
    'path': path,
    'coldStartMs': double.parse(coldStartMs.toStringAsFixed(2)),
    'rssBytes': rssBytes,
    'rssMb': double.parse((rssBytes / (1024 * 1024)).toStringAsFixed(2)),
    'rssSource': rssSource,
    'exitCode': exitCode,
  };
}

/// Full benchmark & census report serializable to both JSON and Markdown.
class BenchmarkReport {
  const BenchmarkReport({
    required this.timestampUtc,
    required this.versionTag,
    required this.platform,
    required this.dartVersion,
    required this.cliRssBytes,
    required this.exeSizes,
    required this.bundleSizes,
    required this.processProbes,
    required this.runtimeMetrics,
    required this.locCensus,
    required this.totalFiles,
    required this.totalLines,
    required this.totalCodeLines,
  });

  final String timestampUtc;
  final String versionTag;
  final String platform;
  final String dartVersion;
  final int cliRssBytes;
  final List<ArtifactSizeEntry> exeSizes;
  final List<ArtifactSizeEntry> bundleSizes;
  final List<ProcessProbeResult> processProbes;
  final Map<String, dynamic> runtimeMetrics;
  final List<LanguageLocStats> locCensus;
  final int totalFiles;
  final int totalLines;
  final int totalCodeLines;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'timestampUtc': timestampUtc,
    'versionTag': versionTag,
    'platform': platform,
    'dartVersion': dartVersion,
    'cliIdleRssBytes': cliRssBytes,
    'cliIdleRssMb': double.parse((cliRssBytes / (1024 * 1024)).toStringAsFixed(2)),
    'exeSizes': exeSizes.map((ArtifactSizeEntry e) => e.toJson()).toList(),
    'bundleSizes': bundleSizes.map((ArtifactSizeEntry e) => e.toJson()).toList(),
    'processProbes':
        processProbes.map((ProcessProbeResult e) => e.toJson()).toList(),
    'runtimeMicrobenchmarks': runtimeMetrics,
    'locCensus': <String, dynamic>{
      'totalFiles': totalFiles,
      'totalLines': totalLines,
      'totalCodeLines': totalCodeLines,
      'byLanguage': locCensus.map((LanguageLocStats l) => l.toJson()).toList(),
    },
  };

  String toMarkdown() {
    final StringBuffer md = StringBuffer()
      ..writeln('# AI NetController Benchmark & Codebase Census')
      ..writeln()
      ..writeln('- **Version**: `$versionTag`')
      ..writeln('- **Timestamp (UTC)**: `$timestampUtc`')
      ..writeln('- **Platform**: `$platform`')
      ..writeln('- **Dart SDK**: `${dartVersion.split(' ').first}`')
      ..writeln(
        '- **CLI Process RSS**: `${(cliRssBytes / (1024 * 1024)).toStringAsFixed(2)} MB`',
      )
      ..writeln();

    md.writeln('## 1. Executable & Native Binary Sizes');
    md.writeln();
    if (exeSizes.isEmpty) {
      md.writeln('_No compiled executables found in workspace build/release directories._');
    } else {
      md.writeln('| Artifact | Path | Size | Bytes |');
      md.writeln('| :--- | :--- | ---: | ---: |');
      for (final ArtifactSizeEntry e in exeSizes) {
        md.writeln(
          '| ${e.label} | `${e.relativePath}` | ${formatSize(e.bytes)} | ${e.bytes} |',
        );
      }
    }
    md.writeln();

    md.writeln('## 2. Cold Start & Idle RSS Probes');
    md.writeln();
    if (processProbes.isEmpty) {
      md.writeln('_No target executables probed._');
    } else {
      md.writeln('| Target | Cold Start (ms) | RSS (MB) | Exit Code |');
      md.writeln('| :--- | ---: | ---: | ---: |');
      for (final ProcessProbeResult pr in processProbes) {
        md.writeln(
          '| ${pr.label} | ${pr.coldStartMs.toStringAsFixed(2)} | '
          '${(pr.rssBytes / (1024 * 1024)).toStringAsFixed(2)} | ${pr.exitCode} |',
        );
      }
    }
    md.writeln();

    md.writeln('## 3. Bundle Sizes');
    md.writeln();
    if (bundleSizes.isEmpty) {
      md.writeln('_No web/mobile/release bundles found._');
    } else {
      md.writeln('| Bundle | Path | Size | Bytes |');
      md.writeln('| :--- | :--- | ---: | ---: |');
      for (final ArtifactSizeEntry e in bundleSizes) {
        md.writeln(
          '| ${e.label} | `${e.relativePath}` | ${formatSize(e.bytes)} | ${e.bytes} |',
        );
      }
    }
    md.writeln();

    md.writeln('## 4. Core Runtime Microbenchmarks (`ainet_core`)');
    md.writeln();
    if (runtimeMetrics.isEmpty) {
      md.writeln('_Skipped (`--skip-runtime`)._');
    } else {
      md.writeln('| Operation | Rounds | Total (ms) | Throughput |');
      md.writeln('| :--- | ---: | ---: | ---: |');
      final Object? ecdh = runtimeMetrics['x25519Ecdh'];
      if (ecdh is Map) {
        md.writeln(
          "| X25519 ECDH (dual-party) | ${ecdh['rounds']} | ${ecdh['totalMs']} | ${ecdh['opsPerSec']} ops/s |",
        );
      }
      final Object? aead = runtimeMetrics['chacha20Poly1305'];
      if (aead is Map) {
        md.writeln(
          "| ChaCha20-Poly1305 AEAD | ${aead['rounds']} | ${aead['totalMs']} | ${aead['opsPerSec']} pkt/s |",
        );
      }
      final Object? ast = runtimeMetrics['commandAstFirewall'];
      if (ast is Map) {
        md.writeln(
          "| Command AST Firewall | ${ast['rounds']} | ${ast['totalMs']} | ${ast['opsPerSec']} chk/s |",
        );
      }
    }
    md.writeln();

    md.writeln('## 5. LOC Census');
    md.writeln();
    md.writeln('| Language | Files | Total Lines | Non-Blank Lines |');
    md.writeln('| :--- | ---: | ---: | ---: |');
    for (final LanguageLocStats l in locCensus) {
      md.writeln(
        '| ${l.language} | ${l.files} | ${l.totalLines} | ${l.codeLines} |',
      );
    }
    md.writeln(
      '| **Total** | **$totalFiles** | **$totalLines** | **$totalCodeLines** |',
    );
    md.writeln();

    return md.toString();
  }
}

int _dirSizeBytes(Directory dir) {
  int total = 0;
  for (final FileSystemEntity e in dir.listSync(recursive: true, followLinks: false)) {
    if (e is File) {
      try {
        total += e.lengthSync();
      } catch (_) {}
    }
  }
  return total;
}

/// Computes LOC census across repository source roots.
({
  List<LanguageLocStats> byLanguage,
  int totalFiles,
  int totalLines,
  int totalCodeLines,
}) computeLocCensus(Directory repoRoot) {
  final Map<String, LanguageLocStats> byLang = <String, LanguageLocStats>{};
  final List<String> roots = <String>['packages', 'apps', 'native', 'agent', 'scripts'];

  void walk(Directory dir) {
    List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false);
    } catch (_) {
      return;
    }
    for (final FileSystemEntity entity in entries) {
      final String name = p.basename(entity.path);
      if (entity is Directory) {
        if (_kSkipCensusDirs.contains(name)) continue;
        walk(entity);
      } else if (entity is File) {
        String ext = p.extension(name).toLowerCase();
        if (name == 'CMakeLists.txt') ext = '.cmake';
        final String? lang = _kExtLanguage[ext];
        if (lang == null) continue;
        try {
          final List<String> lines = entity.readAsLinesSync();
          int nonBlank = 0;
          for (final String l in lines) {
            if (l.trim().isNotEmpty) nonBlank++;
          }
          final LanguageLocStats stat = byLang.putIfAbsent(
            lang,
            () => LanguageLocStats(language: lang),
          );
          stat.files++;
          stat.totalLines += lines.length;
          stat.codeLines += nonBlank;
        } catch (_) {
          // Skip binary or non-UTF8 files
        }
      }
    }
  }

  for (final String r in roots) {
    final Directory d = Directory(p.join(repoRoot.path, r));
    if (d.existsSync()) walk(d);
  }

  final List<LanguageLocStats> sorted = byLang.values.toList()
    ..sort((LanguageLocStats a, LanguageLocStats b) => b.codeLines.compareTo(a.codeLines));

  int totalFiles = 0;
  int totalLines = 0;
  int totalCode = 0;
  for (final LanguageLocStats s in sorted) {
    totalFiles += s.files;
    totalLines += s.totalLines;
    totalCode += s.codeLines;
  }
  return (
    byLanguage: sorted,
    totalFiles: totalFiles,
    totalLines: totalLines,
    totalCodeLines: totalCode,
  );
}

/// Samples resident set size (WorkingSet64 / VmRSS) in bytes for a running [targetPid].
/// Returns null if the process has already exited or cannot be queried.
Future<int?> sampleProcessRssBytes(int targetPid) async {
  try {
    if (Platform.isLinux) {
      final File status = File('/proc/$targetPid/status');
      if (!status.existsSync()) return null;
      for (final String line in status.readAsLinesSync()) {
        if (line.startsWith('VmRSS:')) {
          final RegExpMatch? m = RegExp(r'(\d+)').firstMatch(line);
          if (m != null) return int.parse(m.group(1)!) * 1024;
        }
      }
      return null;
    }
    if (Platform.isWindows) {
      final ProcessResult res = await Process.run('powershell', <String>[
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        '(Get-Process -Id $targetPid -ErrorAction SilentlyContinue).WorkingSet64',
      ]);
      if (res.exitCode == 0) {
        final int? val = int.tryParse(res.stdout.toString().trim());
        if (val != null && val > 0) return val;
      }
      return null;
    }
    final ProcessResult res = await Process.run('ps', <String>[
      '-o',
      'rss=',
      '-p',
      '$targetPid',
    ]);
    if (res.exitCode == 0) {
      final int? kb = int.tryParse(res.stdout.toString().trim());
      if (kb != null && kb > 0) return kb * 1024;
    }
  } catch (_) {}
  return null;
}

/// Measures cold-start latency (and samples RSS when available) for an executable invocation.
Future<ProcessProbeResult> probeExecutableColdStart({
  required String label,
  required String executable,
  List<String> args = const <String>['--version'],
  bool sampleLiveRss = false,
}) async {
  final Stopwatch sw = Stopwatch()..start();
  if (!sampleLiveRss) {
    final ProcessResult res = await Process.run(executable, args);
    sw.stop();
    return ProcessProbeResult(
      label: label,
      path: executable,
      coldStartMs: sw.elapsedMicroseconds / 1000.0,
      rssBytes: ProcessInfo.currentRss,
      rssSource: 'cli-process',
      exitCode: res.exitCode,
    );
  }

  final Process proc = await Process.start(executable, args);
  final Future<int?> rssFuture = sampleProcessRssBytes(proc.pid);
  // Drain stdio so child never blocks on pipe buffers
  final Future<void> drainOut = proc.stdout.drain<void>();
  final Future<void> drainErr = proc.stderr.drain<void>();
  final int code = await proc.exitCode;
  sw.stop();
  await drainOut;
  await drainErr;
  final int? sampled = await rssFuture;
  return ProcessProbeResult(
    label: label,
    path: executable,
    coldStartMs: sw.elapsedMicroseconds / 1000.0,
    rssBytes: sampled ?? ProcessInfo.currentRss,
    rssSource: sampled != null ? 'target-process' : 'cli-process',
    exitCode: code,
  );
}

/// Runs pure-Dart `ainet_core` runtime microbenchmarks (X25519, ChaCha20-Poly1305, AST Firewall).
Map<String, dynamic> runCoreRuntimeMicrobenchmarks({
  int ecdhRounds = 30,
  int aeadRounds = 2000,
  int astRounds = 2000,
}) {
  // 1. X25519 ECDH dual-party key exchange
  final Stopwatch swEcdh = Stopwatch()..start();
  Uint8List sharedSecret = Uint8List(32);
  for (int i = 0; i < ecdhRounds; i++) {
    final Uint8List hPriv = X25519.generatePrivateKey();
    final Uint8List hPub = X25519.publicFromPrivate(hPriv);
    final Uint8List cPriv = X25519.generatePrivateKey();
    final Uint8List cPub = X25519.publicFromPrivate(cPriv);
    final Uint8List hSec = X25519.scalarMult(hPriv, cPub);
    final Uint8List cSec = X25519.scalarMult(cPriv, hPub);
    if (!constantTimeEquals(hSec, cSec)) {
      throw StateError('X25519 shared secret mismatch during benchmark');
    }
    sharedSecret = hSec;
  }
  swEcdh.stop();
  final double ecdhMs =
      swEcdh.elapsedMicroseconds > 0 ? swEcdh.elapsedMicroseconds / 1000.0 : 0.001;

  // 2. ChaCha20-Poly1305 AEAD encrypt + decrypt
  final Uint8List salt = Uint8List.fromList(List<int>.generate(16, (int i) => i + 1));
  final Uint8List key = hkdfExtractAndExpand(
    salt,
    sharedSecret,
    utf8.encode('AINetController-Benchmark'),
    32,
  );
  final ChaCha20Poly1305Cipher cipher = ChaCha20Poly1305Cipher();
  final Uint8List nonce = Uint8List.fromList(List<int>.generate(12, (int i) => i));
  final Uint8List payload = Uint8List.fromList(
    utf8.encode(
      'AI-NETCONTROLLER-TELEMETRY-PAYLOAD-SAMPLE-FRAME-DATA-CPU-RAM-120HZ',
    ),
  );
  final Uint8List aad = Uint8List.fromList(utf8.encode('HEADER_AAD_METADATA'));

  final Stopwatch swAead = Stopwatch()..start();
  for (int i = 0; i < aeadRounds; i++) {
    final Uint8List ct = cipher.encrypt(key, nonce, payload, aad: aad);
    final Uint8List? pt = cipher.decrypt(key, nonce, ct, aad: aad);
    if (pt == null || pt.length != payload.length) {
      throw StateError('ChaCha20-Poly1305 decrypt mismatch');
    }
  }
  swAead.stop();
  final double aeadMs =
      swAead.elapsedMicroseconds > 0 ? swAead.elapsedMicroseconds / 1000.0 : 0.001;

  // 3. Command AST Firewall inspection
  const List<String> sampleCommands = <String>[
    'echo hello world',
    'Get-Process | Select-Object -First 10',
    r'dir C:\Windows',
    'ipconfig /all',
    r'del /f /q C:\Windows\System32\hal.dll',
    'format C: /fs:NTFS /y',
    r'r^m -r"f" /',
    'p`o`w`e`r`s`h`e`l`l -enc JABzAD0A',
    'systeminfo',
    'netstat -ano',
  ];
  final Stopwatch swAst = Stopwatch()..start();
  for (int i = 0; i < astRounds; i++) {
    CommandAstFirewall.inspectAndSanitize(
      sampleCommands[i % sampleCommands.length],
    );
  }
  swAst.stop();
  final double astMs =
      swAst.elapsedMicroseconds > 0 ? swAst.elapsedMicroseconds / 1000.0 : 0.001;

  return <String, dynamic>{
    'x25519Ecdh': <String, dynamic>{
      'rounds': ecdhRounds,
      'totalMs': double.parse(ecdhMs.toStringAsFixed(2)),
      'msPerOp': double.parse((ecdhMs / ecdhRounds).toStringAsFixed(3)),
      'opsPerSec': double.parse((ecdhRounds / (ecdhMs / 1000.0)).toStringAsFixed(1)),
    },
    'chacha20Poly1305': <String, dynamic>{
      'rounds': aeadRounds,
      'totalMs': double.parse(aeadMs.toStringAsFixed(2)),
      'msPerOp': double.parse((aeadMs / aeadRounds).toStringAsFixed(4)),
      'opsPerSec': double.parse((aeadRounds / (aeadMs / 1000.0)).toStringAsFixed(1)),
    },
    'commandAstFirewall': <String, dynamic>{
      'rounds': astRounds,
      'totalMs': double.parse(astMs.toStringAsFixed(2)),
      'msPerOp': double.parse((astMs / astRounds).toStringAsFixed(4)),
      'opsPerSec': double.parse((astRounds / (astMs / 1000.0)).toStringAsFixed(1)),
    },
  };
}

/// Runs the complete benchmark + artifact/bundle/LOC census suite.
Future<BenchmarkReport> runBenchmarkSuite({
  required Directory repoRoot,
  bool skipRuntime = false,
  int ecdhRounds = 30,
  int aeadRounds = 2000,
  int astRounds = 2000,
  File? targetExe,
}) async {
  final String versionTag = getReleaseTag(repoRoot);
  final List<ArtifactSizeEntry> exeSizes = <ArtifactSizeEntry>[];
  final List<ArtifactSizeEntry> bundleSizes = <ArtifactSizeEntry>[];

  void addFileIfExists(List<ArtifactSizeEntry> list, String label, String relPath) {
    final File f = File(p.join(repoRoot.path, relPath));
    if (f.existsSync()) {
      list.add(
        ArtifactSizeEntry(
          label: label,
          relativePath: relPath.replaceAll('\\', '/'),
          bytes: f.lengthSync(),
          isDirectory: false,
        ),
      );
    }
  }

  void addDirIfExists(List<ArtifactSizeEntry> list, String label, String relPath) {
    final Directory d = Directory(p.join(repoRoot.path, relPath));
    if (d.existsSync()) {
      list.add(
        ArtifactSizeEntry(
          label: label,
          relativePath: relPath.replaceAll('\\', '/'),
          bytes: _dirSizeBytes(d),
          isDirectory: true,
        ),
      );
    }
  }

  // Known compiled executables / native binaries
  addFileIfExists(
    exeSizes,
    'Windows Launcher Shim (Release)',
    'native/win/launcher_shim/build/Release/AI_NetController.exe',
  );
  addFileIfExists(
    exeSizes,
    'Windows Launcher Shim',
    'native/win/launcher_shim/build/AI_NetController.exe',
  );
  addFileIfExists(
    exeSizes,
    'Windows Native DLL (Release)',
    'native/win/ainet_native/build/Release/ainet_native.dll',
  );
  addFileIfExists(
    exeSizes,
    'Windows Native DLL',
    'native/win/ainet_native/build/ainet_native.dll',
  );
  addFileIfExists(
    exeSizes,
    'Dart Host Daemon EXE',
    'apps/host/daemon/build/ainet_host.exe',
  );
  addFileIfExists(
    exeSizes,
    'Host Agent Release EXE ($versionTag)',
    'public/releases/$versionTag/AI_NetController_HostAgent_${versionTag}_win64.exe',
  );

  // Known bundles
  addDirIfExists(bundleSizes, 'Web Console Production Dist', 'apps/web/dist');
  addDirIfExists(
    bundleSizes,
    'Flutter Desktop UI Windows Release',
    'apps/host/desktop_ui/build/windows/x64/runner/Release',
  );
  addFileIfExists(
    bundleSizes,
    'Android arm64-v8a Release APK ($versionTag)',
    'public/releases/$versionTag/AI_NetController_${versionTag}_arm64-v8a.apk',
  );
  addFileIfExists(
    bundleSizes,
    'Android Universal Release APK ($versionTag)',
    'public/releases/$versionTag/AI_NetController_$versionTag.apk',
  );
  addFileIfExists(
    bundleSizes,
    'Windows Portable ZIP ($versionTag)',
    'public/releases/$versionTag/AI_NetController_HostAgent_${versionTag}_win64_portable.zip',
  );

  // Process probes (cold start + idle RSS)
  final List<ProcessProbeResult> probes = <ProcessProbeResult>[];
  probes.add(
    await probeExecutableColdStart(
      label: 'Dart VM (--version)',
      executable: Platform.resolvedExecutable,
      args: const <String>['--version'],
    ),
  );
  if (targetExe != null && targetExe.existsSync()) {
    probes.add(
      await probeExecutableColdStart(
        label: p.basename(targetExe.path),
        executable: targetExe.path,
        args: const <String>['--help'],
      ),
    );
  }

  final Map<String, dynamic> runtimeMetrics = skipRuntime
      ? <String, dynamic>{}
      : runCoreRuntimeMicrobenchmarks(
          ecdhRounds: ecdhRounds,
          aeadRounds: aeadRounds,
          astRounds: astRounds,
        );

  final ({
    List<LanguageLocStats> byLanguage,
    int totalFiles,
    int totalLines,
    int totalCodeLines,
  }) census = computeLocCensus(repoRoot);

  return BenchmarkReport(
    timestampUtc: DateTime.now().toUtc().toIso8601String(),
    versionTag: versionTag,
    platform: '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
    dartVersion: Platform.version,
    cliRssBytes: ProcessInfo.currentRss,
    exeSizes: exeSizes,
    bundleSizes: bundleSizes,
    processProbes: probes,
    runtimeMetrics: runtimeMetrics,
    locCensus: census.byLanguage,
    totalFiles: census.totalFiles,
    totalLines: census.totalLines,
    totalCodeLines: census.totalCodeLines,
  );
}

class BenchmarkCommand extends Command<int> {
  BenchmarkCommand({this.out, this.err}) {
    argParser
      ..addOption('json', help: 'Write structured JSON benchmark report to path.')
      ..addOption('markdown', help: 'Write Markdown benchmark report to path.')
      ..addOption(
        'format',
        defaultsTo: 'markdown',
        allowed: <String>['markdown', 'json'],
        help: 'Stdout report format (markdown or json).',
      )
      ..addFlag(
        'skip-runtime',
        negatable: false,
        help: 'Skip ainet_core cryptographic/firewall microbenchmarks.',
      )
      ..addOption('ecdh-rounds', defaultsTo: '30', help: 'X25519 ECDH benchmark rounds.')
      ..addOption('aead-rounds', defaultsTo: '2000', help: 'ChaCha20-Poly1305 benchmark rounds.')
      ..addOption('ast-rounds', defaultsTo: '2000', help: 'AST Firewall benchmark rounds.')
      ..addOption('target-exe', help: 'Optional compiled executable to probe for cold start.')
      ..addOption('root', help: 'Override repository root directory.');
  }

  final StringSink? out;
  final StringSink? err;

  @override
  String get name => 'benchmark';

  @override
  String get description =>
      'Measure exe/bundle sizes, cold start, idle RSS, LOC census, and ainet_core microbenchmarks -> JSON + Markdown.';

  @override
  Future<int> run() async {
    final StringSink stdoutSink = out ?? stdout;
    final StringSink stderrSink = err ?? stderr;
    try {
      final Directory repoRoot = resolveRepoRoot(argResults!['root'] as String?);
      final String? targetExeArg = argResults!['target-exe'] as String?;
      final BenchmarkReport report = await runBenchmarkSuite(
        repoRoot: repoRoot,
        skipRuntime: argResults!['skip-runtime'] as bool,
        ecdhRounds: int.parse(argResults!['ecdh-rounds'] as String),
        aeadRounds: int.parse(argResults!['aead-rounds'] as String),
        astRounds: int.parse(argResults!['ast-rounds'] as String),
        targetExe: (targetExeArg != null && targetExeArg.trim().isNotEmpty)
            ? File(targetExeArg)
            : null,
      );

      final String jsonOut =
          '${prettyJsonEncode(report.toJson(), sortKeys: false, ensureAscii: false)}\n';
      final String mdOut = report.toMarkdown();

      final String? jsonPath = argResults!['json'] as String?;
      if (jsonPath != null && jsonPath.trim().isNotEmpty) {
        atomicWriteTextSync(File(jsonPath), jsonOut);
      }
      final String? mdPath = argResults!['markdown'] as String?;
      if (mdPath != null && mdPath.trim().isNotEmpty) {
        atomicWriteTextSync(File(mdPath), mdOut);
      }

      if ((argResults!['format'] as String) == 'json') {
        stdoutSink.write(jsonOut);
      } else {
        stdoutSink.write(mdOut);
      }
      return 0;
    } catch (e) {
      stderrSink.writeln('[ERROR] $e');
      return 2;
    }
  }
}
