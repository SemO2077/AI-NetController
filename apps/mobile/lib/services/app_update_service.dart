import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../constants/version.dart';
import 'hive_box_guard.dart';
import 'host_connection_client.dart';

/// Embedded Ed25519 release-manifest public key (32-byte raw, base64).
/// Sourced from generated `lib/constants/version.dart` (`VERSION.json`).
const String kDefaultReleaseManifestEd25519PubkeyB64 =
    RELEASE_MANIFEST_ED25519_PUBKEY_B64;

/// Fallback version metadata used only on non-Android platforms or before
/// `ApkUpdaterBridge.getAppIdentity()` completes.
const String kFallbackAppVersion = kAppVersion;
const int kFallbackAndroidVersionCode = kAndroidVersionCode;

const String kGitHubRepoSlug = 'SemO2077/AI-NetController';
const String kGitLabProjectPath = 'ryu-group7483245/ai-netcontroller';

/// Runtime identity of the installed Android/desktop app returned by
/// `com.cst.autonomouslan/updater` -> `getAppIdentity`.
@immutable
class AppIdentity {
  final String packageName;
  final String versionName;
  final int versionCode;
  final String primaryAbi;
  final List<String> supportedAbis;
  final String signingCertSha256;

  const AppIdentity({
    this.packageName = 'com.cst.autonomouslan',
    required this.versionName,
    required this.versionCode,
    this.primaryAbi = '',
    this.supportedAbis = const <String>[],
    this.signingCertSha256 = '',
  });

  factory AppIdentity.fromMap(Map<dynamic, dynamic> map) {
    final abisRaw = map['supportedAbis'];
    final abis = abisRaw is List
        ? abisRaw.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
        : const <String>[];
    final verName = (map['versionName'] ?? '').toString().trim();
    final verCode = (map['versionCode'] is num)
        ? (map['versionCode'] as num).toInt()
        : 0;
    final primary = (map['primaryAbi'] ?? '').toString().trim();
    return AppIdentity(
      packageName: (map['packageName'] ?? 'com.cst.autonomouslan').toString(),
      versionName: verName.isNotEmpty ? verName : kFallbackAppVersion,
      versionCode: verCode > 0 ? verCode : kFallbackAndroidVersionCode,
      primaryAbi: primary.isNotEmpty ? primary : (abis.isNotEmpty ? abis.first : ''),
      supportedAbis: abis,
      signingCertSha256: (map['signingCertSha256'] ?? '').toString().trim().toLowerCase(),
    );
  }
}

/// One downloadable release artifact inside `RELEASE_MANIFEST.json`.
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
    final fname = (json['filename'] ?? '').toString().trim();
    String abi = (json['abi'] ?? '').toString().trim().toLowerCase();
    if (abi.isEmpty && (json['kind'] ?? '').toString().toLowerCase() == 'apk') {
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
    final mirrorsRaw = json['mirrors'];
    final mirrors = <String, String>{};
    if (mirrorsRaw is Map) {
      mirrorsRaw.forEach((k, v) {
        final url = v?.toString().trim() ?? '';
        if (url.isNotEmpty) {
          mirrors[k.toString()] = url;
        }
      });
    }
    return ReleaseArtifact(
      filename: fname,
      kind: (json['kind'] ?? '').toString().trim().toLowerCase(),
      abi: abi,
      platform: (json['platform'] ?? '').toString().trim(),
      sizeBytes: (json['sizeBytes'] is num) ? (json['sizeBytes'] as num).toInt() : 0,
      sizeFormatted: (json['sizeFormatted'] ?? '').toString().trim(),
      sha256: (json['sha256'] ?? '').toString().trim().toLowerCase(),
      downloadUrl: (json['downloadUrl'] ?? '').toString().trim(),
      mirrors: mirrors,
    );
  }
}

/// Verified schema v2 `RELEASE_MANIFEST.json` representation.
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
    final tag = (json['tag'] ?? json['version'] ?? '').toString().trim();
    final verRaw = (json['version'] ?? tag).toString().trim();
    final version = verRaw.replaceFirst(RegExp(r'^[vV]'), '');
    final mirrorsRaw = json['mirrors'];
    final mirrors = <String, String>{};
    if (mirrorsRaw is Map) {
      mirrorsRaw.forEach((k, v) {
        final s = v?.toString().trim() ?? '';
        if (s.isNotEmpty) mirrors[k.toString()] = s;
      });
    }
    final artifactsRaw = json['artifacts'];
    final artifacts = <ReleaseArtifact>[];
    if (artifactsRaw is List) {
      for (final item in artifactsRaw) {
        if (item is Map) {
          artifacts.add(
            ReleaseArtifact.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return ReleaseManifest(
      schemaVersion: (json['schemaVersion'] is num)
          ? (json['schemaVersion'] as num).toInt()
          : 1,
      version: version,
      tag: tag.isNotEmpty ? tag : 'v$version',
      releaseName: (json['releaseName'] ?? '').toString().trim(),
      channel: (json['channel'] ?? 'stable').toString().trim().toLowerCase(),
      protocolVersion: (json['protocolVersion'] is num)
          ? (json['protocolVersion'] as num).toInt()
          : 2,
      minCompatibleClient: (json['minCompatibleClient'] ?? '').toString().trim(),
      minCompatibleAgent: (json['minCompatibleAgent'] ?? '').toString().trim(),
      androidVersionCode: (json['androidVersionCode'] is num)
          ? (json['androidVersionCode'] as num).toInt()
          : 0,
      androidCertSha256:
          (json['androidCertSha256'] ?? '').toString().trim().toLowerCase(),
      publishedAt: (json['publishedAt'] ?? '').toString().trim(),
      mirrors: mirrors,
      artifacts: artifacts,
      sourceMirror: sourceMirror,
    );
  }
}

/// Pure-Dart RFC 8032 Ed25519 signature verifier (public-key only, using `sha512`).
class Ed25519Verifier {
  static final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _l = (BigInt.one << 252) +
      BigInt.parse('27742317777372353535851937790883648493');
  static final BigInt _d = _mod(
    BigInt.from(-121665) * BigInt.from(121666).modInverse(_p),
    _p,
  );
  static final BigInt _sqrtM1 = BigInt.from(2).modPow(
    (_p - BigInt.one) >> 2,
    _p,
  );
  static final BigInt _expP5Div8 = (_p - BigInt.from(5)) >> 3;

  static final _ExtPoint _basePoint = _ExtPoint(
    BigInt.parse(
      '15112221349535400772501151409588531511454012693041857206046113283949847762202',
    ),
    BigInt.parse(
      '46316835694926478169428394003475163141307993866256225615783033603165251855960',
    ),
    BigInt.one,
    _mod(
      BigInt.parse(
            '15112221349535400772501151409588531511454012693041857206046113283949847762202',
          ) *
          BigInt.parse(
            '46316835694926478169428394003475163141307993866256225615783033603165251855960',
          ),
      _p,
    ),
  );

  static BigInt _mod(BigInt v, BigInt m) {
    final r = v % m;
    return r.isNegative ? r + m : r;
  }

  static BigInt _decodeLittleEndian(List<int> bytes) {
    BigInt acc = BigInt.zero;
    for (int i = bytes.length - 1; i >= 0; i--) {
      acc = (acc << 8) | BigInt.from(bytes[i] & 0xFF);
    }
    return acc;
  }

  static _ExtPoint? _decodePoint(List<int> compressed) {
    if (compressed.length != 32) return null;
    final copy = Uint8List.fromList(compressed);
    final int xSign = (copy[31] >> 7) & 1;
    copy[31] &= 0x7F;
    final BigInt y = _decodeLittleEndian(copy);
    if (y >= _p) return null;

    final BigInt y2 = _mod(y * y, _p);
    final BigInt u = _mod(y2 - BigInt.one, _p);
    final BigInt v = _mod(_d * y2 + BigInt.one, _p);
    final BigInt v3 = _mod(v * v * v, _p);
    final BigInt v7 = _mod(v3 * v3 * v, _p);
    final BigInt uv7 = _mod(u * v7, _p);
    BigInt x = _mod(u * v3 * uv7.modPow(_expP5Div8, _p), _p);

    final BigInt vx2 = _mod(v * x * x, _p);
    if (vx2 != u) {
      if (vx2 == _mod(-u, _p)) {
        x = _mod(x * _sqrtM1, _p);
      } else {
        return null;
      }
    }
    if (x == BigInt.zero && xSign == 1) {
      return null;
    }
    if ((x.isOdd ? 1 : 0) != xSign) {
      x = _mod(_p - x, _p);
    }
    return _ExtPoint(x, y, BigInt.one, _mod(x * y, _p));
  }

  static _ExtPoint _add(_ExtPoint p, _ExtPoint q) {
    final BigInt a = _mod((p.y - p.x) * (q.y - q.x), _p);
    final BigInt b = _mod((p.y + p.x) * (q.y + q.x), _p);
    final BigInt c = _mod(BigInt.two * p.t * q.t * _d, _p);
    final BigInt d = _mod(BigInt.two * p.z * q.z, _p);
    final BigInt e = _mod(b - a, _p);
    final BigInt f = _mod(d - c, _p);
    final BigInt g = _mod(d + c, _p);
    final BigInt h = _mod(b + a, _p);
    return _ExtPoint(
      _mod(e * f, _p),
      _mod(g * h, _p),
      _mod(f * g, _p),
      _mod(e * h, _p),
    );
  }

  static _ExtPoint _double(_ExtPoint p) {
    final BigInt a = _mod(p.x * p.x, _p);
    final BigInt b = _mod(p.y * p.y, _p);
    final BigInt c = _mod(BigInt.two * p.z * p.z, _p);
    final BigInt h = _mod(a + b, _p);
    final BigInt xPlusY = p.x + p.y;
    final BigInt e = _mod(h - _mod(xPlusY * xPlusY, _p), _p);
    final BigInt g = _mod(a - b, _p);
    final BigInt f = _mod(c + g, _p);
    return _ExtPoint(
      _mod(e * f, _p),
      _mod(g * h, _p),
      _mod(f * g, _p),
      _mod(e * h, _p),
    );
  }

  static _ExtPoint _scalarMult(_ExtPoint point, BigInt scalar) {
    _ExtPoint acc = _ExtPoint.identity;
    _ExtPoint cur = point;
    BigInt k = scalar;
    while (k > BigInt.zero) {
      if (k.isOdd) {
        acc = _add(acc, cur);
      }
      cur = _double(cur);
      k >>= 1;
    }
    return acc;
  }

  static bool _pointsEqual(_ExtPoint a, _ExtPoint b) {
    return _mod(a.x * b.z, _p) == _mod(b.x * a.z, _p) &&
        _mod(a.y * b.z, _p) == _mod(b.y * a.z, _p);
  }

  /// Verifies an Ed25519 [signature] (64 bytes) for [message] using [publicKey] (32 bytes).
  static bool verify({
    required Uint8List publicKey,
    required Uint8List message,
    required Uint8List signature,
  }) {
    if (publicKey.length != 32 || signature.length != 64) {
      return false;
    }
    final _ExtPoint? aPoint = _decodePoint(publicKey);
    if (aPoint == null) return false;

    final Uint8List rBytes = Uint8List.sublistView(signature, 0, 32);
    final Uint8List sBytes = Uint8List.sublistView(signature, 32, 64);
    final _ExtPoint? rPoint = _decodePoint(rBytes);
    if (rPoint == null) return false;

    final BigInt s = _decodeLittleEndian(sBytes);
    if (s < BigInt.zero || s >= _l) {
      return false;
    }

    final digestInput = Uint8List(64 + message.length);
    digestInput.setRange(0, 32, rBytes);
    digestInput.setRange(32, 64, publicKey);
    digestInput.setRange(64, digestInput.length, message);
    final digest = crypto_pkg.sha512.convert(digestInput).bytes;
    final BigInt k = _mod(_decodeLittleEndian(digest), _l);

    final _ExtPoint sb = _scalarMult(_basePoint, s);
    final _ExtPoint rPlusKa = _add(rPoint, _scalarMult(aPoint, k));
    // Cofactor-cleared RFC 8032 check: [8][S]B == [8](R + [k]A)
    final _ExtPoint lhs = _double(_double(_double(sb)));
    final _ExtPoint rhs = _double(_double(_double(rPlusKa)));
    return _pointsEqual(lhs, rhs);
  }

  /// Convenience wrapper decoding base64 public key and base64 signature.
  static bool verifyBase64({
    required String publicKeyB64,
    required Uint8List message,
    required String signatureB64,
  }) {
    try {
      final pk = base64Decode(publicKeyB64.trim());
      final sig = base64Decode(signatureB64.trim());
      return verify(publicKey: pk, message: message, signature: sig);
    } catch (_) {
      return false;
    }
  }
}

class _ExtPoint {
  final BigInt x;
  final BigInt y;
  final BigInt z;
  final BigInt t;

  const _ExtPoint(this.x, this.y, this.z, this.t);

  static final _ExtPoint identity = _ExtPoint(
    BigInt.zero,
    BigInt.one,
    BigInt.one,
    BigInt.zero,
  );
}

enum AppUpdateStatus {
  idle,
  checking,
  upToDate,
  updateAvailable,
  downloading,
  verifying,
  installing,
  permissionRequired,
  awaitingUserAction,
  completed,
  error,
}

@immutable
class AppUpdateState {
  final AppIdentity identity;
  final AppUpdateStatus status;
  final ReleaseManifest? latestManifest;
  final ReleaseArtifact? targetArtifact;
  final double downloadProgress;
  final int bytesReceived;
  final int totalBytes;
  final String? errorMessage;
  final String? statusMessage;
  final bool signerMismatch;
  final bool bannerDismissed;
  final DateTime? lastCheckedAt;

  const AppUpdateState({
    this.identity = const AppIdentity(
      versionName: kFallbackAppVersion,
      versionCode: kFallbackAndroidVersionCode,
    ),
    this.status = AppUpdateStatus.idle,
    this.latestManifest,
    this.targetArtifact,
    this.downloadProgress = 0.0,
    this.bytesReceived = 0,
    this.totalBytes = 0,
    this.errorMessage,
    this.statusMessage,
    this.signerMismatch = false,
    this.bannerDismissed = false,
    this.lastCheckedAt,
  });

  bool get hasUpdateAvailable =>
      latestManifest != null &&
      targetArtifact != null &&
      (status == AppUpdateStatus.updateAvailable ||
          status == AppUpdateStatus.downloading ||
          status == AppUpdateStatus.verifying ||
          status == AppUpdateStatus.installing ||
          status == AppUpdateStatus.permissionRequired ||
          status == AppUpdateStatus.awaitingUserAction);

  AppUpdateState copyWith({
    AppIdentity? identity,
    AppUpdateStatus? status,
    ReleaseManifest? latestManifest,
    bool clearManifest = false,
    ReleaseArtifact? targetArtifact,
    bool clearArtifact = false,
    double? downloadProgress,
    int? bytesReceived,
    int? totalBytes,
    String? errorMessage,
    bool clearError = false,
    String? statusMessage,
    bool clearStatusMessage = false,
    bool? signerMismatch,
    bool? bannerDismissed,
    DateTime? lastCheckedAt,
  }) {
    return AppUpdateState(
      identity: identity ?? this.identity,
      status: status ?? this.status,
      latestManifest:
          clearManifest ? null : (latestManifest ?? this.latestManifest),
      targetArtifact:
          clearArtifact ? null : (targetArtifact ?? this.targetArtifact),
      downloadProgress: downloadProgress ?? this.downloadProgress,
      bytesReceived: bytesReceived ?? this.bytesReceived,
      totalBytes: totalBytes ?? this.totalBytes,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      statusMessage: clearStatusMessage
          ? null
          : (statusMessage ?? this.statusMessage),
      signerMismatch: signerMismatch ?? this.signerMismatch,
      bannerDismissed: bannerDismissed ?? this.bannerDismissed,
      lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
    );
  }
}

/// Abstract transport allowing deterministic unit testing of manifest fetching
/// and APK streaming downloads without live internet calls.
abstract class UpdateNetworkTransport {
  Future<({Uint8List bytes, int statusCode})> getBytes(Uri uri);

  Future<void> downloadToFile({
    required Uri uri,
    required File partFile,
    int? expectedTotalBytes,
    required void Function(int received, int total) onProgress,
  });
}

class DefaultHttpUpdateTransport implements UpdateNetworkTransport {
  final Duration timeout;
  const DefaultHttpUpdateTransport({
    this.timeout = const Duration(seconds: 20),
  });

  @override
  Future<({Uint8List bytes, int statusCode})> getBytes(Uri uri) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(uri).timeout(timeout);
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'AINetController-Mobile/${HostConnectionClient.clientAppVersion}',
      );
      req.headers.set(HttpHeaders.acceptHeader, 'application/json, text/plain, */*');
      final resp = await req.close().timeout(timeout);
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(timeout)) {
        builder.add(chunk);
        if (builder.length > 8 * 1024 * 1024) {
          throw StateError('Manifest response exceeded 8 MiB safety limit');
        }
      }
      return (bytes: builder.takeBytes(), statusCode: resp.statusCode);
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> downloadToFile({
    required Uri uri,
    required File partFile,
    int? expectedTotalBytes,
    required void Function(int received, int total) onProgress,
  }) async {
    await partFile.parent.create(recursive: true);
    int existingBytes = partFile.existsSync() ? partFile.lengthSync() : 0;
    if (expectedTotalBytes != null &&
        expectedTotalBytes > 0 &&
        existingBytes > expectedTotalBytes) {
      await partFile.delete();
      existingBytes = 0;
    }

    final client = HttpClient()..connectionTimeout = timeout;
    RandomAccessFile? raf;
    try {
      final req = await client.getUrl(uri).timeout(timeout);
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'AINetController-Mobile/${HostConnectionClient.clientAppVersion}',
      );
      if (existingBytes > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$existingBytes-');
      }
      final resp = await req.close().timeout(timeout);

      bool append = false;
      int received = 0;
      if (resp.statusCode == HttpStatus.partialContent && existingBytes > 0) {
        append = true;
        received = existingBytes;
      } else if (resp.statusCode == HttpStatus.ok) {
        append = false;
        received = 0;
      } else if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          expectedTotalBytes != null &&
          existingBytes == expectedTotalBytes) {
        onProgress(existingBytes, expectedTotalBytes);
        return;
      } else {
        throw HttpException(
          'HTTP ${resp.statusCode} while downloading update APK',
          uri: uri,
        );
      }

      final int total = (expectedTotalBytes != null && expectedTotalBytes > 0)
          ? expectedTotalBytes
          : (resp.contentLength > 0
              ? (append ? existingBytes + resp.contentLength : resp.contentLength)
              : 0);

      raf = await partFile.open(
        mode: append ? FileMode.append : FileMode.write,
      );
      await for (final chunk in resp.timeout(const Duration(seconds: 45))) {
        await raf.writeFrom(chunk);
        received += chunk.length;
        onProgress(received, total);
      }
      await raf.flush();
    } finally {
      await raf?.close();
      client.close(force: true);
    }
  }
}

/// Native Android bridge wrapper for `com.cst.autonomouslan/updater`.
abstract class UpdaterPlatformBridge {
  Future<AppIdentity> getAppIdentity();
  Future<bool> canRequestPackageInstalls();
  Future<bool> openUnknownSourcesSettings();
  Future<({String status, String message})> installApk({
    required String filePath,
    required String expectedSha256,
  });
}

class MethodChannelUpdaterBridge implements UpdaterPlatformBridge {
  static const MethodChannel _channel =
      MethodChannel('com.cst.autonomouslan/updater');

  const MethodChannelUpdaterBridge();

  @override
  Future<AppIdentity> getAppIdentity() async {
    if (!Platform.isAndroid) {
      return const AppIdentity(
        versionName: kFallbackAppVersion,
        versionCode: kFallbackAndroidVersionCode,
      );
    }
    try {
      final raw = await _channel.invokeMethod<dynamic>('getAppIdentity');
      if (raw is Map) {
        return AppIdentity.fromMap(raw);
      }
    } catch (_) {}
    return const AppIdentity(
      versionName: kFallbackAppVersion,
      versionCode: kFallbackAndroidVersionCode,
    );
  }

  @override
  Future<bool> canRequestPackageInstalls() async {
    if (!Platform.isAndroid) return false;
    try {
      return (await _channel.invokeMethod<bool>('canRequestPackageInstalls')) ==
          true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> openUnknownSourcesSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return (await _channel.invokeMethod<bool>(
            'openUnknownSourcesSettings',
          )) ==
          true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<({String status, String message})> installApk({
    required String filePath,
    required String expectedSha256,
  }) async {
    if (!Platform.isAndroid) {
      return (
        status: 'ERROR',
        message: 'In-app APK installation is only supported on Android.',
      );
    }
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'installApk',
        <String, Object>{
          'filePath': filePath,
          'expectedSha256': expectedSha256,
        },
      );
      if (raw is Map) {
        return (
          status: (raw['status'] ?? 'ERROR').toString(),
          message: (raw['message'] ?? '').toString(),
        );
      }
      return (status: 'ERROR', message: 'Unexpected installer response');
    } catch (e) {
      return (status: 'ERROR', message: e.toString());
    }
  }
}

final appUpdateProvider =
    StateNotifierProvider<AppUpdateService, AppUpdateState>((ref) {
  return AppUpdateService();
});

/// Verified in-app APK updater supporting signed `RELEASE_MANIFEST.json` +
/// `.sig` Ed25519 verification, multi-mirror fallback (GitHub -> GitLab ->
/// authenticated Host Agent WSS LAN relay), ABI-matched APK selection,
/// resumable streaming download with SHA-256 verification, and stale cache cleanup.
class AppUpdateService extends StateNotifier<AppUpdateState> {
  AppUpdateService({
    UpdaterPlatformBridge? bridge,
    UpdateNetworkTransport? transport,
    String releasePubkeyB64 = kDefaultReleaseManifestEd25519PubkeyB64,
    Future<Directory> Function()? updatesDirectoryResolver,
  })  : _bridge = bridge ?? const MethodChannelUpdaterBridge(),
        _transport = transport ?? const DefaultHttpUpdateTransport(),
        _releasePubkeyB64 = releasePubkeyB64,
        _updatesDirectoryResolver = updatesDirectoryResolver,
        super(const AppUpdateState());

  final UpdaterPlatformBridge _bridge;
  final UpdateNetworkTransport _transport;
  final String _releasePubkeyB64;
  final Future<Directory> Function()? _updatesDirectoryResolver;

  bool _identityLoaded = false;

  /// Canonical JSON serializer matching Python's
  /// `json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True)`.
  static String canonicalJsonEncode(dynamic value) {
    final buf = StringBuffer();
    _writeCanonicalJson(buf, value);
    return buf.toString();
  }

  static void _writeCanonicalJson(StringBuffer buf, dynamic value) {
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
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      buf.write('{');
      for (int i = 0; i < keys.length; i++) {
        if (i > 0) buf.write(',');
        final k = keys[i];
        _writeAsciiJsonString(buf, k);
        buf.write(':');
        _writeCanonicalJson(buf, value[k]);
      }
      buf.write('}');
    } else {
      _writeAsciiJsonString(buf, value.toString());
    }
  }

  static void _writeAsciiJsonString(StringBuffer buf, String s) {
    buf.write('"');
    for (int i = 0; i < s.length; i++) {
      final code = s.codeUnitAt(i);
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

  /// Compares two semver strings with prerelease awareness:
  /// `0.130.0 > 0.130.0-beta.2 > 0.130.0-beta.1 > 0.120.0`.
  static int compareSemver(String aRaw, String bRaw) {
    final pa = _parseSemver(aRaw);
    final pb = _parseSemver(bRaw);
    for (int i = 0; i < 3; i++) {
      if (pa.nums[i] != pb.nums[i]) {
        return pa.nums[i].compareTo(pb.nums[i]);
      }
    }
    final preA = pa.pre;
    final preB = pb.pre;
    if (preA.isEmpty && preB.isEmpty) return 0;
    if (preA.isEmpty) return 1; // stable > prerelease
    if (preB.isEmpty) return -1;

    final minLen = preA.length < preB.length ? preA.length : preB.length;
    for (int i = 0; i < minLen; i++) {
      final idA = preA[i];
      final idB = preB[i];
      final intA = int.tryParse(idA);
      final intB = int.tryParse(idB);
      if (intA != null && intB != null) {
        if (intA != intB) return intA.compareTo(intB);
      } else if (intA != null) {
        return -1; // numeric identifiers have lower precedence than non-numeric
      } else if (intB != null) {
        return 1;
      } else {
        final cmp = idA.compareTo(idB);
        if (cmp != 0) return cmp;
      }
    }
    return preA.length.compareTo(preB.length);
  }

  static ({List<int> nums, List<String> pre}) _parseSemver(String raw) {
    final noPrefix = raw.trim().replaceFirst(RegExp(r'^[vV]'), '');
    final noBuild = noPrefix.split('+').first;
    final dashIdx = noBuild.indexOf('-');
    final core = dashIdx >= 0 ? noBuild.substring(0, dashIdx) : noBuild;
    final preStr = dashIdx >= 0 ? noBuild.substring(dashIdx + 1) : '';

    final parts = core.split('.');
    final nums = <int>[
      parts.isNotEmpty ? (int.tryParse(parts[0]) ?? 0) : 0,
      parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0,
      parts.length > 2 ? (int.tryParse(parts[2]) ?? 0) : 0,
    ];
    final pre = preStr.isEmpty
        ? const <String>[]
        : preStr.split('.').where((s) => s.isNotEmpty).toList(growable: false);
    return (nums: nums, pre: pre);
  }

  /// Selects the best APK artifact for [supportedAbis] (`arm64-v8a` split
  /// preferred over `universal`, or `armeabi-v7a` / `x86_64` when matched).
  static ReleaseArtifact? selectBestApkArtifact(
    ReleaseManifest manifest, {
    required List<String> supportedAbis,
  }) {
    final apks = manifest.artifacts
        .where((a) => a.kind == 'apk' || a.filename.toLowerCase().endsWith('.apk'))
        .toList(growable: false);
    if (apks.isEmpty) return null;

    for (final rawAbi in supportedAbis) {
      final abi = rawAbi.trim().toLowerCase();
      if (abi.isEmpty) continue;
      for (final apk in apks) {
        if (apk.abi == abi) return apk;
      }
    }
    for (final apk in apks) {
      if (apk.abi == 'universal' || apk.abi.isEmpty) return apk;
    }
    return apks.first;
  }

  /// Verifies an untrusted manifest + `.sig` pair using Ed25519 and parses
  /// [ReleaseManifest], throwing [StateError] on signature/format failure.
  static ReleaseManifest verifyAndParseManifest({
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
    final canonicalStr = canonicalJsonEncode(decodedObj);
    final canonicalBytes = Uint8List.fromList(utf8.encode(canonicalStr));

    final bool validCanonical = Ed25519Verifier.verifyBase64(
      publicKeyB64: publicKeyB64,
      message: canonicalBytes,
      signatureB64: sigClean,
    );
    final bool validRaw = !validCanonical &&
        Ed25519Verifier.verifyBase64(
          publicKeyB64: publicKeyB64,
          message: rawManifestBytes,
          signatureB64: sigClean,
        );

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

  Future<AppIdentity> loadIdentity({bool forceRefresh = false}) async {
    if (_identityLoaded && !forceRefresh) {
      return state.identity;
    }
    final id = await _bridge.getAppIdentity();
    _identityLoaded = true;
    HostConnectionClient.clientAppVersion = id.versionName;
    if (mounted) {
      state = state.copyWith(identity: id);
    }
    return id;
  }

  Future<Directory> _resolveUpdatesDirectory() async {
    final custom = _updatesDirectoryResolver;
    if (custom != null) {
      final dir = await custom();
      if (!dir.existsSync()) dir.createSync(recursive: true);
      return dir;
    }
    if (Platform.isAndroid) {
      // Android Context.cacheDir for <cache-path name="updates" path="updates/"/>
      final hiveDir = await HiveBoxGuard.resolveStorageDirectory();
      if (hiveDir != null && hiveDir.isNotEmpty) {
        final appRoot = Directory(hiveDir).parent;
        final cacheUpdates = Directory(
          '${appRoot.path}${Platform.pathSeparator}cache${Platform.pathSeparator}updates',
        );
        cacheUpdates.createSync(recursive: true);
        return cacheUpdates;
      }
    }
    final fallback = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}ainet_updates',
    );
    if (!fallback.existsSync()) fallback.createSync(recursive: true);
    return fallback;
  }

  /// Removes stale downloaded `.apk` and `.part` payloads from `cache/updates/`
  /// on app startup.
  Future<int> cleanupStaleUpdateFiles({Duration maxAge = const Duration(hours: 12)}) async {
    int removed = 0;
    try {
      final dir = await _resolveUpdatesDirectory();
      if (!dir.existsSync()) return 0;
      final now = DateTime.now();
      for (final ent in dir.listSync()) {
        if (ent is! File) continue;
        final lower = ent.path.toLowerCase();
        if (!lower.endsWith('.apk') && !lower.endsWith('.part')) continue;
        try {
          final modified = ent.lastModifiedSync();
          if (now.difference(modified) >= maxAge || lower.endsWith('.apk')) {
            ent.deleteSync();
            removed++;
          }
        } catch (_) {}
      }
    } catch (_) {}
    return removed;
  }

  /// Checks GitHub -> GitLab -> connected Host Agent WSS LAN relay for a
  /// verified signed release manifest.
  Future<void> checkForUpdates({
    HostConnectionClient? relayClient,
    List<({String name, Uri manifestUri, Uri sigUri})>? customMirrors,
  }) async {
    final identity = await loadIdentity();
    if (!mounted) return;
    state = state.copyWith(
      status: AppUpdateStatus.checking,
      clearError: true,
      statusMessage: 'Checking signed release mirrors...',
    );

    try {
      final manifest = await _fetchVerifiedManifest(
        relayClient: relayClient,
        customMirrors: customMirrors,
      );
      if (!mounted) return;

      final bool newerVersion =
          compareSemver(manifest.version, identity.versionName) > 0 ||
              (manifest.androidVersionCode > 0 &&
                  identity.versionCode > 0 &&
                  manifest.androidVersionCode > identity.versionCode);

      final artifact = selectBestApkArtifact(
        manifest,
        supportedAbis: identity.supportedAbis.isNotEmpty
            ? identity.supportedAbis
            : <String>[if (identity.primaryAbi.isNotEmpty) identity.primaryAbi],
      );

      final bool signerConflict = identity.signingCertSha256.isNotEmpty &&
          manifest.androidCertSha256.isNotEmpty &&
          identity.signingCertSha256.toLowerCase() !=
              manifest.androidCertSha256.toLowerCase();

      if (!newerVersion || artifact == null) {
        state = state.copyWith(
          status: AppUpdateStatus.upToDate,
          latestManifest: manifest,
          clearArtifact: true,
          signerMismatch: signerConflict,
          lastCheckedAt: DateTime.now(),
          statusMessage:
              'Up to date (${identity.versionName}) via ${manifest.sourceMirror}.',
        );
        return;
      }

      state = state.copyWith(
        status: AppUpdateStatus.updateAvailable,
        latestManifest: manifest,
        targetArtifact: artifact,
        signerMismatch: signerConflict,
        bannerDismissed: false,
        lastCheckedAt: DateTime.now(),
        statusMessage: signerConflict
            ? 'v${manifest.version} available, but signing key changed (export backup & reinstall once).'
            : 'Update v${manifest.version} (${artifact.sizeFormatted.isNotEmpty ? artifact.sizeFormatted : '${(artifact.sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'}) verified via ${manifest.sourceMirror}.',
      );
    } catch (e) {
      if (!mounted) return;
      state = state.copyWith(
        status: AppUpdateStatus.error,
        errorMessage: e.toString(),
        statusMessage: 'Update check failed: $e',
        lastCheckedAt: DateTime.now(),
      );
    }
  }

  Future<ReleaseManifest> _fetchVerifiedManifest({
    HostConnectionClient? relayClient,
    List<({String name, Uri manifestUri, Uri sigUri})>? customMirrors,
  }) async {
    final errors = <String>[];

    final mirrors = customMirrors ?? await _defaultManifestMirrors();
    for (final m in mirrors) {
      try {
        final manRes = await _transport.getBytes(m.manifestUri);
        if (manRes.statusCode < 200 || manRes.statusCode >= 300) {
          errors.add('${m.name}: HTTP ${manRes.statusCode}');
          continue;
        }
        final sigRes = await _transport.getBytes(m.sigUri);
        if (sigRes.statusCode < 200 || sigRes.statusCode >= 300) {
          errors.add('${m.name} (.sig): HTTP ${sigRes.statusCode}');
          continue;
        }
        final sigStr = utf8.decode(sigRes.bytes, allowMalformed: false).trim();
        return verifyAndParseManifest(
          rawManifestBytes: manRes.bytes,
          signatureB64: sigStr,
          publicKeyB64: _releasePubkeyB64,
          sourceMirror: m.name,
        );
      } catch (e) {
        errors.add('${m.name}: $e');
      }
    }

    if (relayClient != null && relayClient.isVaultEstablished) {
      try {
        final rpc = await relayClient.fetchReleaseManifestViaRelay();
        final rawMan = rpc['manifest_json'] ?? rpc['manifest'];
        final rawSig = (rpc['signature_b64'] ?? rpc['sig_b64'] ?? rpc['sig'] ?? '')
            .toString()
            .trim();
        if (rawMan != null && rawSig.isNotEmpty) {
          final Uint8List manBytes = rawMan is String
              ? Uint8List.fromList(utf8.encode(rawMan))
              : Uint8List.fromList(utf8.encode(jsonEncode(rawMan)));
          return verifyAndParseManifest(
            rawManifestBytes: manBytes,
            signatureB64: rawSig,
            publicKeyB64: _releasePubkeyB64,
            sourceMirror: 'Host LAN Relay',
          );
        }
        final err = (rpc['error'] ?? '').toString().trim();
        errors.add(err.isNotEmpty
            ? 'Host LAN Relay: $err'
            : 'Host LAN Relay: missing manifest or signature');
      } catch (e) {
        errors.add('Host LAN Relay: $e');
      }
    }

    throw StateError(
      errors.isEmpty
          ? 'No reachable update mirror found'
          : 'All update mirrors failed: ${errors.join(' | ')}',
    );
  }

  Future<List<({String name, Uri manifestUri, Uri sigUri})>>
      _defaultManifestMirrors() async {
    final mirrors = <({String name, Uri manifestUri, Uri sigUri})>[];

    // 1. Discover latest GitHub release tag via API (sorted by semver!)
    try {
      final apiUri = Uri.https(
        'api.github.com',
        '/repos/$kGitHubRepoSlug/releases',
        const {'per_page': '10'},
      );
      final res = await _transport.getBytes(apiUri);
      if (res.statusCode >= 200 && res.statusCode < 300) {
        final decoded = jsonDecode(utf8.decode(res.bytes));
        if (decoded is List && decoded.isNotEmpty) {
          final tags = decoded
              .whereType<Map>()
              .where((r) => r['draft'] != true)
              .map((r) => (r['tag_name'] ?? '').toString().trim())
              .where((t) => t.isNotEmpty)
              .toList();
          tags.sort((a, b) => compareSemver(b, a));
          if (tags.isNotEmpty) {
            final bestTag = Uri.encodeComponent(tags.first);
            mirrors.add((
              name: 'GitHub',
              manifestUri: Uri.parse(
                'https://github.com/$kGitHubRepoSlug/releases/download/$bestTag/RELEASE_MANIFEST.json',
              ),
              sigUri: Uri.parse(
                'https://github.com/$kGitHubRepoSlug/releases/download/$bestTag/RELEASE_MANIFEST.json.sig',
              ),
            ));
          }
        }
      }
    } catch (_) {}

    // Direct GitHub latest/download fallback
    mirrors.add((
      name: 'GitHub Latest',
      manifestUri: Uri.parse(
        'https://github.com/$kGitHubRepoSlug/releases/latest/download/RELEASE_MANIFEST.json',
      ),
      sigUri: Uri.parse(
        'https://github.com/$kGitHubRepoSlug/releases/latest/download/RELEASE_MANIFEST.json.sig',
      ),
    ));

    // 2. GitLab Release mirror fallback
    final glEncoded = Uri.encodeComponent(kGitLabProjectPath);
    try {
      final glApi = Uri.parse(
        'https://gitlab.com/api/v4/projects/$glEncoded/releases?per_page=10',
      );
      final res = await _transport.getBytes(glApi);
      if (res.statusCode >= 200 && res.statusCode < 300) {
        final decoded = jsonDecode(utf8.decode(res.bytes));
        if (decoded is List && decoded.isNotEmpty) {
          final releases = decoded.whereType<Map>().toList()
            ..sort((a, b) => compareSemver(
                  (b['tag_name'] ?? '').toString(),
                  (a['tag_name'] ?? '').toString(),
                ));
          final top = releases.first;
          final tag = (top['tag_name'] ?? '').toString().trim();
          final assets = top['assets'] is Map ? (top['assets'] as Map)['links'] : null;
          Uri? manUri;
          Uri? sigUri;
          if (assets is List) {
            for (final link in assets.whereType<Map>()) {
              final name = (link['name'] ?? '').toString().trim();
              final url = (link['direct_asset_url'] ?? link['url'] ?? '').toString().trim();
              if (name == 'RELEASE_MANIFEST.json' && url.startsWith('https://')) {
                manUri = Uri.tryParse(url);
              } else if (name == 'RELEASE_MANIFEST.json.sig' && url.startsWith('https://')) {
                sigUri = Uri.tryParse(url);
              }
            }
          }
          if (manUri != null && sigUri != null) {
            mirrors.add((name: 'GitLab', manifestUri: manUri, sigUri: sigUri));
          } else if (tag.isNotEmpty) {
            final safeVer = Uri.encodeComponent(tag);
            mirrors.add((
              name: 'GitLab Generic',
              manifestUri: Uri.parse(
                'https://gitlab.com/api/v4/projects/$glEncoded/packages/generic/ai-netcontroller/$safeVer/RELEASE_MANIFEST.json',
              ),
              sigUri: Uri.parse(
                'https://gitlab.com/api/v4/projects/$glEncoded/packages/generic/ai-netcontroller/$safeVer/RELEASE_MANIFEST.json.sig',
              ),
            ));
          }
        }
      }
    } catch (_) {}

    return mirrors;
  }

  List<Uri> _resolveArtifactDownloadUris(
    ReleaseManifest manifest,
    ReleaseArtifact artifact,
  ) {
    final uris = <Uri>[];
    void addIfHttps(String? raw) {
      if (raw == null || raw.trim().isEmpty) return;
      final u = Uri.tryParse(raw.trim());
      if (u != null && u.scheme == 'https' && !uris.contains(u)) {
        uris.add(u);
      }
    }

    addIfHttps(artifact.mirrors['github']);
    addIfHttps(artifact.mirrors['gitlab']);
    addIfHttps(artifact.downloadUrl);

    final encodedTag = Uri.encodeComponent(manifest.tag);
    final encodedFile = Uri.encodeComponent(artifact.filename);
    if (manifest.mirrors['github'] != null) {
      addIfHttps(
        'https://github.com/$kGitHubRepoSlug/releases/download/$encodedTag/$encodedFile',
      );
    }
    if (uris.isEmpty) {
      addIfHttps(
        'https://github.com/$kGitHubRepoSlug/releases/download/$encodedTag/$encodedFile',
      );
      final glEncoded = Uri.encodeComponent(kGitLabProjectPath);
      addIfHttps(
        'https://gitlab.com/api/v4/projects/$glEncoded/packages/generic/ai-netcontroller/$encodedTag/$encodedFile',
      );
    }
    return uris;
  }

  /// Downloads the ABI-matched APK, verifies SHA-256 off the UI isolate,
  /// checks unknown-sources install permission, and invokes `ApkUpdaterBridge.installApk`.
  Future<void> downloadAndInstall() async {
    final manifest = state.latestManifest;
    final artifact = state.targetArtifact;
    if (manifest == null || artifact == null) return;

    if (state.signerMismatch) {
      state = state.copyWith(
        status: AppUpdateStatus.error,
        errorMessage:
            'APK signing certificate differs from the currently installed build. Export Config JSON backup and perform a clean reinstall once.',
      );
      return;
    }

    if (Platform.isAndroid) {
      final canInstall = await _bridge.canRequestPackageInstalls();
      if (!canInstall) {
        state = state.copyWith(
          status: AppUpdateStatus.permissionRequired,
          statusMessage:
              'Allow "Install unknown apps" for AI NetController to install v${manifest.version}.',
        );
        return;
      }
    }

    final updatesDir = await _resolveUpdatesDirectory();
    final safeName = artifact.filename.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final finalFile = File('${updatesDir.path}${Platform.pathSeparator}$safeName');
    final partFile = File('${finalFile.path}.part');

    state = state.copyWith(
      status: AppUpdateStatus.downloading,
      downloadProgress: 0.0,
      bytesReceived: 0,
      totalBytes: artifact.sizeBytes,
      clearError: true,
      statusMessage: 'Downloading ${artifact.filename}...',
    );

    try {
      final uris = _resolveArtifactDownloadUris(manifest, artifact);
      if (uris.isEmpty) {
        throw StateError('No HTTPS download mirror available for ${artifact.filename}');
      }

      Object? lastErr;
      bool downloaded = false;
      for (final uri in uris) {
        try {
          await _transport.downloadToFile(
            uri: uri,
            partFile: partFile,
            expectedTotalBytes: artifact.sizeBytes > 0 ? artifact.sizeBytes : null,
            onProgress: (received, total) {
              if (!mounted) return;
              final denom = total > 0 ? total : artifact.sizeBytes;
              final frac = denom > 0 ? (received / denom).clamp(0.0, 1.0) : 0.0;
              state = state.copyWith(
                downloadProgress: frac,
                bytesReceived: received,
                totalBytes: denom,
              );
            },
          );
          downloaded = true;
          break;
        } catch (e) {
          lastErr = e;
        }
      }
      if (!downloaded) {
        throw StateError('APK download failed across all mirrors: $lastErr');
      }

      if (!mounted) return;
      state = state.copyWith(
        status: AppUpdateStatus.verifying,
        downloadProgress: 1.0,
        statusMessage: 'Verifying SHA-256 integrity...',
      );

      final partPath = partFile.path;
      final actualSha = await Isolate.run<String>(() async {
        final d = await crypto_pkg.sha256.bind(File(partPath).openRead()).first;
        return d.toString().toLowerCase();
      });
      if (actualSha != artifact.sha256.toLowerCase()) {
        try {
          if (partFile.existsSync()) partFile.deleteSync();
        } catch (_) {}
        throw StateError(
          'SHA-256 mismatch (expected ${artifact.sha256}, got $actualSha)',
        );
      }

      if (finalFile.existsSync()) {
        finalFile.deleteSync();
      }
      await partFile.rename(finalFile.path);

      if (!mounted) return;
      state = state.copyWith(
        status: AppUpdateStatus.installing,
        statusMessage: 'Launching verified Android installer...',
      );

      final res = await _bridge.installApk(
        filePath: finalFile.path,
        expectedSha256: artifact.sha256,
      );
      if (!mounted) return;

      switch (res.status) {
        case 'SUCCESS':
          state = state.copyWith(
            status: AppUpdateStatus.completed,
            statusMessage: 'Updated to v${manifest.version}!',
          );
        case 'PENDING_USER_ACTION':
          state = state.copyWith(
            status: AppUpdateStatus.awaitingUserAction,
            statusMessage: 'Confirm installation in the Android system prompt.',
          );
        case 'USER_CANCELLED':
          state = state.copyWith(
            status: AppUpdateStatus.updateAvailable,
            statusMessage: 'Update installation cancelled by user.',
          );
        case 'SIGNATURE_MISMATCH':
          state = state.copyWith(
            status: AppUpdateStatus.error,
            signerMismatch: true,
            errorMessage: res.message,
            statusMessage: res.message,
          );
        default:
          state = state.copyWith(
            status: AppUpdateStatus.error,
            errorMessage: res.message.isNotEmpty ? res.message : 'Install failed',
            statusMessage: res.message.isNotEmpty ? res.message : 'Install failed',
          );
      }
    } catch (e) {
      if (!mounted) return;
      state = state.copyWith(
        status: AppUpdateStatus.error,
        errorMessage: e.toString(),
        statusMessage: 'Update failed: $e',
      );
    }
  }

  Future<bool> openPermissionSettings() => _bridge.openUnknownSourcesSettings();

  void dismissBanner() {
    state = state.copyWith(bannerDismissed: true);
  }
}
