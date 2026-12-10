import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;

const String kDefaultGithubRepo = 'SemO2077/AI-NetController';
const String kDefaultGitlabHost = 'https://gitlab.com';
const String kDefaultGitlabProject = '88645417';
const String kDefaultReleaseTag = 'v0.130.0';

final RegExp kSemverTagRe = RegExp(
  r'^v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
);
final RegExp kSemverCoreRe = RegExp(
  r'^([0-9]+)\.([0-9]+)\.([0-9]+)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
);
final RegExp kGithubRepoRe = RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$');
final RegExp kSha256HexRe = RegExp(r'^[0-9a-fA-F]{64}$');

/// Finds the repository root by walking upward from CWD
/// looking for `VERSION.json` or `package.json` + `packages/`.
Directory resolveRepoRoot([String? explicitRoot]) {
  if (explicitRoot != null && explicitRoot.trim().isNotEmpty) {
    final Directory dir = Directory(explicitRoot).absolute;
    if (!dir.existsSync()) {
      throw FileSystemException('Repository root does not exist', explicitRoot);
    }
    return dir;
  }

  Directory cur = Directory.current.absolute;
  while (true) {
    final File versionFile = File(p.join(cur.path, 'VERSION.json'));
    final Directory packagesDir = Directory(p.join(cur.path, 'packages'));
    if (versionFile.existsSync() || packagesDir.existsSync()) {
      return cur;
    }
    final Directory parent = cur.parent;
    if (parent.path == cur.path) {
      break;
    }
    cur = parent;
  }
  return Directory.current.absolute;
}

/// Loads root `VERSION.json` as a map, returning empty map if missing or invalid.
Map<String, dynamic> loadVersionManifest(Directory repoRoot) {
  final File versionFile = File(p.join(repoRoot.path, 'VERSION.json'));
  if (!versionFile.existsSync()) return <String, dynamic>{};
  try {
    final Object? decoded = jsonDecode(versionFile.readAsStringSync());
    if (decoded is Map) {
      return Map<String, dynamic>.from(decoded);
    }
  } catch (_) {
    // Fall through to empty map to mirror scripts/_release_common.py.
  }
  return <String, dynamic>{};
}

/// Returns persistent local signing keys directory outside git.
Directory getKeysDir({Map<String, String>? environment}) {
  final Map<String, String> env = environment ?? Platform.environment;
  final String override = (env['AI_KEYS_DIR'] ?? '').trim();
  if (override.isNotEmpty) {
    return Directory(override);
  }
  if (Platform.isWindows) {
    final String localAppData = (env['LOCALAPPDATA'] ?? '').trim();
    final String base = localAppData.isNotEmpty
        ? localAppData
        : p.join(env['USERPROFILE'] ?? '.', 'AppData', 'Local');
    return Directory(p.join(base, 'AI NetController', 'keys'));
  }
  final String xdgData = (env['XDG_DATA_HOME'] ?? '').trim();
  final String home = (env['HOME'] ?? '.').trim();
  final String base = xdgData.isNotEmpty
      ? xdgData
      : p.join(home, '.local', 'share');
  return Directory(p.join(base, 'AI NetController', 'keys'));
}

/// Parses `key=value` pairs from `<keysDir>/keys.env` if present.
Map<String, String> loadKeysEnv(Directory keysDir) {
  final File target = File(p.join(keysDir.path, 'keys.env'));
  final Map<String, String> result = <String, String>{};
  if (!target.existsSync()) return result;
  try {
    for (final String rawLine in target.readAsLinesSync()) {
      final String line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#') || !line.contains('=')) {
        continue;
      }
      final int eq = line.indexOf('=');
      final String k = line.substring(0, eq).trim();
      String v = line.substring(eq + 1).trim();
      if (v.length >= 2 &&
          ((v.startsWith('"') && v.endsWith('"')) ||
              (v.startsWith("'") && v.endsWith("'")))) {
        v = v.substring(1, v.length - 1);
      }
      if (k.isNotEmpty) {
        result[k] = v;
      }
    }
  } catch (_) {
    // Ignore unreadable keys.env
  }
  return result;
}

/// Reads `VERSION.json` (falling back to `package.json`) and returns a `'vX.Y.Z'` tag.
String getReleaseTag(
  Directory repoRoot, {
  String defaultTag = kDefaultReleaseTag,
}) {
  final Map<String, dynamic> manifest = loadVersionManifest(repoRoot);
  final String semver = (manifest['semver'] ?? '').toString().trim();
  if (semver.isNotEmpty) {
    final String tag = semver.startsWith('v') ? semver : 'v$semver';
    if (kSemverTagRe.hasMatch(tag)) return tag;
  }

  final File pkgJson = File(p.join(repoRoot.path, 'package.json'));
  if (pkgJson.existsSync()) {
    try {
      final Object? decoded = jsonDecode(pkgJson.readAsStringSync());
      if (decoded is Map) {
        final String ver = (decoded['version'] ?? '').toString().trim();
        if (ver.isNotEmpty) {
          final String tag = ver.startsWith('v') ? ver : 'v$ver';
          if (kSemverTagRe.hasMatch(tag)) return tag;
        }
      }
    } catch (_) {
      // Ignore malformed package.json
    }
  }
  return defaultTag;
}

/// Validates a release tag against strict semver format to prevent path traversal.
String validateReleaseTag(String tag) {
  final String cleaned = tag.trim();
  if (!kSemverTagRe.hasMatch(cleaned)) {
    throw ArgumentError('Invalid release tag format (expected vX.Y.Z): $tag');
  }
  return cleaned;
}

/// Resolves `public/releases/<tag>` and verifies strict containment under `public/releases`.
Directory resolveReleaseDir(Directory repoRoot, String tag) {
  final String validTag = validateReleaseTag(tag);
  final String releasesBase = p.canonicalize(
    p.join(repoRoot.path, 'public', 'releases'),
  );
  // Ensure releasesBase exists when canonicalizing, or fall back to normalize.
  final Directory baseDir = Directory(p.join(repoRoot.path, 'public', 'releases'));
  final String baseResolved = baseDir.existsSync()
      ? baseDir.resolveSymbolicLinksSync()
      : p.normalize(baseDir.absolute.path);
  final String targetPath = p.normalize(p.join(baseResolved, validTag));
  if (!p.isWithin(baseResolved, targetPath)) {
    throw ArgumentError('Release path escapes releases root: $targetPath ($releasesBase)');
  }
  return Directory(targetPath);
}

/// Formats e.g. `'v0.130.0'` -> `'Beta 0.130.00'`.
String formatBetaLabel(String tag) {
  final String ver = tag.startsWith('v') ? tag.substring(1) : tag;
  final String core = ver.split('-').first;
  final List<String> parts = core
      .split('.')
      .take(3)
      .where((String seg) => seg.isNotEmpty && int.tryParse(seg) != null)
      .toList();
  if (parts.length == 3 && parts[0] == '0') {
    final int minor = int.parse(parts[1]);
    final int patch = int.parse(parts[2]);
    return 'Beta 0.${minor.toString().padLeft(2, '0')}.${patch.toString().padLeft(2, '0')}';
  }
  return 'v$ver';
}

/// Computes Android `versionName` and monotonic numeric `versionCode` from a semver tag.
({String versionName, int versionCode}) versionNameAndCode(String tag) {
  final String ver = tag.startsWith('v') ? tag.substring(1) : tag;
  final String core = ver.split('-').first;
  final List<int> parts = core
      .split('.')
      .take(3)
      .map(int.tryParse)
      .whereType<int>()
      .toList();
  if (parts.length == 3) {
    final int code = parts[0] * 1000000 + parts[1] * 1000 + parts[2];
    final String name = parts[0] == 0
        ? '0.${parts[1].toString().padLeft(2, '0')}.${parts[2].toString().padLeft(2, '0')}-beta'
        : ver;
    return (versionName: name, versionCode: code);
  }
  return (versionName: ver, versionCode: 130000);
}

/// Formats byte count cleanly as `X.XX MB` or `X.X KB`.
String formatSize(int sizeBytes) {
  if (sizeBytes >= 1024 * 1024) {
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
  return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
}

/// Streams a file and returns its lowercase SHA-256 hex digest.
Future<String> sha256File(File file) async {
  final crypto_pkg.Digest digest = await crypto_pkg.sha256
      .bind(file.openRead())
      .first;
  return digest.toString().toLowerCase();
}

/// Synchronous SHA-256 hex digest for small/medium files.
String sha256FileSync(File file) {
  final List<int> bytes = file.readAsBytesSync();
  return crypto_pkg.sha256.convert(bytes).toString().toLowerCase();
}

/// Extracts numeric segments for version sorting (e.g., `'35.0.0' > '9.0.0'`).
List<int> parseVersionTuple(String label) {
  final Iterable<Match> matches = RegExp(r'\d+').allMatches(label);
  final List<int> nums = matches
      .map((Match m) => int.tryParse(m.group(0)!) ?? 0)
      .toList();
  return nums.isEmpty ? <int>[0] : nums;
}

int compareVersionTuples(List<int> a, List<int> b) {
  final int len = a.length > b.length ? a.length : b.length;
  for (int i = 0; i < len; i++) {
    final int va = i < a.length ? a[i] : 0;
    final int vb = i < b.length ? b[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  return 0;
}

/// Ensures a URL uses HTTPS (and optionally matches an exact allowed hostname).
Uri validateHttpsUrl(String url, {Set<String>? allowedHosts}) {
  final Uri? uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      uri.host.isEmpty) {
    throw ArgumentError('Refusing non-HTTPS URL: $url');
  }
  final String host = uri.host.toLowerCase();
  if (allowedHosts != null && !allowedHosts.contains(host)) {
    throw ArgumentError('Host $host is not in allowlist $allowedHosts');
  }
  return uri;
}

/// RFC 3986 strict component encoding matching Python `urllib.parse.quote(s, safe="")`.
String urlQuoteStrict(String input) {
  final List<int> bytes = utf8.encode(input);
  final StringBuffer out = StringBuffer();
  for (final int b in bytes) {
    final bool isUnreserved =
        (b >= 0x41 && b <= 0x5A) || // A-Z
        (b >= 0x61 && b <= 0x7A) || // a-z
        (b >= 0x30 && b <= 0x39) || // 0-9
        b == 0x2D || // -
        b == 0x5F || // _
        b == 0x2E || // .
        b == 0x7E; // ~
    if (isUnreserved) {
      out.writeCharCode(b);
    } else {
      out.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return out.toString();
}

/// Writes bytes atomically via a temporary file in the same directory + rename.
void atomicWriteBytesSync(File target, List<int> data) {
  target.parent.createSync(recursive: true);
  final String tmpPath = p.join(
    target.parent.path,
    '.${p.basename(target.path)}.${pid}_${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  final File tmp = File(tmpPath);
  try {
    final RandomAccessFile raf = tmp.openSync(mode: FileMode.writeOnly);
    try {
      raf.writeFromSync(data);
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
    tmp.renameSync(target.path);
  } catch (_) {
    if (tmp.existsSync()) {
      try {
        tmp.deleteSync();
      } catch (_) {}
    }
    rethrow;
  }
}

/// Writes UTF-8 text atomically.
void atomicWriteTextSync(File target, String content) {
  atomicWriteBytesSync(target, utf8.encode(content));
}

/// Reads text normalizing CRLF to LF and reporting original line ending (`\r\n` or `\n`).
({String text, String eol}) readWithEol(File path) {
  final List<int> raw = path.readAsBytesSync();
  bool hasCrlf = false;
  for (int i = 0; i < raw.length - 1; i++) {
    if (raw[i] == 0x0D && raw[i + 1] == 0x0A) {
      hasCrlf = true;
      break;
    }
  }
  final String text = utf8.decode(raw).replaceAll('\r\n', '\n');
  return (text: text, eol: hasCrlf ? '\r\n' : '\n');
}

/// Writes text preserving the specified line ending (`\r\n` or `\n`) atomically.
void writePreservingEol(File path, String text, String eol) {
  final String normalized = text.replaceAll('\r\n', '\n');
  final String finalStr = eol == '\r\n'
      ? normalized.replaceAll('\n', '\r\n')
      : normalized;
  atomicWriteBytesSync(path, utf8.encode(finalStr));
}

/// Pretty JSON encoder matching Python's `json.dumps(obj, indent=2, sort_keys=..., ensure_ascii=...)`.
String prettyJsonEncode(
  Object? value, {
  bool sortKeys = false,
  bool ensureAscii = false,
}) {
  final StringBuffer buf = StringBuffer();
  _writePrettyJson(buf, value, 0, sortKeys: sortKeys, ensureAscii: ensureAscii);
  return buf.toString();
}

void _writePrettyJson(
  StringBuffer buf,
  Object? value,
  int depth, {
  required bool sortKeys,
  required bool ensureAscii,
}) {
  if (value == null) {
    buf.write('null');
  } else if (value is bool) {
    buf.write(value ? 'true' : 'false');
  } else if (value is num) {
    if (!value.isFinite) {
      buf.write('null');
    } else {
      buf.write(jsonEncode(value));
    }
  } else if (value is String) {
    _writeJsonString(buf, value, ensureAscii: ensureAscii);
  } else if (value is List) {
    if (value.isEmpty) {
      buf.write('[]');
      return;
    }
    buf.write('[\n');
    final String childIndent = '  ' * (depth + 1);
    for (int i = 0; i < value.length; i++) {
      buf.write(childIndent);
      _writePrettyJson(
        buf,
        value[i],
        depth + 1,
        sortKeys: sortKeys,
        ensureAscii: ensureAscii,
      );
      if (i + 1 < value.length) buf.write(',');
      buf.write('\n');
    }
    buf.write('${'  ' * depth}]');
  } else if (value is Map) {
    if (value.isEmpty) {
      buf.write('{}');
      return;
    }
    final List<String> keys = value.keys
        .map((Object? k) => k.toString())
        .toList();
    if (sortKeys) {
      keys.sort();
    }
    buf.write('{\n');
    final String childIndent = '  ' * (depth + 1);
    for (int i = 0; i < keys.length; i++) {
      final String k = keys[i];
      buf.write(childIndent);
      _writeJsonString(buf, k, ensureAscii: ensureAscii);
      buf.write(': ');
      _writePrettyJson(
        buf,
        value[k],
        depth + 1,
        sortKeys: sortKeys,
        ensureAscii: ensureAscii,
      );
      if (i + 1 < keys.length) buf.write(',');
      buf.write('\n');
    }
    buf.write('${'  ' * depth}}');
  } else {
    _writeJsonString(buf, value.toString(), ensureAscii: ensureAscii);
  }
}

void _writeJsonString(
  StringBuffer buf,
  String s, {
  required bool ensureAscii,
}) {
  buf.write('"');
  for (int i = 0; i < s.length; i++) {
    final int code = s.codeUnitAt(i);
    switch (code) {
      case 0x22:
        buf.write(r'\"');
      case 0x5C:
        buf.write(r'\\');
      case 0x08:
        buf.write(r'\b');
      case 0x0C:
        buf.write(r'\f');
      case 0x0A:
        buf.write(r'\n');
      case 0x0D:
        buf.write(r'\r');
      case 0x09:
        buf.write(r'\t');
      default:
        if (code < 0x20 || (ensureAscii && code > 0x7E)) {
          buf.write('\\u${code.toRadixString(16).padLeft(4, '0')}');
        } else {
          buf.writeCharCode(code);
        }
    }
  }
  buf.write('"');
}

/// Verifies binary artifacts against `SHA256SUMS.txt` before publishing.
/// Fails closed if `SHA256SUMS.txt` is missing when binary artifacts exist.
Future<({bool ok, List<String> errors})> verifyReleaseChecksums(
  Directory releaseDir,
  List<String> filenames,
) async {
  final File sumsFile = File(p.join(releaseDir.path, 'SHA256SUMS.txt'));
  final List<String> binaryFiles = filenames
      .where(
        (String f) =>
            f.endsWith('.exe') ||
            f.endsWith('.apk') ||
            f.endsWith('.zip') ||
            f.endsWith('.msix'),
      )
      .toList();
  if (binaryFiles.isEmpty) {
    return (ok: true, errors: <String>[]);
  }
  if (!sumsFile.existsSync()) {
    return (
      ok: false,
      errors: <String>[
        'Missing ${p.basename(sumsFile.path)} for binary verification',
      ],
    );
  }

  final Map<String, String> expected = <String, String>{};
  for (final String raw in sumsFile.readAsLinesSync()) {
    final String line = raw.trim();
    if (line.isEmpty) continue;
    final Match? m = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(.+)$').firstMatch(line);
    if (m != null) {
      expected[m.group(2)!.trim()] = m.group(1)!.toLowerCase();
    }
  }

  final List<String> errors = <String>[];
  for (final String fname in binaryFiles) {
    final File f = File(p.join(releaseDir.path, fname));
    if (!expected.containsKey(fname)) {
      errors.add('No SHA-256 entry in SHA256SUMS.txt for $fname');
      continue;
    }
    if (!f.existsSync()) {
      errors.add('Artifact file missing on disk: $fname');
      continue;
    }
    final String actual = await sha256File(f);
    if (actual != expected[fname]) {
      errors.add(
        'SHA-256 mismatch for $fname: expected ${expected[fname]!.substring(0, 16)}..., got ${actual.substring(0, 16)}...',
      );
    }
  }
  return (ok: errors.isEmpty, errors: errors);
}

/// Restricts filesystem ACLs to current user (+ SYSTEM on Windows) or 0700/0600 on POSIX.
Future<void> hardenPathAcl(String path, {required bool isDirectory}) async {
  if (Platform.isWindows) {
    try {
      final String username =
          Platform.environment['USERNAME'] ?? Platform.environment['USER'] ?? '';
      if (username.isEmpty) return;
      final String userGrant = isDirectory
          ? '$username:(OI)(CI)F'
          : '$username:F';
      final String systemGrant = isDirectory ? 'SYSTEM:(OI)(CI)F' : 'SYSTEM:F';
      await Process.run('icacls', <String>[
        path,
        '/inheritance:r',
        '/grant:r',
        userGrant,
        '/grant:r',
        systemGrant,
      ]);
    } catch (_) {
      // Best-effort ACL hardening
    }
  } else {
    try {
      await Process.run('chmod', <String>[
        isDirectory ? '700' : '600',
        path,
      ]);
    } catch (_) {
      // Best-effort chmod
    }
  }
}

/// Resolves an executable on PATH (checking Windows `.exe`/`.bat`/`.cmd` extensions).
String? which(String command) {
  final String pathEnv = Platform.environment['PATH'] ?? '';
  final String sep = Platform.isWindows ? ';' : ':';
  final List<String> exts = Platform.isWindows
      ? <String>['', '.exe', '.cmd', '.bat']
      : <String>[''];
  for (final String dir in pathEnv.split(sep)) {
    if (dir.trim().isEmpty) continue;
    for (final String ext in exts) {
      final String candidate = p.join(
        dir.trim(),
        command.endsWith(ext) ? command : '$command$ext',
      );
      final File f = File(candidate);
      if (f.existsSync()) {
        return f.absolute.path;
      }
    }
  }
  return null;
}

/// Formats an artifact specification tuple for a release tag.
List<({String filename, String platform, String kind, String abi})>
artifactSpecsForTag(String relTag) =>
    <({String filename, String platform, String kind, String abi})>[
      (
        filename: 'AI_NetController_HostAgent_${relTag}_win64.exe',
        platform: 'Windows 10/11 x64 (Standalone Host Agent .EXE)',
        kind: 'exe',
        abi: 'x86_64',
      ),
      (
        filename: 'AI_NetController_Launcher_${relTag}_win64.exe',
        platform: 'Windows 10/11 x64 (A/B Self-Updater Launcher Shim .EXE)',
        kind: 'exe',
        abi: 'x86_64',
      ),
      (
        filename: 'AI_NetController_HostAgent_${relTag}_win64_portable.zip',
        platform:
            'Windows x64 Portable Bundle (Host Daemon + Native GPU/Win32 DLL + A/B Launcher + Web SPA)',
        kind: 'zip',
        abi: 'x86_64',
      ),
      (
        filename: 'AI_NetController_${relTag}_arm64-v8a.apk',
        platform: 'Android 7-16 arm64-v8a (Mobile Companion .APK)',
        kind: 'apk',
        abi: 'arm64-v8a',
      ),
      (
        filename: 'AI_NetController_$relTag.apk',
        platform: 'Android Universal (Mobile Companion .APK)',
        kind: 'apk',
        abi: 'universal',
      ),
    ];
