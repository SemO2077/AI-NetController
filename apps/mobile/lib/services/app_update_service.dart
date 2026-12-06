import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ainet_core/updater.dart' as core_updater;
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../constants/version.dart';
import 'hive_box_guard.dart';
import 'host_connection_client.dart';

export 'package:ainet_core/crypto.dart' show Ed25519Verifier;
export 'package:ainet_core/updater.dart' show ReleaseArtifact, ReleaseManifest;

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

/// [ReleaseArtifact], [ReleaseManifest], and [Ed25519Verifier] are re-exported
/// from `package:ainet_core/updater.dart` and `package:ainet_core/crypto.dart`.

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
  final core_updater.ReleaseManifest? latestManifest;
  final core_updater.ReleaseArtifact? targetArtifact;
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
    core_updater.ReleaseManifest? latestManifest,
    bool clearManifest = false,
    core_updater.ReleaseArtifact? targetArtifact,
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
  static String canonicalJsonEncode(dynamic value) =>
      core_updater.canonicalJsonEncode(value);

  /// Compares two semver strings with prerelease awareness:
  /// `0.130.0 > 0.130.0-beta.2 > 0.130.0-beta.1 > 0.120.0`.
  static int compareSemver(String aRaw, String bRaw) =>
      core_updater.compareSemver(aRaw, bRaw);

  /// Selects the best APK artifact for [supportedAbis] (`arm64-v8a` split
  /// preferred over `universal`, or `armeabi-v7a` / `x86_64` when matched).
  static core_updater.ReleaseArtifact? selectBestApkArtifact(
    core_updater.ReleaseManifest manifest, {
    required List<String> supportedAbis,
  }) =>
      core_updater.selectArtifactForPlatform(
        manifest,
        targetPlatform: 'android',
        supportedAbis: supportedAbis,
      );

  /// Verifies an untrusted manifest + `.sig` pair using Ed25519 and parses
  /// [core_updater.ReleaseManifest], throwing [StateError] on signature/format failure.
  static core_updater.ReleaseManifest verifyAndParseManifest({
    required Uint8List rawManifestBytes,
    required String signatureB64,
    String publicKeyB64 = kDefaultReleaseManifestEd25519PubkeyB64,
    String sourceMirror = 'unknown',
  }) =>
      core_updater.verifyAndParseManifest(
        rawManifestBytes: rawManifestBytes,
        signatureB64: signatureB64,
        publicKeyB64: publicKeyB64,
        sourceMirror: sourceMirror,
      );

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

  Future<core_updater.ReleaseManifest> _fetchVerifiedManifest({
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
    core_updater.ReleaseManifest manifest,
    core_updater.ReleaseArtifact artifact,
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
