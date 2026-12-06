import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../common.dart';

/// Parsed and validated metadata from root `VERSION.json`.
class VersionMeta {
  const VersionMeta({
    required this.semver,
    required this.tag,
    required this.major,
    required this.minor,
    required this.patch,
    required this.label,
    required this.betaLabel,
    required this.androidVersionCode,
    required this.protocolVersion,
    required this.minCompatibleClient,
    required this.minCompatibleAgent,
    required this.channel,
    required this.pubkeyB64,
    required this.quad,
    required this.quadTuple,
  });

  final String semver;
  final String tag;
  final int major;
  final int minor;
  final int patch;
  final String label;
  final String betaLabel;
  final int androidVersionCode;
  final int protocolVersion;
  final String minCompatibleClient;
  final String minCompatibleAgent;
  final String channel;
  final String pubkeyB64;
  final String quad;
  final String quadTuple;
}

/// Result of running [syncAllVersions].
class SyncVersionResult {
  const SyncVersionResult({
    required this.ok,
    required this.semver,
    required this.totalTargets,
    required this.changedOrDrifted,
  });

  final bool ok;
  final String semver;
  final int totalTargets;
  final List<String> changedOrDrifted;
}

/// Parses and validates root `VERSION.json` matching `scripts/sync_version.py`.
VersionMeta parseVersionManifest(Directory repoRoot) {
  final File versionFile = File(p.join(repoRoot.path, 'VERSION.json'));
  if (!versionFile.existsSync()) {
    throw FileSystemException(
      'Missing root VERSION.json',
      versionFile.path,
    );
  }
  final Map<String, dynamic> data = loadVersionManifest(repoRoot);
  final String semver = (data['semver'] ?? '').toString().trim();
  final RegExpMatch? m = kSemverCoreRe.firstMatch(semver);
  if (m == null) {
    throw FormatException('Invalid semver in VERSION.json: $semver');
  }
  final int major = int.parse(m.group(1)!);
  final int minor = int.parse(m.group(2)!);
  final int patch = int.parse(m.group(3)!);

  final ({String versionName, int versionCode}) expected = versionNameAndCode(
    'v$semver',
  );
  final int androidCode = data.containsKey('androidVersionCode') &&
          data['androidVersionCode'] != null
      ? int.parse(data['androidVersionCode'].toString())
      : expected.versionCode;
  if (androidCode != expected.versionCode) {
    throw FormatException(
      'VERSION.json androidVersionCode=$androidCode does not match '
      'formula major*1_000_000 + minor*1_000 + patch = ${expected.versionCode}',
    );
  }

  final String rawLabel = (data['label'] ?? '').toString();
  final int protocolVersion = data['protocolVersion'] != null
      ? int.parse(data['protocolVersion'].toString())
      : 3;

  return VersionMeta(
    semver: semver,
    tag: 'v$semver',
    major: major,
    minor: minor,
    patch: patch,
    label: rawLabel.isNotEmpty ? rawLabel : expected.versionName,
    betaLabel: formatBetaLabel('v$semver'),
    androidVersionCode: androidCode,
    protocolVersion: protocolVersion,
    minCompatibleClient: (data['minCompatibleClient'] ?? semver).toString(),
    minCompatibleAgent: (data['minCompatibleAgent'] ?? semver).toString(),
    channel: (data['channel'] ?? 'beta').toString(),
    pubkeyB64: (data['releaseManifestEd25519PubkeyB64'] ?? '').toString(),
    quad: '$major.$minor.$patch.0',
    quadTuple: '($major, $minor, $patch, 0)',
  );
}

({String content, String eol}) _renderPackageJson(File path, VersionMeta meta) {
  final ({String text, String eol}) read = readWithEol(path);
  final Object? decoded = jsonDecode(read.text);
  if (decoded is! Map) {
    throw FormatException('Expected JSON object in ${path.path}');
  }
  final Map<String, dynamic> obj = Map<String, dynamic>.from(decoded);
  obj['version'] = meta.semver;
  final String desc = (obj['description'] ?? '').toString();
  if (desc.isNotEmpty) {
    obj['description'] = desc.replaceFirst(
      RegExp(
        r'\((?:Beta\s+[0-9]+\.[0-9]+\.[0-9]+|v?[0-9]+\.[0-9]+\.[0-9]+[^)]*)\)\s*$',
      ),
      '(${meta.betaLabel})',
    );
  }
  return (
    content: '${prettyJsonEncode(obj, sortKeys: false, ensureAscii: false)}\n',
    eol: read.eol,
  );
}

({String content, String eol}) _renderPackageLockJson(
  File path,
  VersionMeta meta,
) {
  final ({String text, String eol}) read = readWithEol(path);
  final Object? decoded = jsonDecode(read.text);
  if (decoded is! Map) {
    throw FormatException('Expected JSON object in ${path.path}');
  }
  final Map<String, dynamic> obj = Map<String, dynamic>.from(decoded);
  obj['version'] = meta.semver;
  final Object? packages = obj['packages'];
  if (packages is Map && packages[''] is Map) {
    (packages[''] as Map<dynamic, dynamic>)['version'] = meta.semver;
  }
  return (
    content: '${prettyJsonEncode(obj, sortKeys: false, ensureAscii: false)}\n',
    eol: read.eol,
  );
}

({String content, String eol}) _renderPubspecYaml(File path, VersionMeta meta) {
  final ({String text, String eol}) read = readWithEol(path);
  final String targetLine =
      'version: ${meta.semver}+${meta.androidVersionCode}';
  final RegExp re = RegExp(r'^version:\s*.*$', multiLine: true);
  if (!re.hasMatch(read.text)) {
    throw FormatException('Could not locate `version:` line in ${path.path}');
  }
  final String updated = read.text.replaceFirst(re, targetLine);
  return (content: updated, eol: read.eol);
}

({String content, String eol}) _renderVersionInfoTxt(
  File path,
  VersionMeta meta,
) {
  final ({String text, String eol}) read = readWithEol(path);
  final String descVer = meta.major == 0
      ? 'v0.${meta.minor.toString().padLeft(2, '0')}.${meta.patch.toString().padLeft(2, '0')} Beta'
      : meta.tag;
  String updated = read.text;
  updated = updated.replaceAll(
    RegExp(r'filevers=\([^)]+\)'),
    'filevers=${meta.quadTuple}',
  );
  updated = updated.replaceAll(
    RegExp(r'prodvers=\([^)]+\)'),
    'prodvers=${meta.quadTuple}',
  );
  updated = updated.replaceAll(
    RegExp(r"StringStruct\('FileDescription',\s*'[^']*'\)"),
    "StringStruct('FileDescription', 'AI NetController Host Agent Daemon ($descVer)')",
  );
  updated = updated.replaceAll(
    RegExp(r"StringStruct\('FileVersion',\s*'[^']*'\)"),
    "StringStruct('FileVersion', '${meta.quad}')",
  );
  updated = updated.replaceAll(
    RegExp(r"StringStruct\('ProductVersion',\s*'[^']*'\)"),
    "StringStruct('ProductVersion', '${meta.quad}')",
  );
  return (content: updated, eol: read.eol);
}

({String content, String eol}) _renderAppManifestXml(
  File path,
  VersionMeta meta,
) {
  final ({String text, String eol}) read = readWithEol(path);
  final RegExp re = RegExp(
    r'(<assemblyIdentity\b[^>]*?\bversion=")[^"]*(")',
    dotAll: true,
  );
  if (!re.hasMatch(read.text)) {
    throw FormatException(
      'Could not locate <assemblyIdentity version=...> in ${path.path}',
    );
  }
  final String updated = read.text.replaceFirstMapped(
    re,
    (Match m) => '${m.group(1)}${meta.quad}${m.group(2)}',
  );
  return (content: updated, eol: read.eol);
}

({String content, String eol}) _renderAppxManifestXml(
  File path,
  VersionMeta meta,
) {
  final ({String text, String eol}) read = readWithEol(path);
  final RegExp re = RegExp(
    r'(<Identity\b[^>]*?\bVersion=")[^"]*(")',
    dotAll: true,
  );
  if (!re.hasMatch(read.text)) {
    throw FormatException(
      'Could not locate <Identity Version=...> in ${path.path}',
    );
  }
  final String updated = read.text.replaceFirstMapped(
    re,
    (Match m) => '${m.group(1)}${meta.quad}${m.group(2)}',
  );
  return (content: updated, eol: read.eol);
}

({String content, String eol}) _renderAgentVersionPy(VersionMeta meta) {
  final String content =
      '# GENERATED FILE - DO NOT EDIT MANUALLY. Run `python scripts/sync_version.py`.\n'
      'APP_VERSION = ${prettyJsonEncode(meta.semver, ensureAscii: true)}\n'
      'APP_VERSION_TAG = ${prettyJsonEncode(meta.tag, ensureAscii: true)}\n'
      'APP_VERSION_LABEL = ${prettyJsonEncode(meta.betaLabel, ensureAscii: true)}\n'
      'APP_VERSION_BETA_SHORT = ${prettyJsonEncode(meta.label, ensureAscii: true)}\n'
      'ANDROID_VERSION_CODE = ${meta.androidVersionCode}\n'
      'PROTOCOL_VERSION = ${meta.protocolVersion}\n'
      'MIN_COMPATIBLE_CLIENT = ${prettyJsonEncode(meta.minCompatibleClient, ensureAscii: true)}\n'
      'MIN_COMPATIBLE_AGENT = ${prettyJsonEncode(meta.minCompatibleAgent, ensureAscii: true)}\n'
      'RELEASE_CHANNEL = ${prettyJsonEncode(meta.channel, ensureAscii: true)}\n'
      'RELEASE_MANIFEST_ED25519_PUBKEY_B64 = ${prettyJsonEncode(meta.pubkeyB64, ensureAscii: true)}\n';
  return (content: content, eol: '\n');
}

({String content, String eol}) _renderWebVersionTs(VersionMeta meta) {
  final String content =
      '// GENERATED FILE - DO NOT EDIT MANUALLY. Run `python scripts/sync_version.py`.\n'
      "export const APP_VERSION = '${meta.semver}';\n"
      r'export const APP_VERSION_TAG = `v${APP_VERSION}`;'
      '\n'
      "export const APP_VERSION_LABEL = '${meta.betaLabel}';\n"
      "export const APP_VERSION_BETA_SHORT = '${meta.label}';\n"
      'export const PROTOCOL_VERSION = ${meta.protocolVersion};\n'
      "export const MIN_COMPATIBLE_CLIENT = '${meta.minCompatibleClient}';\n"
      "export const MIN_COMPATIBLE_AGENT = '${meta.minCompatibleAgent}';\n"
      "export const RELEASE_CHANNEL = '${meta.channel}';\n"
      "export const RELEASE_MANIFEST_ED25519_PUBKEY_B64 = '${meta.pubkeyB64}';\n"
      '\n'
      r'export const RELEASE_BASE_URL = `/releases/${APP_VERSION_TAG}`;'
      '\n'
      r'export const WIN_EXE_FILENAME = `AI_NetController_HostAgent_${APP_VERSION_TAG}_win64.exe`;'
      '\n'
      r'export const WIN_ZIP_FILENAME = `AI_NetController_HostAgent_${APP_VERSION_TAG}_win64_portable.zip`;'
      '\n'
      r'export const APK_ARM64_FILENAME = `AI_NetController_${APP_VERSION_TAG}_arm64-v8a.apk`;'
      '\n'
      r'export const APK_UNIV_FILENAME = `AI_NetController_${APP_VERSION_TAG}.apk`;'
      '\n'
      '\n'
      r'export const WIN_EXE_URL = `${RELEASE_BASE_URL}/${WIN_EXE_FILENAME}`;'
      '\n'
      r'export const WIN_ZIP_URL = `${RELEASE_BASE_URL}/${WIN_ZIP_FILENAME}`;'
      '\n'
      r'export const APK_ARM64_URL = `${RELEASE_BASE_URL}/${APK_ARM64_FILENAME}`;'
      '\n'
      r'export const APK_UNIV_URL = `${RELEASE_BASE_URL}/${APK_UNIV_FILENAME}`;'
      '\n'
      r'export const RELEASE_MANIFEST_URL = `${RELEASE_BASE_URL}/RELEASE_MANIFEST.json`;'
      '\n'
      r'export const GITHUB_RELEASES_TAG_URL = `https://github.com/SemO2077/AI-NetController/releases/tag/${APP_VERSION_TAG}`;'
      '\n';
  return (content: content, eol: '\n');
}

({String content, String eol}) _renderMobileVersionDart(VersionMeta meta) {
  final String content =
      '// GENERATED FILE - DO NOT EDIT MANUALLY. Run `python scripts/sync_version.py`.\n'
      '// ignore_for_file: constant_identifier_names\n'
      '\n'
      "const String kAppVersion = '${meta.semver}';\n"
      "const String kAppVersionTag = '${meta.tag}';\n"
      "const String kAppVersionLabel = '${meta.betaLabel}';\n"
      "const String kAppVersionBetaShort = '${meta.label}';\n"
      'const int kAndroidVersionCode = ${meta.androidVersionCode};\n'
      'const int kProtocolVersion = ${meta.protocolVersion};\n'
      "const String kMinCompatibleClient = '${meta.minCompatibleClient}';\n"
      "const String kMinCompatibleAgent = '${meta.minCompatibleAgent}';\n"
      "const String kReleaseChannel = '${meta.channel}';\n"
      "const String RELEASE_MANIFEST_ED25519_PUBKEY_B64 = '${meta.pubkeyB64}';\n";
  return (content: content, eol: '\n');
}

/// Synchronizes (or checks) all 9 versioned files from `VERSION.json`.
SyncVersionResult syncAllVersions(
  Directory repoRoot, {
  bool checkOnly = false,
  StringSink? out,
  StringSink? err,
}) {
  final StringSink stdoutSink = out ?? stdout;
  final StringSink stderrSink = err ?? stderr;
  final VersionMeta meta = parseVersionManifest(repoRoot);

  File f(List<String> segments) => File(p.joinAll(<String>[repoRoot.path, ...segments]));

  final List<({File path, ({String content, String eol}) rendered})> targets =
      <({File path, ({String content, String eol}) rendered})>[
        (
          path: f(<String>['package.json']),
          rendered: _renderPackageJson(f(<String>['package.json']), meta),
        ),
        (
          path: f(<String>['package-lock.json']),
          rendered: _renderPackageLockJson(
            f(<String>['package-lock.json']),
            meta,
          ),
        ),
        (
          path: f(<String>['apps', 'mobile', 'pubspec.yaml']),
          rendered: _renderPubspecYaml(
            f(<String>['apps', 'mobile', 'pubspec.yaml']),
            meta,
          ),
        ),
        (
          path: f(<String>['agent', 'version_info.txt']),
          rendered: _renderVersionInfoTxt(
            f(<String>['agent', 'version_info.txt']),
            meta,
          ),
        ),
        (
          path: f(<String>['agent', 'app_manifest.xml']),
          rendered: _renderAppManifestXml(
            f(<String>['agent', 'app_manifest.xml']),
            meta,
          ),
        ),
        (
          path: f(<String>['agent', 'AppxManifest.xml']),
          rendered: _renderAppxManifestXml(
            f(<String>['agent', 'AppxManifest.xml']),
            meta,
          ),
        ),
        (
          path: f(<String>['agent', '_version.py']),
          rendered: _renderAgentVersionPy(meta),
        ),
        (
          path: f(<String>['apps', 'web', 'src', 'constants', 'version.ts']),
          rendered: _renderWebVersionTs(meta),
        ),
        (
          path: f(<String>['apps', 'mobile', 'lib', 'constants', 'version.dart']),
          rendered: _renderMobileVersionDart(meta),
        ),
      ];

  final List<String> changedOrDrifted = <String>[];
  for (final ({File path, ({String content, String eol}) rendered}) target
      in targets) {
    final String rel = p
        .relative(target.path.path, from: repoRoot.path)
        .replaceAll('\\', '/');
    final String? currentText = target.path.existsSync()
        ? target.path.readAsStringSync().replaceAll('\r\n', '\n')
        : null;
    if (currentText != target.rendered.content) {
      changedOrDrifted.add(rel);
      if (!checkOnly) {
        writePreservingEol(
          target.path,
          target.rendered.content,
          target.rendered.eol,
        );
      }
    }
  }

  if (checkOnly) {
    if (changedOrDrifted.isNotEmpty) {
      stderrSink.writeln(
        '[DRIFT] ${changedOrDrifted.length} file(s) out of sync with VERSION.json (${meta.semver}):',
      );
      for (final String rel in changedOrDrifted) {
        stderrSink.writeln('  - $rel');
      }
      stderrSink.writeln('Run: ainet sync-version');
      return SyncVersionResult(
        ok: false,
        semver: meta.semver,
        totalTargets: targets.length,
        changedOrDrifted: changedOrDrifted,
      );
    }
    stdoutSink.writeln(
      '[OK] All ${targets.length} versioned files match VERSION.json (${meta.semver}).',
    );
    return SyncVersionResult(
      ok: true,
      semver: meta.semver,
      totalTargets: targets.length,
      changedOrDrifted: const <String>[],
    );
  }

  if (changedOrDrifted.isNotEmpty) {
    stdoutSink.writeln(
      '[OK] Synchronized ${changedOrDrifted.length} file(s) to VERSION.json (${meta.semver}):',
    );
    for (final String rel in changedOrDrifted) {
      stdoutSink.writeln('  - $rel');
    }
  } else {
    stdoutSink.writeln(
      '[OK] All ${targets.length} versioned files already in sync with VERSION.json (${meta.semver}).',
    );
  }
  return SyncVersionResult(
    ok: true,
    semver: meta.semver,
    totalTargets: targets.length,
    changedOrDrifted: changedOrDrifted,
  );
}

class SyncVersionCommand extends Command<int> {
  SyncVersionCommand({this.out, this.err}) {
    argParser
      ..addFlag(
        'check',
        negatable: false,
        help: 'Verify zero version drift without modifying files.',
      )
      ..addOption(
        'root',
        help: 'Override repository root directory.',
      );
  }

  final StringSink? out;
  final StringSink? err;

  @override
  String get name => 'sync-version';

  @override
  String get description =>
      'Synchronize repository version files from root VERSION.json.';

  @override
  int run() {
    final bool checkOnly = argResults!['check'] as bool;
    final String? rootArg = argResults!['root'] as String?;
    final StringSink stderrSink = err ?? stderr;
    try {
      final Directory repoRoot = resolveRepoRoot(rootArg);
      final SyncVersionResult result = syncAllVersions(
        repoRoot,
        checkOnly: checkOnly,
        out: out,
        err: err,
      );
      return result.ok ? 0 : 1;
    } catch (e) {
      stderrSink.writeln('[ERROR] $e');
      return 2;
    }
  }
}
