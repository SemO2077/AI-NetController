import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../common.dart';
import 'manifest_command.dart';

/// Abstraction for running external build commands (injectable for offline tests).
typedef BuildProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool runInShell,
});

Future<ProcessResult> defaultBuildProcessRunner(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool runInShell = false,
}) => Process.run(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  environment: environment,
  runInShell: runInShell,
);

/// Discovered Windows Visual Studio / CMake / Ninja toolchain paths.
class MsvcToolchain {
  const MsvcToolchain({
    required this.vcvars64,
    required this.cmake,
    required this.ninja,
  });

  final String vcvars64;
  final String cmake;
  final String ninja;
}

/// Locates `vcvars64.bat`, `cmake.exe`, and `ninja.exe` on Windows via `vswhere`,
/// known Visual Studio installation roots (2022 / 18), and PATH.
Future<MsvcToolchain> resolveMsvcToolchain({
  BuildProcessRunner runner = defaultBuildProcessRunner,
}) async {
  if (!Platform.isWindows) {
    throw StateError('--host-native MSVC build is only supported on Windows.');
  }

  final List<String> vsRoots = <String>[];

  // 1. Try vswhere.exe (including prerelease/insiders via -prerelease)
  final String pfX86 =
      Platform.environment['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)';
  final File vswhere = File(
    p.join(pfX86, 'Microsoft Visual Studio', 'Installer', 'vswhere.exe'),
  );
  if (vswhere.existsSync()) {
    for (final List<String> flagSet in <List<String>>[
      <String>['-latest', '-prerelease', '-products', '*', '-property', 'installationPath'],
      <String>['-latest', '-products', '*', '-property', 'installationPath'],
    ]) {
      try {
        final ProcessResult res = await runner(vswhere.path, flagSet);
        if (res.exitCode == 0) {
          for (final String line in res.stdout.toString().split(RegExp(r'\r?\n'))) {
            final String trimmed = line.trim();
            if (trimmed.isNotEmpty && !vsRoots.contains(trimmed)) {
              vsRoots.add(trimmed);
            }
          }
        }
      } catch (_) {
        // Continue to directory scan fallback
      }
    }
  }

  // 2. Standard Visual Studio roots (VS 18 / Insiders, VS 2022, BuildTools)
  final String pf = Platform.environment['ProgramFiles'] ?? r'C:\Program Files';
  for (final String base in <String>[
    p.join(pf, 'Microsoft Visual Studio'),
    p.join(pfX86, 'Microsoft Visual Studio'),
  ]) {
    final Directory dir = Directory(base);
    if (!dir.existsSync()) continue;
    for (final FileSystemEntity verDir in dir.listSync()) {
      if (verDir is! Directory) continue;
      for (final FileSystemEntity edDir in verDir.listSync()) {
        if (edDir is! Directory) continue;
        final File vcv = File(
          p.join(edDir.path, 'VC', 'Auxiliary', 'Build', 'vcvars64.bat'),
        );
        if (vcv.existsSync() && !vsRoots.contains(edDir.path)) {
          vsRoots.add(edDir.path);
        }
      }
    }
  }

  String? vcvars;
  String? cmake = which('cmake');
  String? ninja = which('ninja');

  for (final String root in vsRoots) {
    final File vcv = File(p.join(root, 'VC', 'Auxiliary', 'Build', 'vcvars64.bat'));
    if (vcvars == null && vcv.existsSync()) {
      vcvars = vcv.path;
    }
    final File vsCmake = File(
      p.join(
        root,
        'Common7',
        'IDE',
        'CommonExtensions',
        'Microsoft',
        'CMake',
        'CMake',
        'bin',
        'cmake.exe',
      ),
    );
    if (cmake == null && vsCmake.existsSync()) {
      cmake = vsCmake.path;
    }
    final File vsNinja = File(
      p.join(
        root,
        'Common7',
        'IDE',
        'CommonExtensions',
        'Microsoft',
        'CMake',
        'Ninja',
        'ninja.exe',
      ),
    );
    if (ninja == null && vsNinja.existsSync()) {
      ninja = vsNinja.path;
    }
  }

  if (vcvars == null) {
    throw StateError(
      'Visual Studio C++ build tools (vcvars64.bat) not found. '
      'Install Visual Studio 2022+ / Build Tools with "Desktop development with C++".',
    );
  }
  if (cmake == null) {
    throw StateError(
      'CMake (cmake.exe) not found in PATH or Visual Studio installation. '
      'Install CMake or the Visual Studio CMake component.',
    );
  }
  if (ninja == null) {
    throw StateError(
      'Ninja (ninja.exe) not found in PATH or Visual Studio installation. '
      'Install Ninja or the Visual Studio CMake/Ninja component.',
    );
  }
  return MsvcToolchain(vcvars64: vcvars, cmake: cmake, ninja: ninja);
}

/// Resolves Android SDK directory across env vars and standard OS paths.
String resolveAndroidSdkDir({Map<String, String>? environment}) {
  final Map<String, String> env = environment ?? Platform.environment;
  final List<String> candidates = <String>[
    env['ANDROID_HOME'] ?? '',
    env['ANDROID_SDK_ROOT'] ?? '',
    if (Platform.isWindows && (env['LOCALAPPDATA'] ?? '').isNotEmpty)
      p.join(env['LOCALAPPDATA']!, 'Android', 'Sdk'),
    if (Platform.isWindows && (env['USERPROFILE'] ?? '').isNotEmpty)
      p.join(env['USERPROFILE']!, 'AppData', 'Local', 'Android', 'Sdk'),
    if ((env['HOME'] ?? '').isNotEmpty) p.join(env['HOME']!, 'Android', 'Sdk'),
    if ((env['HOME'] ?? '').isNotEmpty)
      p.join(env['HOME']!, 'Library', 'Android', 'sdk'),
    '/usr/local/lib/android/sdk',
  ];
  for (final String c in candidates) {
    if (c.trim().isNotEmpty && Directory(c).existsSync()) return c;
  }
  return candidates.firstWhere(
    (String c) => c.trim().isNotEmpty,
    orElse: () => '',
  );
}

/// Resolves highest Android SDK build-tools directory.
String resolveBuildToolsDir(String sdkDir) {
  final Directory btRoot = Directory(p.join(sdkDir, 'build-tools'));
  if (btRoot.existsSync()) {
    final List<Directory> versions = btRoot
        .listSync()
        .whereType<Directory>()
        .toList()
      ..sort(
        (Directory a, Directory b) => compareVersionTuples(
          parseVersionTuple(p.basename(b.path)),
          parseVersionTuple(p.basename(a.path)),
        ),
      );
    if (versions.isNotEmpty) return versions.first.path;
  }
  return p.join(sdkDir, 'build-tools', '35.0.0');
}

/// Resolves JDK home directory.
String resolveJdkDir({Map<String, String>? environment}) {
  final Map<String, String> env = environment ?? Platform.environment;
  final String envJava = (env['JAVA_HOME'] ?? '').trim();
  if (envJava.isNotEmpty && Directory(envJava).existsSync()) return envJava;
  final String? javac = which('javac');
  if (javac != null) {
    return File(javac).parent.parent.path;
  }
  if (Platform.isWindows) {
    final String localApp = env['LOCALAPPDATA'] ?? '';
    for (final String cand in <String>[
      r'C:\Program Files\Android\Android Studio\jbr',
      if (localApp.isNotEmpty) p.join(localApp, 'Programs', 'Temurin-21'),
      if (localApp.isNotEmpty) p.join(localApp, 'Programs', 'Temurin-17'),
      r'C:\Program Files\Eclipse Adoptium\jdk-21',
    ]) {
      if (File(p.join(cand, 'bin', 'javac.exe')).existsSync()) return cand;
    }
  }
  return envJava;
}

/// Resolves Flutter SDK executable, preferring direct checkout over wrapper shims.
String? resolveFlutterBin(
  Directory repoRoot, {
  Map<String, String>? environment,
}) {
  final Map<String, String> env = environment ?? Platform.environment;
  final String exeName = Platform.isWindows ? 'flutter.bat' : 'flutter';
  final List<String> candidates = <String>[];

  final String flRoot = (env['FLUTTER_ROOT'] ?? '').trim();
  if (flRoot.isNotEmpty) {
    candidates.add(p.join(flRoot, 'bin', exeName));
  }

  final File localProps = File(
    p.join(repoRoot.path, 'apps', 'mobile', 'android', 'local.properties'),
  );
  if (localProps.existsSync()) {
    try {
      for (final String line in localProps.readAsLinesSync()) {
        if (line.trim().startsWith('flutter.sdk=')) {
          final String sdkVal =
              line.trim().substring('flutter.sdk='.length).replaceAll(r'\\', r'\');
          candidates.add(p.join(sdkVal, 'bin', exeName));
        }
      }
    } catch (_) {}
  }

  if (Platform.isWindows) {
    final String home = env['USERPROFILE'] ?? '';
    if (home.isNotEmpty) {
      candidates.add(p.join(home, 'flutter', 'bin', 'flutter.bat'));
    }
    candidates.addAll(<String>[
      r'C:\src\flutter\bin\flutter.bat',
      r'C:\flutter\bin\flutter.bat',
    ]);
  } else {
    final String home = env['HOME'] ?? '';
    if (home.isNotEmpty) {
      candidates.add(p.join(home, 'flutter', 'bin', 'flutter'));
    }
    candidates.addAll(<String>[
      '/opt/flutter/bin/flutter',
      '/usr/local/flutter/bin/flutter',
    ]);
  }

  for (final String cand in candidates) {
    if (cand.isNotEmpty && File(cand).existsSync()) {
      return File(cand).absolute.path;
    }
  }
  return which(exeName) ?? which('flutter');
}

/// Refreshes project-local `apps/mobile/android/local.properties` atomically from `VERSION.json`.
void ensureFlutterLocalProperties(
  Directory repoRoot, {
  String flutterBin = '',
  Map<String, String>? environment,
}) {
  final Map<String, String> env = environment ?? Platform.environment;
  String flRootStr = (env['FLUTTER_ROOT'] ?? '').trim();
  if (flRootStr.isEmpty && flutterBin.isNotEmpty) {
    flRootStr = File(flutterBin).absolute.parent.parent.path;
  }

  final File localProps = File(
    p.join(repoRoot.path, 'apps', 'mobile', 'android', 'local.properties'),
  );
  final String relTag = getReleaseTag(repoRoot);
  final Map<String, dynamic> versionMeta = loadVersionManifest(repoRoot);
  final String semver =
      (versionMeta['semver'] ?? '').toString().trim().isNotEmpty
          ? versionMeta['semver'].toString().trim()
          : (relTag.startsWith('v') ? relTag.substring(1) : relTag);
  int verCode = versionNameAndCode('v$semver').versionCode;
  if (versionMeta['androidVersionCode'] != null) {
    verCode = int.parse(versionMeta['androidVersionCode'].toString());
  }

  final Map<String, String> existing = <String, String>{};
  if (localProps.existsSync()) {
    for (final String raw in localProps.readAsLinesSync()) {
      final String line = raw.trim();
      if (line.isEmpty || line.startsWith('#') || !line.contains('=')) continue;
      final int eq = line.indexOf('=');
      existing[line.substring(0, eq).trim()] = line.substring(eq + 1).trim();
    }
  }

  final String sdkDir = resolveAndroidSdkDir(environment: env);
  if (sdkDir.isNotEmpty && Directory(sdkDir).existsSync()) {
    existing['sdk.dir'] = sdkDir.replaceAll(r'\', r'\\');
  }
  if (flRootStr.isNotEmpty && Directory(flRootStr).existsSync()) {
    existing['flutter.sdk'] = flRootStr.replaceAll(r'\', r'\\');
  }
  existing.putIfAbsent('flutter.buildMode', () => 'release');
  existing['flutter.versionName'] = semver;
  existing['flutter.versionCode'] = '$verCode';

  if (existing.containsKey('sdk.dir') && existing.containsKey('flutter.sdk')) {
    final List<String> lines =
        existing.entries.map((MapEntry<String, String> e) => '${e.key}=${e.value}').toList();
    atomicWriteTextSync(localProps, '${lines.join('\n')}\n');
  }
}

/// Verifies built release APKs via `apksigner verify --print-certs`,
/// rejecting `CN=Android Debug` and asserting identical cert SHA-256 across all APKs.
Future<String> verifyApkSignatures(
  List<File> apkPaths, {
  required Map<String, String> environment,
  BuildProcessRunner runner = defaultBuildProcessRunner,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final String? apksignerBin = findApksigner(environment: environment);
  if (apksignerBin == null) {
    throw StateError(
      'Android SDK apksigner not found in ANDROID_HOME/build-tools or PATH; cannot verify APK signatures.',
    );
  }

  final Map<String, String> digests = <String, String>{};
  for (final File apk in apkPaths) {
    if (!apk.existsSync()) continue;
    final ProcessResult res = await runner(
      apksignerBin,
      <String>['verify', '--print-certs', apk.path],
      environment: environment,
      runInShell: Platform.isWindows && apksignerBin.toLowerCase().endsWith('.bat'),
    );
    if (res.exitCode != 0) {
      final String detail = '${res.stderr}${res.stdout}'.trim();
      throw StateError(
        'apksigner verify failed for ${p.basename(apk.path)}: $detail',
      );
    }
    final String outStr = res.stdout.toString();
    if (outStr.contains('CN=Android Debug')) {
      throw StateError(
        'Refusing debug-signed release APK: ${p.basename(apk.path)} (CN=Android Debug)',
      );
    }
    final RegExpMatch? m = RegExp(
      r'Signer #1 certificate SHA-256 digest:\s*([0-9a-fA-F]{64})',
    ).firstMatch(outStr);
    if (m == null) {
      throw StateError(
        'Could not parse Signer #1 SHA-256 digest for ${p.basename(apk.path)}:\n$outStr',
      );
    }
    digests[p.basename(apk.path)] = m.group(1)!.toLowerCase();
  }

  if (digests.isEmpty) {
    throw StateError('No APKs found to verify with apksigner.');
  }
  final Set<String> unique = digests.values.toSet();
  if (unique.length != 1) {
    throw StateError('APK signing certificate mismatch across variants: $digests');
  }
  final String certSha = unique.first;
  stdoutSink.writeln(
    '[OK] apksigner verified ${digests.length} APK(s) share release cert SHA-256: $certSha',
  );
  return certSha;
}

/// Builds C++20 Windows native targets (`ainet_native` DLL + `launcher_shim` EXE)
/// via `vcvars64.bat` + `cmake` + `ninja`.
Future<void> buildHostNative({
  required Directory repoRoot,
  String? relTag,
  bool clean = false,
  bool debugMode = false,
  bool dryRun = false,
  BuildProcessRunner runner = defaultBuildProcessRunner,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final List<Directory> targets = <Directory>[
    Directory(p.join(repoRoot.path, 'native', 'win', 'ainet_native')),
    Directory(p.join(repoRoot.path, 'native', 'win', 'launcher_shim')),
  ];

  final List<Directory> existing = targets
      .where((Directory d) => File(p.join(d.path, 'CMakeLists.txt')).existsSync())
      .toList();
  if (existing.isEmpty) {
    throw StateError(
      'No native Windows CMake targets found under native/win/{ainet_native,launcher_shim}.',
    );
  }

  final MsvcToolchain tc = dryRun
      ? const MsvcToolchain(
          vcvars64: 'vcvars64.bat',
          cmake: 'cmake',
          ninja: 'ninja',
        )
      : await resolveMsvcToolchain(runner: runner);
  final String config = debugMode ? 'Debug' : 'Release';

  for (final Directory srcDir in existing) {
    final String targetName = p.basename(srcDir.path);
    final Directory buildDir = Directory(p.join(srcDir.path, 'build'));
    if (clean && buildDir.existsSync() && !dryRun) {
      stdoutSink.writeln('[*] Cleaning ${buildDir.path}...');
      buildDir.deleteSync(recursive: true);
    }

    final String cmdLine =
        'call "${tc.vcvars64}" >nul && '
        '"${tc.cmake}" -S "${srcDir.path}" -B "${buildDir.path}" '
        '-G Ninja -DCMAKE_BUILD_TYPE=$config '
        '-DCMAKE_MAKE_PROGRAM="${tc.ninja}" && '
        '"${tc.cmake}" --build "${buildDir.path}" --config $config';

    stdoutSink.writeln('[*] Building native target $targetName ($config, Ninja)...');
    if (dryRun) {
      stdoutSink.writeln('[DRY-RUN] cmd /c $cmdLine');
      continue;
    }

    final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_native_');
    final File batchFile = File(p.join(tmpDir.path, 'build_$targetName.cmd'));
    batchFile.writeAsStringSync(
      '@echo off\r\n'
      'call "${tc.vcvars64}" >nul\r\n'
      'if errorlevel 1 exit /b %errorlevel%\r\n'
      '"${tc.cmake}" -S "${srcDir.path}" -B "${buildDir.path}" '
      '-G Ninja -DCMAKE_BUILD_TYPE=$config '
      '-DCMAKE_MAKE_PROGRAM="${tc.ninja}"\r\n'
      'if errorlevel 1 exit /b %errorlevel%\r\n'
      '"${tc.cmake}" --build "${buildDir.path}" --config $config\r\n'
      'if errorlevel 1 exit /b %errorlevel%\r\n',
    );
    late final ProcessResult res;
    try {
      res = await runner(
        'cmd.exe',
        <String>['/d', '/c', batchFile.path],
        workingDirectory: srcDir.path,
      );
    } finally {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
    if (res.exitCode != 0) {
      throw StateError(
        'Native CMake/Ninja build failed for $targetName (exit ${res.exitCode}):\n'
        '${res.stdout}\n${res.stderr}',
      );
    }
    stdoutSink.writeln('[OK] Built native target $targetName ($config).');
    if (Platform.isWindows && targetName == 'ainet_native') {
      final File builtDll = File(p.join(buildDir.path, 'ainet_native.dll'));
      final File builtDllAlt =
          File(p.join(buildDir.path, config, 'ainet_native.dll'));
      final File? srcDll = builtDll.existsSync()
          ? builtDll
          : (builtDllAlt.existsSync() ? builtDllAlt : null);
      if (srcDll != null) {
        final Directory daemonBuildDir = Directory(
          p.join(repoRoot.path, 'apps', 'host', 'daemon', 'build'),
        )..createSync(recursive: true);
        final File daemonDll = File(p.join(daemonBuildDir.path, 'ainet_native.dll'));
        srcDll.copySync(daemonDll.path);
        stdoutSink.writeln('[OK] Staged ainet_native.dll alongside host daemon: ${daemonDll.path}');
        if (relTag != null && relTag.trim().isNotEmpty) {
          final Directory relDir = resolveReleaseDir(repoRoot, relTag);
          relDir.createSync(recursive: true);
          final File relDll = File(p.join(relDir.path, 'ainet_native.dll'));
          srcDll.copySync(relDll.path);
          stdoutSink.writeln('[OK] Staged ainet_native.dll to release dir: ${relDll.path}');
        }
      }
    }
    if (Platform.isWindows &&
        relTag != null &&
        relTag.trim().isNotEmpty &&
        targetName == 'launcher_shim') {
      final File shimExe = File(p.join(buildDir.path, 'AI_NetController.exe'));
      final File shimExeAlt =
          File(p.join(buildDir.path, config, 'AI_NetController.exe'));
      final File? srcShim = shimExe.existsSync()
          ? shimExe
          : (shimExeAlt.existsSync() ? shimExeAlt : null);
      if (srcShim != null) {
        final Directory relDir = resolveReleaseDir(repoRoot, relTag);
        relDir.createSync(recursive: true);
        final File staged = File(
          p.join(relDir.path, 'AI_NetController_Launcher_${relTag}_win64.exe'),
        );
        srcShim.copySync(staged.path);
        stdoutSink.writeln('[OK] Staged Launcher Shim executable: ${staged.path}');
      }
    }
  }
}

/// Builds the Dart Host Daemon via `dart compile exe`.
Future<void> buildHostDaemon({
  required Directory repoRoot,
  required String relTag,
  bool debugMode = false,
  bool dryRun = false,
  BuildProcessRunner runner = defaultBuildProcessRunner,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final Directory daemonDir = Directory(
    p.join(repoRoot.path, 'apps', 'host', 'daemon'),
  );
  final File entry = File(p.join(daemonDir.path, 'bin', 'ainet_host.dart'));
  if (!entry.existsSync()) {
    throw StateError(
      'Dart Host Daemon entrypoint not found at ${entry.path}. '
      'Ensure apps/host/daemon is present in this workspace.',
    );
  }

  final String dartBin = which('dart') ?? Platform.resolvedExecutable;
  final Directory outDir = Directory(p.join(daemonDir.path, 'build'));
  final String exeName = Platform.isWindows ? 'ainet_host.exe' : 'ainet_host';
  final File outExe = File(p.join(outDir.path, exeName));

  final List<String> args = <String>[
    'compile',
    'exe',
    entry.path,
    '-o',
    outExe.path,
    if (!debugMode) '--define=dart.vm.product=true',
  ];

  stdoutSink.writeln('[*] Compiling Dart Host Daemon (${entry.path} -> ${outExe.path})...');
  if (dryRun) {
    stdoutSink.writeln('[DRY-RUN] $dartBin ${args.join(' ')}');
    return;
  }

  outDir.createSync(recursive: true);
  final ProcessResult res = await runner(
    dartBin,
    args,
    workingDirectory: daemonDir.path,
  );
  if (res.exitCode != 0) {
    throw StateError(
      'dart compile exe failed for Host Daemon (exit ${res.exitCode}):\n'
      '${res.stdout}\n${res.stderr}',
    );
  }

  // Stage into public/releases/<tag>/ if on Windows, and copy ainet_native.dll alongside outExe.
  if (Platform.isWindows && outExe.existsSync()) {
    final Directory relDir = resolveReleaseDir(repoRoot, relTag);
    relDir.createSync(recursive: true);
    final File staged = File(
      p.join(relDir.path, 'AI_NetController_HostAgent_${relTag}_win64.exe'),
    );
    outExe.copySync(staged.path);
    stdoutSink.writeln('[OK] Staged Host Daemon executable: ${staged.path}');

    for (final String dllCand in <String>[
      p.join(repoRoot.path, 'native', 'win', 'ainet_native', 'build', 'ainet_native.dll'),
      p.join(repoRoot.path, 'native', 'win', 'ainet_native', 'build', 'Release', 'ainet_native.dll'),
    ]) {
      final File f = File(dllCand);
      if (f.existsSync()) {
        final File daemonDll = File(p.join(outDir.path, 'ainet_native.dll'));
        f.copySync(daemonDll.path);
        final File relDll = File(p.join(relDir.path, 'ainet_native.dll'));
        f.copySync(relDll.path);
        stdoutSink.writeln('[OK] Staged ainet_native.dll alongside ${daemonDll.path} and ${relDll.path}');
        break;
      }
    }
  } else {
    stdoutSink.writeln('[OK] Built Host Daemon executable: ${outExe.path}');
  }
}

/// Builds the Flutter Windows Desktop UI (`apps/host/desktop_ui`) via `flutter build windows`.
Future<void> buildDesktopUi({
  required Directory repoRoot,
  bool clean = false,
  bool debugMode = false,
  bool dryRun = false,
  BuildProcessRunner runner = defaultBuildProcessRunner,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final Directory uiDir = Directory(
    p.join(repoRoot.path, 'apps', 'host', 'desktop_ui'),
  );
  if (!File(p.join(uiDir.path, 'pubspec.yaml')).existsSync()) {
    throw StateError(
      'Flutter Desktop UI project not found at ${uiDir.path}. '
      'Ensure apps/host/desktop_ui is present in this workspace.',
    );
  }
  final String? flutterBin = dryRun ? 'flutter' : resolveFlutterBin(repoRoot);
  if (flutterBin == null) {
    throw StateError(
      'Flutter SDK not found. Install Flutter and add it to PATH or FLUTTER_ROOT.',
    );
  }

  final bool useShell =
      Platform.isWindows && flutterBin.toLowerCase().endsWith('.bat');

  final List<String> args = <String>[
    'build',
    'windows',
    if (debugMode) '--debug' else '--release',
  ];

  stdoutSink.writeln('[*] Building Flutter Desktop UI (${debugMode ? 'debug' : 'release'})...');
  if (dryRun) {
    stdoutSink.writeln('[DRY-RUN] $flutterBin pub get (cwd=${uiDir.path})');
    stdoutSink.writeln('[DRY-RUN] $flutterBin ${args.join(' ')} (cwd=${uiDir.path})');
    return;
  }

  if (clean) {
    await runner(
      flutterBin,
      <String>['clean'],
      workingDirectory: uiDir.path,
      runInShell: useShell,
    );
  }

  final ProcessResult pubGet = await runner(
    flutterBin,
    <String>['pub', 'get'],
    workingDirectory: uiDir.path,
    runInShell: useShell,
  );
  if (pubGet.exitCode != 0) {
    throw StateError(
      'flutter pub get failed for Desktop UI (exit ${pubGet.exitCode}):\n${pubGet.stdout}\n${pubGet.stderr}',
    );
  }

  final ProcessResult res = await runner(
    flutterBin,
    args,
    workingDirectory: uiDir.path,
    runInShell: useShell,
  );
  if (res.exitCode != 0) {
    throw StateError(
      'flutter build windows failed (exit ${res.exitCode}):\n${res.stdout}\n${res.stderr}',
    );
  }

  final String cfgDir = debugMode ? 'Debug' : 'Release';
  final Directory runnerDir = Directory(
    p.join(uiDir.path, 'build', 'windows', 'x64', 'runner', cfgDir),
  );
  if (runnerDir.existsSync()) {
    final Directory daemonBuildDir = Directory(
      p.join(repoRoot.path, 'apps', 'host', 'daemon', 'build'),
    )..createSync(recursive: true);
    _copyDirectoryContents(runnerDir, daemonBuildDir);
    stdoutSink.writeln('[OK] Staged Desktop UI runtime bundle into ${daemonBuildDir.path}');
  }
  stdoutSink.writeln('[OK] Built Flutter Desktop UI.');
}

void _copyDirectoryContents(Directory src, Directory dst) {
  dst.createSync(recursive: true);
  for (final FileSystemEntity entity in src.listSync()) {
    final String name = p.basename(entity.path);
    if (entity is File) {
      entity.copySync(p.join(dst.path, name));
    } else if (entity is Directory) {
      _copyDirectoryContents(entity, Directory(p.join(dst.path, name)));
    }
  }
}

/// Assembles `public/releases/<tag>/AI_NetController_HostAgent_<tag>_win64_portable.zip`
/// containing `ainet_host.exe`, `ainet_native.dll`, `ainet_host_ui.exe` (+ runtime DLLs/`data/`),
/// `AI_NetController.exe`, `web/`, and `PATCH_NOTES.md`.
Future<File?> assemblePortableZip({
  required Directory repoRoot,
  required String relTag,
  bool debugMode = false,
  bool dryRun = false,
  BuildProcessRunner runner = defaultBuildProcessRunner,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final Directory relDir = resolveReleaseDir(repoRoot, relTag);
  final File zipFile = File(
    p.join(relDir.path, 'AI_NetController_HostAgent_${relTag}_win64_portable.zip'),
  );
  if (dryRun) {
    stdoutSink.writeln('[DRY-RUN] Assemble portable ZIP: ${zipFile.path}');
    return zipFile;
  }

  final String cfgDir = debugMode ? 'Debug' : 'Release';
  final Directory stageDir =
      Directory.systemTemp.createTempSync('ainet_portable_stage_');
  try {
    final List<String> missing = <String>[];

    // 1. ainet_host.exe
    final File? hostExe = _firstExisting(<String>[
      p.join(repoRoot.path, 'apps', 'host', 'daemon', 'build', 'ainet_host.exe'),
      p.join(relDir.path, 'AI_NetController_HostAgent_${relTag}_win64.exe'),
    ]);
    if (hostExe != null) {
      hostExe.copySync(p.join(stageDir.path, 'ainet_host.exe'));
    } else {
      missing.add('ainet_host.exe');
    }

    // 2. ainet_native.dll
    final File? nativeDll = _firstExisting(<String>[
      p.join(repoRoot.path, 'native', 'win', 'ainet_native', 'build', 'ainet_native.dll'),
      p.join(repoRoot.path, 'native', 'win', 'ainet_native', 'build', cfgDir, 'ainet_native.dll'),
      p.join(repoRoot.path, 'apps', 'host', 'daemon', 'build', 'ainet_native.dll'),
      p.join(relDir.path, 'ainet_native.dll'),
    ]);
    if (nativeDll != null) {
      nativeDll.copySync(p.join(stageDir.path, 'ainet_native.dll'));
    } else {
      missing.add('ainet_native.dll');
    }

    // 3. AI_NetController.exe (launcher shim)
    final File? shimExe = _firstExisting(<String>[
      p.join(repoRoot.path, 'native', 'win', 'launcher_shim', 'build', 'AI_NetController.exe'),
      p.join(repoRoot.path, 'native', 'win', 'launcher_shim', 'build', cfgDir, 'AI_NetController.exe'),
      p.join(relDir.path, 'AI_NetController_Launcher_${relTag}_win64.exe'),
    ]);
    if (shimExe != null) {
      shimExe.copySync(p.join(stageDir.path, 'AI_NetController.exe'));
    }

    // 4. ainet_host_ui.exe (+ Flutter runtime DLLs and data/)
    final Directory uiRunnerDir = Directory(
      p.join(repoRoot.path, 'apps', 'host', 'desktop_ui', 'build', 'windows', 'x64', 'runner', cfgDir),
    );
    if (uiRunnerDir.existsSync() &&
        File(p.join(uiRunnerDir.path, 'ainet_host_ui.exe')).existsSync()) {
      _copyDirectoryContents(uiRunnerDir, stageDir);
    } else {
      final File fallbackUi = File(
        p.join(repoRoot.path, 'apps', 'host', 'daemon', 'build', 'ainet_host_ui.exe'),
      );
      if (fallbackUi.existsSync()) {
        fallbackUi.copySync(p.join(stageDir.path, 'ainet_host_ui.exe'));
      }
    }

    // 5. web/ (built SPA)
    final Directory webDist = Directory(p.join(repoRoot.path, 'apps', 'web', 'dist'));
    if (webDist.existsSync()) {
      _copyDirectoryContents(webDist, Directory(p.join(stageDir.path, 'web')));
    }

    // 6. PATCH_NOTES.md
    final File patchNotes = File(p.join(repoRoot.path, 'PATCH_NOTES.md'));
    if (patchNotes.existsSync()) {
      patchNotes.copySync(p.join(stageDir.path, 'PATCH_NOTES.md'));
    }

    if (missing.isNotEmpty) {
      stdoutSink.writeln(
        '[WARN] Skipping portable ZIP assembly (missing required: ${missing.join(', ')})',
      );
      return null;
    }

    relDir.createSync(recursive: true);
    if (zipFile.existsSync()) zipFile.deleteSync();

    final ProcessResult res = Platform.isWindows
        ? await runner(
            'powershell.exe',
            <String>[
              '-NoProfile',
              '-Command',
              "Compress-Archive -Path '${stageDir.path.replaceAll("'", "''")}\\*' -DestinationPath '${zipFile.path.replaceAll("'", "''")}' -Force",
            ],
            workingDirectory: stageDir.path,
          )
        : await runner(
            'zip',
            <String>['-r', '-q', zipFile.path, '.'],
            workingDirectory: stageDir.path,
          );
    if (res.exitCode != 0) {
      throw StateError(
        'Portable ZIP assembly failed (exit ${res.exitCode}):\n${res.stdout}\n${res.stderr}',
      );
    }
    stdoutSink.writeln('[OK] Assembled portable ZIP: ${zipFile.path}');
    return zipFile;
  } finally {
    try {
      stageDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

File? _firstExisting(List<String> candidates) {
  for (final String c in candidates) {
    final File f = File(c);
    if (f.existsSync()) return f;
  }
  return null;
}

/// Builds Native Flutter Android APKs (`apps/mobile`), mirroring `scripts/build_android_app.py`.
Future<void> buildAndroidApks({
  required Directory repoRoot,
  required String relTag,
  bool fastArm64Only = false,
  bool clean = false,
  bool debugMode = false,
  bool installAdb = false,
  bool dryRun = false,
  BuildProcessRunner runner = defaultBuildProcessRunner,
  Map<String, String>? environment,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final Map<String, String> baseEnv = Map<String, String>.from(
    environment ?? Platform.environment,
  );
  final Directory mobileDir = Directory(p.join(repoRoot.path, 'apps', 'mobile'));
  if (!File(p.join(mobileDir.path, 'pubspec.yaml')).existsSync()) {
    throw StateError('Flutter mobile project not found at ${mobileDir.path}.');
  }

  final String? flutterBin =
      dryRun ? 'flutter' : resolveFlutterBin(repoRoot, environment: baseEnv);
  if (flutterBin == null) {
    throw StateError(
      'Flutter SDK not found. Install Flutter 3.29+ and add it to PATH or FLUTTER_ROOT.',
    );
  }

  final String sdkDir = resolveAndroidSdkDir(environment: baseEnv);
  final String jdkDir = resolveJdkDir(environment: baseEnv);
  final String flBinDir = File(flutterBin).absolute.parent.path;
  final String flRootDir = Directory(flBinDir).parent.path;
  baseEnv['FLUTTER_ROOT'] = flRootDir;

  final List<String> pathParts = <String>[flBinDir];
  if (jdkDir.isNotEmpty && Directory(jdkDir).existsSync()) {
    baseEnv['JAVA_HOME'] = jdkDir;
    pathParts.add(p.join(jdkDir, 'bin'));
  }
  if (sdkDir.isNotEmpty && Directory(sdkDir).existsSync()) {
    baseEnv['ANDROID_HOME'] = sdkDir;
    baseEnv['ANDROID_SDK_ROOT'] = sdkDir;
    final String pt = p.join(sdkDir, 'platform-tools');
    if (Directory(pt).existsSync()) pathParts.add(pt);
  }
  final String sep = Platform.isWindows ? ';' : ':';
  baseEnv['PATH'] = '${pathParts.join(sep)}$sep${baseEnv['PATH'] ?? ''}';

  if (dryRun) {
    stdoutSink.writeln(
      '[DRY-RUN] $flutterBin build apk ${debugMode ? '--debug' : '--release'} '
      '${fastArm64Only ? '--split-per-abi --target-platform android-arm64' : '(split + universal)'} '
      '(cwd=${mobileDir.path})',
    );
    return;
  }

  ensureFlutterLocalProperties(
    repoRoot,
    flutterBin: flutterBin,
    environment: baseEnv,
  );

  final bool useShell =
      Platform.isWindows && flutterBin.toLowerCase().endsWith('.bat');

  if (clean) {
    stdoutSink.writeln('[*] Running flutter clean (--clean requested)...');
    final ProcessResult c = await runner(
      flutterBin,
      <String>['clean'],
      workingDirectory: mobileDir.path,
      environment: baseEnv,
      runInShell: useShell,
    );
    if (c.exitCode != 0) {
      throw StateError('flutter clean failed (exit ${c.exitCode}): ${c.stderr}');
    }
  }

  final File pkgCfg = File(
    p.join(mobileDir.path, '.dart_tool', 'package_config.json'),
  );
  final File pubspec = File(p.join(mobileDir.path, 'pubspec.yaml'));
  final bool needPubGet = clean ||
      !pkgCfg.existsSync() ||
      (pubspec.existsSync() &&
          pubspec.lastModifiedSync().isAfter(pkgCfg.lastModifiedSync()));
  if (needPubGet) {
    stdoutSink.writeln('[*] Resolving Flutter packages (flutter pub get)...');
    final ProcessResult pg = await runner(
      flutterBin,
      <String>['pub', 'get'],
      workingDirectory: mobileDir.path,
      environment: baseEnv,
      runInShell: useShell,
    );
    if (pg.exitCode != 0) {
      throw StateError('flutter pub get failed (exit ${pg.exitCode}): ${pg.stderr}');
    }
  }

  final Directory apkOutDir = Directory(
    p.join(mobileDir.path, 'build', 'app', 'outputs', 'flutter-apk'),
  );

  if (debugMode) {
    stdoutSink.writeln('[*] Building debug arm64-v8a APK...');
    final ProcessResult res = await runner(
      flutterBin,
      <String>[
        'build',
        'apk',
        '--debug',
        '--target-platform',
        'android-arm64',
        '--no-pub',
      ],
      workingDirectory: mobileDir.path,
      environment: baseEnv,
      runInShell: useShell,
    );
    if (res.exitCode != 0) {
      throw StateError(
        'flutter build apk --debug failed (exit ${res.exitCode}):\n${res.stdout}\n${res.stderr}',
      );
    }
    stdoutSink.writeln('[OK] Built debug APK in ${apkOutDir.path}');
    return;
  }

  // Configure release signing env from environment or keys.env
  final Directory keysDir = getKeysDir(environment: baseEnv);
  final Map<String, String> keysEnv = loadKeysEnv(keysDir);
  for (final String k in <String>[
    'AI_ANDROID_KEYSTORE',
    'AI_ANDROID_KEYSTORE_PASS',
    'AI_ANDROID_KEY_ALIAS',
    'AI_ANDROID_KEY_PASS',
  ]) {
    if ((baseEnv[k] ?? '').trim().isEmpty && (keysEnv[k] ?? '').isNotEmpty) {
      baseEnv[k] = keysEnv[k]!;
    }
  }
  if ((baseEnv['AI_ANDROID_KEYSTORE'] ?? '').trim().isEmpty) {
    final File defaultP12 = File(p.join(keysDir.path, 'android_release.p12'));
    if (defaultP12.existsSync()) baseEnv['AI_ANDROID_KEYSTORE'] = defaultP12.path;
  }
  if ((baseEnv['AI_ANDROID_KEY_PASS'] ?? '').trim().isEmpty &&
      (baseEnv['AI_ANDROID_KEYSTORE_PASS'] ?? '').trim().isNotEmpty) {
    baseEnv['AI_ANDROID_KEY_PASS'] = baseEnv['AI_ANDROID_KEYSTORE_PASS']!;
  }

  final String ksPath = (baseEnv['AI_ANDROID_KEYSTORE'] ?? '').trim();
  final String ksPass = (baseEnv['AI_ANDROID_KEYSTORE_PASS'] ?? '').trim();
  final String ksAlias = (baseEnv['AI_ANDROID_KEY_ALIAS'] ?? '').trim();
  if (ksPath.isEmpty ||
      ksPass.isEmpty ||
      ksAlias.isEmpty ||
      !File(ksPath).existsSync()) {
    throw StateError(
      'Android release keystore not configured. Set AI_ANDROID_KEYSTORE, '
      'AI_ANDROID_KEYSTORE_PASS, and AI_ANDROID_KEY_ALIAS or run `ainet sign --setup-keys`.',
    );
  }
  baseEnv['AI_RELEASE_BUILD'] = '1';
  final String expectedCertSha =
      ((baseEnv['AI_ANDROID_CERT_SHA256'] ?? '').trim().isNotEmpty
              ? baseEnv['AI_ANDROID_CERT_SHA256']!
              : (keysEnv['AI_ANDROID_CERT_SHA256'] ?? ''))
          .trim()
          .toLowerCase();

  // Omit --no-pub on the first release build so Flutter runs
  // regeneratePlatformSpecificTooling(releaseMode: true) and strips dev-only
  // plugins (e.g. integration_test) from GeneratedPluginRegistrant.java.
  final List<List<String>> buildCommands = fastArm64Only
      ? <List<String>>[
          <String>[
            'build',
            'apk',
            '--release',
            '--split-per-abi',
            '--target-platform',
            'android-arm64',
          ],
        ]
      : <List<String>>[
          <String>[
            'build',
            'apk',
            '--release',
            '--split-per-abi',
          ],
          <String>['build', 'apk', '--release', '--no-pub'],
        ];

  for (final List<String> bArgs in buildCommands) {
    stdoutSink.writeln('[*] Running flutter ${bArgs.join(' ')}...');
    final ProcessResult res = await runner(
      flutterBin,
      bArgs,
      workingDirectory: mobileDir.path,
      environment: baseEnv,
      runInShell: useShell,
    );
    if (res.exitCode != 0) {
      throw StateError(
        'flutter ${bArgs.join(' ')} failed (exit ${res.exitCode}):\n${res.stdout}\n${res.stderr}',
      );
    }
  }

  final Directory relDir = resolveReleaseDir(repoRoot, relTag);
  relDir.createSync(recursive: true);
  final File srcArm64 = File(p.join(apkOutDir.path, 'app-arm64-v8a-release.apk'));
  final File srcUniv = File(p.join(apkOutDir.path, 'app-release.apk'));
  if (!srcArm64.existsSync()) {
    throw StateError('Expected Flutter arm64-v8a APK not found at ${srcArm64.path}');
  }

  final File destArm64 = File(
    p.join(relDir.path, 'AI_NetController_${relTag}_arm64-v8a.apk'),
  );
  final File destUniv = File(p.join(relDir.path, 'AI_NetController_$relTag.apk'));
  srcArm64.copySync(destArm64.path);
  final List<File> builtApks = <File>[destArm64];
  if (!fastArm64Only && srcUniv.existsSync()) {
    srcUniv.copySync(destUniv.path);
    builtApks.add(destUniv);
  }

  final String certSha = await verifyApkSignatures(
    builtApks,
    environment: baseEnv,
    runner: runner,
    out: stdoutSink,
  );
  if (expectedCertSha.isNotEmpty && certSha != expectedCertSha) {
    throw StateError(
      'Built APK cert SHA-256 ($certSha) does not match expected keystore cert ($expectedCertSha).',
    );
  }

  await updateReleaseManifest(
    repoRoot: repoRoot,
    relTag: relTag,
    androidCertSha256: certSha,
    environment: baseEnv,
    out: stdoutSink,
  );

  if (installAdb) {
    final String adbExe = Platform.isWindows ? 'adb.exe' : 'adb';
    final File sdkAdb = File(p.join(sdkDir, 'platform-tools', adbExe));
    final String? adbBin = sdkAdb.existsSync() ? sdkAdb.path : which(adbExe);
    if (adbBin != null) {
      stdoutSink.writeln('[*] Installing ${p.basename(destArm64.path)} via adb...');
      await runner(adbBin, <String>['install', '-r', destArm64.path]);
    } else {
      stdoutSink.writeln('[WARN] adb not found; skipping device install.');
    }
  }
}

/// Builds the Web Console production bundle via `npm.cmd run build` (Windows) / `npm run build`.
Future<void> buildWebBundle({
  required Directory repoRoot,
  bool dryRun = false,
  BuildProcessRunner runner = defaultBuildProcessRunner,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final File pkgJson = File(p.join(repoRoot.path, 'package.json'));
  if (!pkgJson.existsSync()) {
    throw StateError('package.json not found at ${pkgJson.path}.');
  }
  final String npmCmd = Platform.isWindows ? 'npm.cmd' : 'npm';
  final String? npmBin = dryRun ? npmCmd : which(npmCmd);
  if (npmBin == null) {
    throw StateError(
      'Node.js / $npmCmd not found in PATH. Install Node.js 22+ LTS from https://nodejs.org/.',
    );
  }

  stdoutSink.writeln('[*] Building Web Console bundle ($npmCmd run build)...');
  if (dryRun) {
    stdoutSink.writeln('[DRY-RUN] $npmBin run build (cwd=${repoRoot.path})');
    return;
  }

  final ProcessResult res = await runner(
    npmBin,
    <String>['run', 'build'],
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  if (res.exitCode != 0) {
    throw StateError(
      '$npmCmd run build failed (exit ${res.exitCode}):\n${res.stdout}\n${res.stderr}',
    );
  }
  stdoutSink.writeln('[OK] Built Web Console production bundle.');
}

class BuildCommand extends Command<int> {
  BuildCommand({
    this.processRunner = defaultBuildProcessRunner,
    this.out,
    this.err,
  }) {
    argParser
      ..addFlag(
        'host-native',
        negatable: false,
        help: 'Build C++20 Windows native DLL & launcher shim (vcvars + cmake + ninja).',
      )
      ..addFlag(
        'host',
        negatable: false,
        help: 'Build Dart Host Daemon via `dart compile exe`.',
      )
      ..addFlag(
        'exe',
        negatable: false,
        help: 'Alias for --host (Windows Host Agent executable).',
      )
      ..addFlag(
        'desktop-ui',
        negatable: false,
        help: 'Build Flutter Desktop Control Center (`flutter build windows`).',
      )
      ..addFlag(
        'android',
        negatable: false,
        help: 'Build signed Native Flutter Android APK(s).',
      )
      ..addFlag(
        'apk',
        negatable: false,
        help: 'Alias for --android.',
      )
      ..addFlag(
        'web',
        negatable: false,
        help: 'Build Web Console production bundle (`npm.cmd run build`).',
      )
      ..addFlag(
        'all',
        negatable: false,
        help: 'Build all targets (host-native, host, desktop-ui, android, web).',
      )
      ..addFlag('fast', negatable: false, help: 'Fast incremental build (arm64-only APK).')
      ..addFlag('arm64-only', negatable: false, hide: true, help: 'Alias for --fast.')
      ..addFlag('clean', negatable: false, help: 'Clean build caches before compiling.')
      ..addFlag('debug', negatable: false, help: 'Build debug variants instead of release.')
      ..addFlag('install', negatable: false, help: 'Install built APK onto device via ADB.')
      ..addFlag('adb', negatable: false, hide: true, help: 'Alias for --install.')
      ..addFlag('onedir-only', negatable: false, help: 'Skip single-file SFX bundling when applicable.')
      ..addFlag('force', negatable: false, help: 'Force rebuild even if artifacts appear fresh.')
      ..addFlag(
        'setup-gradle-only',
        negatable: false,
        help: 'Refresh apps/mobile/android/local.properties from VERSION.json and exit.',
      )
      ..addFlag('dry-run', negatable: false, help: 'Print build commands without executing.')
      ..addOption('tag', help: 'Target release tag (defaults to VERSION.json).')
      ..addOption('root', help: 'Override repository root directory.');
  }

  final BuildProcessRunner processRunner;
  final StringSink? out;
  final StringSink? err;

  @override
  String get name => 'build';

  @override
  String get description =>
      'Build native Windows C++, Dart Host Daemon, Flutter Desktop UI, Android APKs, and Web Console.';

  @override
  Future<int> run() async {
    final StringSink stdoutSink = out ?? stdout;
    final StringSink stderrSink = err ?? stderr;
    try {
      final Directory repoRoot = resolveRepoRoot(argResults!['root'] as String?);
      if (argResults!['setup-gradle-only'] as bool) {
        final String flutterBin = resolveFlutterBin(repoRoot) ?? '';
        ensureFlutterLocalProperties(repoRoot, flutterBin: flutterBin);
        stdoutSink.writeln(
          '[OK] Refreshed apps/mobile/android/local.properties from VERSION.json.',
        );
        return 0;
      }
      final String? tagArg = argResults!['tag'] as String?;
      final String relTag =
          (tagArg != null && tagArg.trim().isNotEmpty)
              ? validateReleaseTag(tagArg)
              : getReleaseTag(repoRoot);

      final bool all = argResults!['all'] as bool;
      final bool doHostNative = all || (argResults!['host-native'] as bool);
      final bool doHost =
          all || (argResults!['host'] as bool) || (argResults!['exe'] as bool);
      final bool doDesktopUi = all || (argResults!['desktop-ui'] as bool);
      final bool doAndroid =
          all || (argResults!['android'] as bool) || (argResults!['apk'] as bool);
      final bool doWeb = all || (argResults!['web'] as bool);

      if (!doHostNative && !doHost && !doDesktopUi && !doAndroid && !doWeb) {
        stderrSink.writeln(
          '[ERROR] Select at least one target: '
          '--host-native, --host, --desktop-ui, --android, --web, or --all.',
        );
        return 2;
      }

      final bool clean = argResults!['clean'] as bool;
      final bool debug = argResults!['debug'] as bool;
      final bool fast =
          (argResults!['fast'] as bool) || (argResults!['arm64-only'] as bool);
      final bool install =
          (argResults!['install'] as bool) || (argResults!['adb'] as bool);
      final bool dryRun = argResults!['dry-run'] as bool;

      if (doHostNative) {
        await buildHostNative(
          repoRoot: repoRoot,
          relTag: relTag,
          clean: clean,
          debugMode: debug,
          dryRun: dryRun,
          runner: processRunner,
          out: stdoutSink,
        );
      }
      if (doHost) {
        await buildHostDaemon(
          repoRoot: repoRoot,
          relTag: relTag,
          debugMode: debug,
          dryRun: dryRun,
          runner: processRunner,
          out: stdoutSink,
        );
      }
      if (doDesktopUi) {
        await buildDesktopUi(
          repoRoot: repoRoot,
          clean: clean,
          debugMode: debug,
          dryRun: dryRun,
          runner: processRunner,
          out: stdoutSink,
        );
      }
      if (doAndroid) {
        await buildAndroidApks(
          repoRoot: repoRoot,
          relTag: relTag,
          fastArm64Only: fast,
          clean: clean,
          debugMode: debug,
          installAdb: install,
          dryRun: dryRun,
          runner: processRunner,
          out: stdoutSink,
        );
      }
      if (doWeb) {
        await buildWebBundle(
          repoRoot: repoRoot,
          dryRun: dryRun,
          runner: processRunner,
          out: stdoutSink,
        );
      }
      if (Platform.isWindows && (all || doHost)) {
        await assemblePortableZip(
          repoRoot: repoRoot,
          relTag: relTag,
          debugMode: debug,
          dryRun: dryRun,
          runner: processRunner,
          out: stdoutSink,
        );
      }
      return 0;
    } catch (e) {
      stderrSink.writeln('[ERROR] $e');
      return 1;
    }
  }
}
