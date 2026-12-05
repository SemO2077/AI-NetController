import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:meta/meta.dart';

import '../crypto/ed25519.dart';
import '../crypto/memory_zeroize.dart';

/// Default embedded Ed25519 release-manifest public key (32-byte raw, base64)
/// matching `VERSION.json` (`releaseManifestEd25519PubkeyB64`).
const String kDefaultReleaseManifestEd25519PubkeyB64 =
    '4syU9xnzPSZecr7xEWZ1/xIGZWCa71S5PQKzRH8XtpI=';

/// Single downloadable artifact inside a Schema-v2 `RELEASE_MANIFEST.json`.
@immutable
class ReleaseArtifact {
  final String filename;
  final String kind;
  final String abi;
  final String platform;
  final int sizeBytes;
  final String sizeFormatted;
  final String sha256;
  final String downloadUrl;
  final Map<String, String> mirrors;

  const ReleaseArtifact({
    required this.filename,
    required this.kind,
    required this.abi,
    required this.platform,
    required this.sizeBytes,
    required this.sizeFormatted,
    required this.sha256,
    required this.downloadUrl,
    this.mirrors = const <String, String>{},
  });

  factory ReleaseArtifact.fromJson(Map<String, dynamic> json) {
    final String fname = (json['filename'] ?? '').toString().trim();
    String abi = (json['abi'] ?? '').toString().trim().toLowerCase();
    final String kind = (json['kind'] ?? '').toString().trim().toLowerCase();
    if (abi.isEmpty && kind == 'apk') {
      if (fname.contains('arm64-v8a')) {
        abi = 'arm64-v8a';
      } else if (fname.contains('armeabi-v7a')) {
        abi = 'armeabi-v7a';
      } else if (fname.contains('x86_64')) {
        abi = 'x86_64';
      } else {
        abi = 'universal';
      }
    }
    final Map<String, String> mirrors = <String, String>{};
    if (json['mirrors'] is Map) {
      for (final MapEntry<dynamic, dynamic> e
          in (json['mirrors'] as Map).entries) {
        final String u = (e.value ?? '').toString().trim();
        if (u.isNotEmpty) {
          mirrors[e.key.toString()] = u;
        }
      }
    }
    return ReleaseArtifact(
      filename: fname,
      kind: kind,
      abi: abi,
      platform: (json['platform'] ?? '').toString().trim(),
      sizeBytes: json['sizeBytes'] is num ? (json['sizeBytes'] as num).toInt() : 0,
      sizeFormatted: (json['sizeFormatted'] ?? '').toString().trim(),
      sha256: (json['sha256'] ?? '').toString().trim().toLowerCase(),
      downloadUrl: (json['downloadUrl'] ?? '').toString().trim(),
      mirrors: Map<String, String>.unmodifiable(mirrors),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'filename': filename,
        'kind': kind,
        'abi': abi,
        'platform': platform,
        'sizeBytes': sizeBytes,
        'sizeFormatted': sizeFormatted,
        'sha256': sha256,
        'downloadUrl': downloadUrl,
        'mirrors': mirrors,
      };
}

/// Verified Schema-v2 `RELEASE_MANIFEST.json` representation.
@immutable
class ReleaseManifest {
  final int schemaVersion;
  final String version;
  final String tag;
  final String releaseName;
  final String channel;
  final int protocolVersion;
  final String minCompatibleClient;
  final String minCompatibleAgent;
  final int androidVersionCode;
  final String androidCertSha256;
  final String publishedAt;
  final Map<String, String> mirrors;
  final List<ReleaseArtifact> artifacts;
  final String sourceMirror;

  const ReleaseManifest({
    required this.schemaVersion,
    required this.version,
    required this.tag,
    required this.releaseName,
    required this.channel,
    required this.protocolVersion,
    required this.minCompatibleClient,
    required this.minCompatibleAgent,
    required this.androidVersionCode,
    required this.androidCertSha256,
    required this.publishedAt,
    required this.mirrors,
    required this.artifacts,
    this.sourceMirror = 'unknown',
  });

  factory ReleaseManifest.fromJson(
    Map<String, dynamic> json, {
    String sourceMirror = 'unknown',
  }) {
    final String tag = (json['tag'] ?? json['version'] ?? '').toString().trim();
    final String verRaw = (json['version'] ?? tag).toString().trim();
    final String version = verRaw.replaceFirst(RegExp(r'^[vV]'), '');
    final Map<String, String> mirrors = <String, String>{};
    if (json['mirrors'] is Map) {
      for (final MapEntry<dynamic, dynamic> e
          in (json['mirrors'] as Map).entries) {
        final String s = (e.value ?? '').toString().trim();
        if (s.isNotEmpty) {
          mirrors[e.key.toString()] = s;
        }
      }
    }
    final List<ReleaseArtifact> artifacts = <ReleaseArtifact>[];
    if (json['artifacts'] is List) {
      for (final Object? item in json['artifacts'] as List) {
        if (item is Map) {
          artifacts.add(
            ReleaseArtifact.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return ReleaseManifest(
      schemaVersion: json['schemaVersion'] is num
          ? (json['schemaVersion'] as num).toInt()
          : 1,
      version: version,
      tag: tag.isNotEmpty ? tag : 'v$version',
      releaseName: (json['releaseName'] ?? '').toString().trim(),
      channel: (json['channel'] ?? 'stable').toString().trim().toLowerCase(),
      protocolVersion: json['protocolVersion'] is num
          ? (json['protocolVersion'] as num).toInt()
          : 2,
      minCompatibleClient:
          (json['minCompatibleClient'] ?? '').toString().trim(),
      minCompatibleAgent: (json['minCompatibleAgent'] ?? '').toString().trim(),
      androidVersionCode: json['androidVersionCode'] is num
          ? (json['androidVersionCode'] as num).toInt()
          : 0,
      androidCertSha256:
          (json['androidCertSha256'] ?? '').toString().trim().toLowerCase(),
      publishedAt: (json['publishedAt'] ?? '').toString().trim(),
      mirrors: Map<String, String>.unmodifiable(mirrors),
      artifacts: List<ReleaseArtifact>.unmodifiable(artifacts),
      sourceMirror: sourceMirror,
    );
  }
}

/// Canonical JSON serializer matching Python's
/// `json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True)`.
String canonicalJsonEncode(Object? value) {
  final StringBuffer buf = StringBuffer();
  _writeCanonicalJson(buf, value);
  return buf.toString();
}

/// Returns UTF-8 bytes of [canonicalJsonEncode(value)].
Uint8List canonicalManifestBytes(Object? value) =>
    Uint8List.fromList(utf8.encode(canonicalJsonEncode(value)));

void _writeCanonicalJson(StringBuffer buf, Object? value) {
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
    _writeAsciiJsonString(buf, value);
  } else if (value is List) {
    buf.write('[');
    for (int i = 0; i < value.length; i++) {
      if (i > 0) buf.write(',');
      _writeCanonicalJson(buf, value[i]);
    }
    buf.write(']');
  } else if (value is Map) {
    final List<String> keys =
        value.keys.map((Object? k) => k.toString()).toList()..sort();
    buf.write('{');
    for (int i = 0; i < keys.length; i++) {
      if (i > 0) buf.write(',');
      final String k = keys[i];
      _writeAsciiJsonString(buf, k);
      buf.write(':');
      _writeCanonicalJson(buf, value[k]);
    }
    buf.write('}');
  } else {
    _writeAsciiJsonString(buf, value.toString());
  }
}

void _writeAsciiJsonString(StringBuffer buf, String s) {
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
        if (code < 0x20 || code > 0x7E) {
          buf.write('\\u${code.toRadixString(16).padLeft(4, '0')}');
        } else {
          buf.writeCharCode(code);
        }
    }
  }
  buf.write('"');
}

/// Verifies an untrusted `RELEASE_MANIFEST.json` + `.sig` pair using Ed25519
/// and parses [ReleaseManifest], throwing [StateError] on signature/format failure.
ReleaseManifest verifyAndParseManifest({
  required Uint8List rawManifestBytes,
  required String signatureB64,
  String publicKeyB64 = kDefaultReleaseManifestEd25519PubkeyB64,
  String sourceMirror = 'unknown',
}) {
  final String sigClean = signatureB64.trim();
  if (sigClean.isEmpty) {
    throw StateError('Missing Ed25519 signature for RELEASE_MANIFEST.json');
  }
  final Object? decodedObj = jsonDecode(utf8.decode(rawManifestBytes));
  if (decodedObj is! Map) {
    throw StateError('RELEASE_MANIFEST.json root must be a JSON object');
  }
  final Uint8List canonBytes = canonicalManifestBytes(decodedObj);
  final bool validCanonical =
      verifyManifestSignature(canonBytes, sigClean, publicKeyB64);
  final bool validRaw = !validCanonical &&
      verifyManifestSignature(rawManifestBytes, sigClean, publicKeyB64);
  if (!validCanonical && !validRaw) {
    throw StateError(
      'Ed25519 signature verification failed for RELEASE_MANIFEST.json',
    );
  }
  return ReleaseManifest.fromJson(
    Map<String, dynamic>.from(decodedObj),
    sourceMirror: sourceMirror,
  );
}

final RegExp _sha256HexRe = RegExp(r'^[0-9a-f]{64}$');

/// Verifies [data]'s SHA-256 hex digest in constant time.
bool verifySha256Bytes(List<int> data, String expectedHex) {
  final String clean = expectedHex.trim().toLowerCase();
  if (!_sha256HexRe.hasMatch(clean)) return false;
  final String actual =
      crypto_pkg.sha256.convert(data).toString().toLowerCase();
  return constantTimeEquals(utf8.encode(actual), utf8.encode(clean));
}

/// Verifies [file]'s SHA-256 hex digest using streaming chunks in constant time.
Future<bool> verifyFileSha256(File file, String expectedHex) async {
  if (!file.existsSync()) return false;
  final String clean = expectedHex.trim().toLowerCase();
  if (!_sha256HexRe.hasMatch(clean)) return false;
  final crypto_pkg.Digest digest =
      await crypto_pkg.sha256.bind(file.openRead()).first;
  final String actual = digest.toString().toLowerCase();
  return constantTimeEquals(utf8.encode(actual), utf8.encode(clean));
}

/// Selects the preferred artifact for [targetPlatform] (`windows` or `android`).
ReleaseArtifact? selectArtifactForPlatform(
  ReleaseManifest manifest, {
  required String targetPlatform,
  List<String> supportedAbis = const <String>[],
}) {
  final String plat = targetPlatform.trim().toLowerCase();
  if (plat == 'windows' || plat == 'win64') {
    final List<ReleaseArtifact> zips = <ReleaseArtifact>[];
    final List<ReleaseArtifact> exes = <ReleaseArtifact>[];
    for (final ReleaseArtifact a in manifest.artifacts) {
      final String f = a.filename.toLowerCase();
      if (f.endsWith('_win64_portable.zip') ||
          (a.kind == 'zip' && f.contains('win'))) {
        zips.add(a);
      } else if (f.endsWith('_win64.exe') ||
          (a.kind == 'exe' && f.contains('win'))) {
        exes.add(a);
      }
    }
    return zips.isNotEmpty
        ? zips.first
        : (exes.isNotEmpty ? exes.first : null);
  }

  if (plat == 'android') {
    final List<ReleaseArtifact> apks = manifest.artifacts
        .where(
          (ReleaseArtifact a) =>
              a.kind == 'apk' || a.filename.toLowerCase().endsWith('.apk'),
        )
        .toList(growable: false);
    if (apks.isEmpty) return null;
    for (final String rawAbi in supportedAbis) {
      final String abi = rawAbi.trim().toLowerCase();
      if (abi.isEmpty) continue;
      for (final ReleaseArtifact apk in apks) {
        if (apk.abi == abi) return apk;
      }
    }
    for (final ReleaseArtifact apk in apks) {
      if (apk.abi == 'universal' || apk.abi.isEmpty) return apk;
    }
    return apks.first;
  }

  return manifest.artifacts.isNotEmpty ? manifest.artifacts.first : null;
}
