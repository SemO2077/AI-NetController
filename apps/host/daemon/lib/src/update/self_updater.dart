/// Verified Atomic A/B Host Self-Updater for the C++20 Windows launcher shim.
///
/// Uses `packages/ainet_core`'s Ed25519 manifest verifier, SHA-256 verifier,
/// semver comparator, and multi-mirror fetcher; manages `%LOCALAPPDATA%\Programs\AI NetController\`:
///   - `staging/<ver>/`
///   - `versions/<ver>/` + `payload.json`
///   - `current.json`, `pending.json`, `previous.json`, `update_state.json`
///   - `--health-file <path>` atomic writer
///   - exit code `42` (`kExitCodeApplyUpdate`)
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ainet_core/updater.dart';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

const int kExitCodeApplyUpdate = 42;

class SelfUpdater {
  SelfUpdater({
    required this.installDir,
    this.appVersion = '0.140.0',
    this.publicKeyB64 = kDefaultReleaseManifestEd25519PubkeyB64,
    Directory? releasesSearchDir,
    UpdateTransport? transport,
  })  : _releasesSearchDir = releasesSearchDir,
        _fetcher = MultiMirrorReleaseFetcher(
          transport: transport ?? DefaultHttpUpdateTransport(),
          publicKeyB64: publicKeyB64,
        );

  static const int maxZipEntries = 4096;
  static const int maxZipTotalBytes = 512 * 1024 * 1024;
  static final RegExp _leadingVRe = RegExp(r'^v');
  static final RegExp _safeVerRe = RegExp(r'^[A-Za-z0-9._-]{1,64}$');

  final Directory installDir;
  final String appVersion;
  final String publicKeyB64;
  final Directory? _releasesSearchDir;
  final MultiMirrorReleaseFetcher _fetcher;

  Map<String, dynamic>? _cachedStatus;
  int _cachedStatusAtMs = 0;
  String? _cachedManifestKey;
  ({ReleaseManifest manifest, Map<String, dynamic> rawManifest, String signatureB64})?
      _cachedLocalManifest;

  void close() => _fetcher.close();

  void invalidateCache() {
    _cachedStatus = null;
    _cachedStatusAtMs = 0;
    _cachedManifestKey = null;
    _cachedLocalManifest = null;
  }

  static Directory resolveDefaultInstallDir({Map<String, String>? environment}) {
    final Map<String, String> env = environment ?? Platform.environment;
    final String? rootOverride = env['AINET_ROOT_DIR'];
    if (rootOverride != null && rootOverride.trim().isNotEmpty) {
      return Directory(rootOverride.trim());
    }
    if (Platform.isWindows) {
      final String base = env['LOCALAPPDATA'] ??
          p.join(env['USERPROFILE'] ?? Directory.current.path, 'AppData', 'Local');
      return Directory(p.join(base, 'Programs', 'AI NetController'));
    }
    final String home = env['HOME'] ?? Directory.current.path;
    return Directory(p.join(home, '.local', 'share', 'AI NetController'));
  }

  /// Atomically writes the `--health-file` JSON expected by `native/win/launcher_shim`.
  static bool writeHealthFile(
    String? healthFilePath, {
    required String version,
    int port = 0,
  }) {
    if (healthFilePath == null || healthFilePath.trim().isEmpty) return false;
    final File target = File(healthFilePath.trim());
    _atomicWriteJson(target, <String, dynamic>{
      'status': 'healthy',
      'version': version.replaceFirst(RegExp(r'^v'), ''),
      'port': port,
      'pid': pid,
      'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    });
    return true;
  }

  /// Reads A/B shim state files (`current.json`, `pending.json`, `previous.json`, `update_state.json`).
  Map<String, dynamic> getUpdateStatus({bool forceRefresh = false}) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!forceRefresh &&
        _cachedStatus != null &&
        (nowMs - _cachedStatusAtMs) < 2000) {
      return Map<String, dynamic>.from(_cachedStatus!);
    }

    Map<String, dynamic>? readJson(String name) {
      final File f = File(p.join(installDir.path, name));
      if (!f.existsSync()) return null;
      try {
        final Object? obj = jsonDecode(f.readAsStringSync());
        return obj is Map ? Map<String, dynamic>.from(obj) : null;
      } catch (_) {
        return null;
      }
    }

    final Map<String, dynamic>? cur = readJson('current.json');
    final Map<String, dynamic>? pend = readJson('pending.json');
    final Map<String, dynamic>? prev = readJson('previous.json');
    final Map<String, dynamic>? state = readJson('update_state.json');

    final String stateStr = (state?['state'] ?? 'IDLE').toString();
    final bool rolledBack = stateStr.toUpperCase().contains('ROLLBACK') ||
        (state?['lastEvent']?.toString().toUpperCase().contains('ROLLBACK') ?? false);
    final int bootAttempts = (pend?['bootAttempts'] is int)
        ? pend!['bootAttempts'] as int
        : 0;

    final Map<String, dynamic> res = <String, dynamic>{
      'install_dir': installDir.path,
      'state': stateStr,
      'current_version': cur?['version'],
      'pending_version': pend?['version'],
      'previous_version': prev?['version'],
      'boot_attempts': bootAttempts,
      // CamelCase mirrors for desktop_ui (#43)
      'currentVersion': cur?['version'] ?? appVersion,
      'pendingVersion': pend?['version'],
      'previousVersion': prev?['version'],
      'bootAttempts': bootAttempts,
      'progress': state?['progress'] is num ? (state!['progress'] as num).toDouble() : 0.0,
      'rolledBack': rolledBack,
      'message': (state?['lastError']?.toString().isNotEmpty ?? false)
          ? state!['lastError'].toString()
          : (state?['lastEvent']?.toString() ?? ''),
      'update_state': state ?? <String, dynamic>{},
    };
    _cachedStatus = res;
    _cachedStatusAtMs = nowMs;
    return Map<String, dynamic>.from(res);
  }

  /// Scans local `public/releases` and `<installDir>/updates` for the newest
  /// Ed25519-verified `RELEASE_MANIFEST.json` + `.sig`.
  ({ReleaseManifest manifest, Map<String, dynamic> rawManifest, String signatureB64})?
      findLocalReleaseManifest() {
    final List<Directory> roots = <Directory>[
      if (_releasesSearchDir != null) _releasesSearchDir,
      Directory(p.join(Directory.current.path, 'public', 'releases')),
      Directory(p.join(installDir.path, 'updates')),
    ];

    final List<({File manFile, File sigFile, FileStat manStat, FileStat sigStat})>
        discovered =
        <({File manFile, File sigFile, FileStat manStat, FileStat sigStat})>[];
    final StringBuffer sigKey = StringBuffer();

    for (final Directory root in roots) {
      if (!root.existsSync()) continue;
      for (final FileSystemEntity ent in root.listSync(recursive: true)) {
        if (ent is! File || p.basename(ent.path) != 'RELEASE_MANIFEST.json') {
          continue;
        }
        final File sigFile =
            File(p.join(ent.parent.path, 'RELEASE_MANIFEST.json.sig'));
        if (!sigFile.existsSync()) continue;
        final FileStat manSt = ent.statSync();
        final FileStat sigSt = sigFile.statSync();
        discovered.add((
          manFile: ent,
          sigFile: sigFile,
          manStat: manSt,
          sigStat: sigSt,
        ));
        sigKey
          ..write(ent.path)
          ..write('|')
          ..write(manSt.size)
          ..write('|')
          ..write(manSt.modified.millisecondsSinceEpoch)
          ..write('|')
          ..write(sigSt.size)
          ..write('|')
          ..write(sigSt.modified.millisecondsSinceEpoch)
          ..write(';');
      }
    }

    final String keyStr = sigKey.toString();
    if (keyStr.isEmpty) {
      _cachedManifestKey = '';
      _cachedLocalManifest = null;
      return null;
    }
    if (_cachedManifestKey == keyStr && _cachedLocalManifest != null) {
      return _cachedLocalManifest;
    }

    final List<({String ver, ReleaseManifest manifest, Map<String, dynamic> raw, String sig})>
        candidates =
        <({String ver, ReleaseManifest manifest, Map<String, dynamic> raw, String sig})>[];

    for (final entry in discovered) {
      try {
        final Uint8List rawBytes = entry.manFile.readAsBytesSync();
        final String sig = entry.sigFile.readAsStringSync().trim();
        final ReleaseManifest parsed = verifyAndParseManifest(
          rawManifestBytes: rawBytes,
          signatureB64: sig,
          publicKeyB64: publicKeyB64,
          sourceMirror: 'local',
        );
        final Map<String, dynamic> rawMap =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(rawBytes)) as Map);
        candidates.add((
          ver: parsed.version.replaceFirst(_leadingVRe, ''),
          manifest: parsed,
          raw: rawMap,
          sig: sig,
        ));
      } catch (_) {
        continue;
      }
    }

    if (candidates.isEmpty) {
      _cachedManifestKey = keyStr;
      _cachedLocalManifest = null;
      return null;
    }
    candidates.sort((a, b) => compareSemver(b.ver, a.ver));
    final best = candidates.first;
    final res = (
      manifest: best.manifest,
      rawManifest: best.raw,
      signatureB64: best.sig,
    );
    _cachedManifestKey = keyStr;
    _cachedLocalManifest = res;
    return res;
  }

  /// Fetches and Ed25519-verifies a manifest from [manifestUrl] (+ optional [sigUrl]).
  Future<({ReleaseManifest manifest, Map<String, dynamic> rawManifest, String signatureB64})>
      fetchAndVerifyManifest({
    required String manifestUrl,
    String? sigUrl,
  }) async {
    final Uri manUri = Uri.parse(manifestUrl);
    final Uri sigUri = Uri.parse(sigUrl ?? '$manifestUrl.sig');
    final ({ReleaseManifest manifest, String signatureB64}) res =
        await _fetcher.fetchVerifiedManifest(
      <ReleaseMirrorTarget>[
        ReleaseMirrorTarget(
          name: 'direct',
          manifestUri: manUri,
          sigUri: sigUri,
        ),
      ],
    );
    return (
      manifest: res.manifest,
      rawManifest: _manifestToMap(res.manifest),
      signatureB64: res.signatureB64,
    );
  }

  static Map<String, dynamic> _manifestToMap(ReleaseManifest m) =>
      <String, dynamic>{
        'schemaVersion': m.schemaVersion,
        'version': m.version,
        'tag': m.tag,
        'releaseName': m.releaseName,
        'channel': m.channel,
        'protocolVersion': m.protocolVersion,
        'minCompatibleClient': m.minCompatibleClient,
        'minCompatibleAgent': m.minCompatibleAgent,
        'publishedAt': m.publishedAt,
        'mirrors': m.mirrors,
        'artifacts':
            m.artifacts.map((ReleaseArtifact a) => a.toJson()).toList(),
      };

  /// Verifies an inline manifest map + base64 signature under Ed25519.
  ReleaseManifest? verifyInlineManifest(
    Map<String, dynamic> rawManifest,
    String sigB64,
  ) {
    try {
      final Uint8List encoded = Uint8List.fromList(utf8.encode(jsonEncode(rawManifest)));
      return verifyAndParseManifest(
        rawManifestBytes: encoded,
        signatureB64: sigB64,
        publicKeyB64: publicKeyB64,
        sourceMirror: 'inline',
      );
    } catch (_) {
      return null;
    }
  }

  /// Verifies manifest Ed25519 + artifact SHA-256, extracts to `staging/<ver>/`,
  /// writes `payload.json`, promotes atomically to `versions/<ver>/`, and writes
  /// `pending.json` + `update_state.json`.
  Future<Map<String, dynamic>> stageAndPromoteUpdate({
    required Map<String, dynamic> rawManifest,
    required String sigB64,
    List<String> extraDownloadUrls = const <String>[],
    File? localArtifactFile,
  }) async {
    final ReleaseManifest? verified = verifyInlineManifest(rawManifest, sigB64);
    if (verified == null) {
      throw const FormatException('Ed25519 manifest signature verification failed');
    }

    final String rawVer =
        verified.version.trim().replaceFirst(_leadingVRe, '');
    if (SemVer.tryParse(rawVer) == null || !_safeVerRe.hasMatch(rawVer)) {
      throw FormatException('Invalid manifest version: $rawVer');
    }

    final ReleaseArtifact? artifact =
        selectArtifactForPlatform(verified, targetPlatform: 'windows');
    if (artifact == null) {
      throw StateError('No Windows Host Agent artifact present in manifest');
    }
    if (artifact.sha256.trim().isEmpty) {
      throw StateError('Manifest artifact missing sha256');
    }

    final String fname = p.basename(
      artifact.filename.isNotEmpty ? artifact.filename : 'payload.zip',
    );

    final Directory stagingRoot = Directory(p.join(installDir.path, 'staging'));
    final Directory versionsRoot = Directory(p.join(installDir.path, 'versions'));
    final Directory stageDir = Directory(p.join(stagingRoot.path, rawVer));
    final Directory versionDir = Directory(p.join(versionsRoot.path, rawVer));

    if (stageDir.existsSync()) {
      stageDir.deleteSync(recursive: true);
    }
    stageDir.createSync(recursive: true);
    versionsRoot.createSync(recursive: true);

    final File stagedArchive = File(p.join(stageDir.path, fname));
    try {
      if (localArtifactFile != null) {
        if (!localArtifactFile.existsSync()) {
          throw FileSystemException(
            'Local artifact not found',
            localArtifactFile.path,
          );
        }
        localArtifactFile.copySync(stagedArchive.path);
      } else {
        await _fetcher.downloadAndVerifyArtifact(
          manifest: verified,
          artifact: artifact,
          destination: stagedArchive,
          extraUrls: extraDownloadUrls,
        );
      }

      final bool shaOk = await verifyFileSha256(stagedArchive, artifact.sha256);
      if (!shaOk) {
        throw StateError('SHA-256 verification failed for $fname');
      }

      if (fname.toLowerCase().endsWith('.zip')) {
        safeExtractZip(stagedArchive, stageDir);
        try {
          stagedArchive.deleteSync();
        } catch (_) {}
      } else if (fname.toLowerCase().endsWith('.exe')) {
        final File targetExe =
            File(p.join(stageDir.path, 'AI_NetController_HostAgent.exe'));
        if (p.canonicalize(stagedArchive.path) != p.canonicalize(targetExe.path)) {
          stagedArchive.renameSync(targetExe.path);
        }
      }

      final ({String entrypoint, List<String> args}) entry =
          _locateStagedEntrypoint(stageDir);

      _atomicWriteJson(
        File(p.join(stageDir.path, 'payload.json')),
        <String, dynamic>{
          'version': rawVer,
          'entrypoint': entry.entrypoint,
          'args': entry.args,
          'sha256': artifact.sha256.toLowerCase(),
        },
      );

      // Promote staging/<ver> -> versions/<ver>
      if (versionDir.existsSync()) {
        final Directory backup = Directory(p.join(
          versionsRoot.path,
          '.prev.$rawVer.${Random.secure().nextInt(0xFFFFFF)}',
        ));
        versionDir.renameSync(backup.path);
        try {
          backup.deleteSync(recursive: true);
        } catch (_) {}
      }
      stageDir.renameSync(versionDir.path);

      final File pendingFile = File(p.join(installDir.path, 'pending.json'));
      final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      _atomicWriteJson(pendingFile, <String, dynamic>{
        'version': rawVer,
        'bootAttempts': 0,
        'stagedAt': nowSec,
      });
      _atomicWriteJson(
        File(p.join(installDir.path, 'update_state.json')),
        <String, dynamic>{
          'state': 'PENDING_VERIFY',
          'targetVersion': rawVer,
          'pendingVersion': rawVer,
          'currentVersion': appVersion,
          'updatedAt': nowSec,
        },
      );
      invalidateCache();

      return <String, dynamic>{
        'ok': true,
        'version': rawVer,
        'version_dir': versionDir.path,
        'pending_path': pendingFile.path,
        'exit_code': kExitCodeApplyUpdate,
      };
    } catch (_) {
      try {
        if (stageDir.existsSync()) stageDir.deleteSync(recursive: true);
      } catch (_) {}
      rethrow;
    }
  }

  /// Safely extracts a ZIP archive with ZipSlip, symlink, file-count, and zip-bomb caps.
  static void safeExtractZip(File zipFile, Directory destDir) {
    final String destRoot = p.canonicalize(destDir.path);
    final InputFileStream inputStream = InputFileStream(zipFile.path);
    try {
      final Archive archive = ZipDecoder().decodeBuffer(inputStream);
      if (archive.files.length > maxZipEntries) {
        throw FormatException(
          'ZIP archive exceeds maximum entry count ($maxZipEntries)',
        );
      }
      int totalExtractedBytes = 0;
      for (final ArchiveFile entry in archive.files) {
        if (entry.isSymbolicLink || ((entry.mode & 0xF000) == 0xA000)) {
          throw FormatException('Symbolic link blocked in ZIP: ${entry.name}');
        }
        final String normName = entry.name.replaceAll('\\', '/');
        if (normName.isEmpty ||
            normName.startsWith('/') ||
            normName.split('/').first.contains(':')) {
          throw FormatException('Unsafe zip entry path: ${entry.name}');
        }
        final String targetPath = p.canonicalize(p.join(destRoot, normName));
        if (targetPath != destRoot && !p.isWithin(destRoot, targetPath)) {
          throw FormatException('ZipSlip traversal blocked: ${entry.name}');
        }
        if (entry.isFile) {
          if (totalExtractedBytes + entry.size > maxZipTotalBytes) {
            throw FormatException(
              'ZIP extracted payload exceeds $maxZipTotalBytes byte safety limit',
            );
          }
          final File outFile = File(targetPath);
          outFile.parent.createSync(recursive: true);
          final OutputFileStream outStream = OutputFileStream(outFile.path);
          try {
            entry.writeContent(outStream);
          } finally {
            outStream.closeSync();
          }
          totalExtractedBytes += outFile.lengthSync();
          if (totalExtractedBytes > maxZipTotalBytes) {
            throw FormatException(
              'ZIP extracted payload exceeds $maxZipTotalBytes byte safety limit',
            );
          }
        } else {
          Directory(targetPath).createSync(recursive: true);
        }
      }
    } finally {
      inputStream.closeSync();
    }
  }

  static ({String entrypoint, List<String> args}) _locateStagedEntrypoint(
    Directory stageDir,
  ) {
    final List<String> preferred = <String>[
      'ainet_host.exe',
      'AI_NetController_HostAgent.exe',
      p.join('AI_NetController_HostAgent', 'AI_NetController_HostAgent.exe'),
    ];
    for (final String rel in preferred) {
      if (File(p.join(stageDir.path, rel)).existsSync()) {
        return (entrypoint: rel.replaceAll('\\', '/'), args: const <String>[]);
      }
    }
    final List<File> exes = stageDir
        .listSync(recursive: true)
        .whereType<File>()
        .where((File f) => f.path.toLowerCase().endsWith('.exe'))
        .toList()
      ..sort((File a, File b) => a.path.compareTo(b.path));
    if (exes.isNotEmpty) {
      final String rel =
          p.relative(exes.first.path, from: stageDir.path).replaceAll('\\', '/');
      return (entrypoint: rel, args: const <String>[]);
    }
    throw FileSystemException(
      'No runnable Host Agent entrypoint found in staged payload',
      stageDir.path,
    );
  }

  static void _atomicWriteJson(File target, Map<String, dynamic> data) {
    if (!target.parent.existsSync()) {
      target.parent.createSync(recursive: true);
    }
    final File tmp = File(
      '${target.path}.tmp.$pid.${Random.secure().nextInt(0x7FFFFFFF)}',
    );
    final String text = '${const JsonEncoder.withIndent('  ').convert(data)}\n';
    try {
      tmp.writeAsStringSync(text, flush: true);
      tmp.renameSync(target.path);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }
}
