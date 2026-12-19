/// Release Catalog & ETag-Cached Remote Mirror Fetcher (`GET /api/releases/latest`).
///
/// Uses `ainet_core`'s [MultiMirrorReleaseFetcher] + Ed25519 `.sig` verification
/// to query GitHub & GitLab release APIs with `If-None-Match` ETag caching and
/// in-memory TTL cache, merging the latest remote release with local
/// `public/releases/` manifests and falling back gracefully when offline.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ainet_core/updater.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../update/self_updater.dart';

const String kDefaultGithubReleasesApiUrl =
    'https://api.github.com/repos/SemO2077/AI-NetController/releases?per_page=20';
const String kDefaultGitlabReleasesApiUrl =
    'https://gitlab.com/api/v4/projects/ryu-group7483245%2Fai-netcontroller/releases?per_page=20';
const String kGithubReleaseTagBase =
    'https://github.com/SemO2077/AI-NetController/releases/tag';
const String kGithubReleaseDlBase =
    'https://github.com/SemO2077/AI-NetController/releases/download';
const String kGitlabReleaseTagBase =
    'https://gitlab.com/ryu-group7483245/ai-netcontroller/-/releases';
const String kGitlabGenericPkgBase =
    'https://gitlab.com/api/v4/projects/ryu-group7483245%2Fai-netcontroller/packages/generic/ainetcontroller';

class RemoteReleaseRecord {
  const RemoteReleaseRecord({
    required this.source,
    required this.tag,
    required this.prerelease,
    required this.htmlUrl,
    required this.body,
    this.publishedAt,
    required this.fetchedAtMs,
    this.manifest,
    this.rawManifest,
    this.signatureB64,
    required this.ed25519Status,
    this.ed25519Reason,
  });

  final String source;
  final String tag;
  final bool prerelease;
  final String htmlUrl;
  final String body;
  final String? publishedAt;
  final int fetchedAtMs;
  final ReleaseManifest? manifest;
  final Map<String, dynamic>? rawManifest;
  final String? signatureB64;
  final String ed25519Status;
  final String? ed25519Reason;
}

class ReleaseCatalogService {
  ReleaseCatalogService({
    required this.selfUpdater,
    this.repoRootDir,
    this.appVersion = '0.145.0',
    this.channel = 'beta',
    this.githubReleasesApiUrl = kDefaultGithubReleasesApiUrl,
    this.gitlabReleasesApiUrl = kDefaultGitlabReleasesApiUrl,
    this.cacheTtl = const Duration(seconds: 180),
    this.remoteTimeout = const Duration(milliseconds: 2500),
    this.enableRemoteFetch = true,
    http.Client? apiClient,
    UpdateTransport? updateTransport,
  })  : _apiClientOverride = apiClient,
        _updateTransportOverride = updateTransport;

  final SelfUpdater selfUpdater;
  final Directory? repoRootDir;
  final String appVersion;
  final String channel;
  final String githubReleasesApiUrl;
  final String gitlabReleasesApiUrl;
  final Duration cacheTtl;
  final Duration remoteTimeout;
  final bool enableRemoteFetch;
  final http.Client? _apiClientOverride;
  final UpdateTransport? _updateTransportOverride;
  http.Client? _lazyApiClient;
  MultiMirrorReleaseFetcher? _lazyFetcher;

  http.Client get _apiClient => _lazyApiClient ??= (_apiClientOverride ?? http.Client());
  MultiMirrorReleaseFetcher get _fetcher => _lazyFetcher ??= MultiMirrorReleaseFetcher(
        transport: _updateTransportOverride ??
            DefaultHttpUpdateTransport(
              client: _apiClient,
              timeout: remoteTimeout,
            ),
        publicKeyB64: selfUpdater.publicKeyB64,
      );

  String? _githubEtag;
  List<Map<String, dynamic>>? _githubRawReleases;
  String? _gitlabEtag;
  List<Map<String, dynamic>>? _gitlabRawReleases;
  RemoteReleaseRecord? _cachedSummary;
  int _checkedAtMs = 0;
  Future<({RemoteReleaseRecord? release, String? error, bool fromCache})>?
      _inFlightQuery;

  void close() {
    _lazyFetcher?.close();
    _lazyFetcher = null;
    _lazyApiClient?.close();
    _lazyApiClient = null;
  }

  static Map<String, String> buildReleaseMirrors(String tag) {
    final String encTag = Uri.encodeComponent(tag);
    return <String, String>{
      'github': '$kGithubReleaseTagBase/$encTag',
      'gitlab': '$kGitlabReleaseTagBase/$encTag',
      'local': '/releases/$tag/RELEASE_MANIFEST.json',
    };
  }

  static bool isPrereleaseSemver(String raw) {
    final SemVer? v = SemVer.tryParse(raw.replaceFirst(RegExp(r'^[vV]'), ''));
    return v != null && v.isPrerelease;
  }

  static Map<String, dynamic>? selectLatestReleaseRecord(
    List<dynamic> releases, {
    required bool includePrereleases,
  }) {
    final List<Map<String, dynamic>> filtered = <Map<String, dynamic>>[];
    for (final Object? item in releases) {
      if (item is! Map) continue;
      final Map<String, dynamic> rec = Map<String, dynamic>.from(item);
      final String tag = (rec['tag_name'] ?? '').toString().trim();
      if (tag.isEmpty || rec['draft'] == true) continue;
      final bool isPre = rec['prerelease'] == true || isPrereleaseSemver(tag);
      if (!includePrereleases && isPre) continue;
      filtered.add(rec);
    }
    if (filtered.isEmpty) return null;
    filtered.sort(
      (Map<String, dynamic> a, Map<String, dynamic> b) => compareSemver(
        (b['tag_name'] ?? '').toString(),
        (a['tag_name'] ?? '').toString(),
      ),
    );
    return filtered.first;
  }

  static bool isTrustedReleaseAssetUrl(String rawUrl) {
    final Uri? u = Uri.tryParse(rawUrl.trim());
    if (u == null) return false;
    final String scheme = u.scheme.toLowerCase();
    final String host = u.host.toLowerCase();
    if (scheme == 'http' &&
        (host == '127.0.0.1' || host == 'localhost' || host == '::1')) {
      return true;
    }
    if (scheme != 'https') return false;
    return host == 'github.com' ||
        host.endsWith('.github.com') ||
        host == 'objects.githubusercontent.com' ||
        host == 'release-assets.githubusercontent.com' ||
        host == 'gitlab.com' ||
        host.endsWith('.gitlab.com');
  }

  Future<({RemoteReleaseRecord? release, String? error, bool fromCache})>
      queryLatestRemoteRelease({bool force = false}) {
    if (!enableRemoteFetch) {
      return Future<({RemoteReleaseRecord? release, String? error, bool fromCache})>.value((
        release: null,
        error: 'Remote release check disabled',
        fromCache: false,
      ));
    }

    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!force &&
        _cachedSummary != null &&
        (nowMs - _checkedAtMs) < cacheTtl.inMilliseconds) {
      return Future<({RemoteReleaseRecord? release, String? error, bool fromCache})>.value(
        (release: _cachedSummary, error: null, fromCache: true),
      );
    }

    final Future<({RemoteReleaseRecord? release, String? error, bool fromCache})>?
        existing = _inFlightQuery;
    if (existing != null && !force) {
      return existing;
    }

    final Future<({RemoteReleaseRecord? release, String? error, bool fromCache})>
        req = _runRemoteReleaseQuery(nowMs);
    _inFlightQuery = req;
    return req.whenComplete(() {
      if (identical(_inFlightQuery, req)) {
        _inFlightQuery = null;
      }
    });
  }

  Future<({RemoteReleaseRecord? release, String? error, bool fromCache})>
      _runRemoteReleaseQuery(int nowMs) async {

    final bool includePrereleases =
        channel.toLowerCase() != 'stable' || isPrereleaseSemver(appVersion);
    final String userAgent = 'AI-NetController/$appVersion';

    // 1. GitHub Releases with ETag conditional caching
    String ghError = 'No releases found in GitHub response';
    if (githubReleasesApiUrl.isNotEmpty) {
      try {
        final Map<String, String> headers = <String, String>{
          'Accept': 'application/vnd.github+json',
          'User-Agent': userAgent,
          if (_githubEtag != null) 'If-None-Match': _githubEtag!,
        };
        final http.Response resp = await _apiClient
            .get(Uri.parse(githubReleasesApiUrl), headers: headers)
            .timeout(remoteTimeout);
        if (resp.statusCode == HttpStatus.notModified &&
            _githubRawReleases != null &&
            _cachedSummary?.source == 'github') {
          _checkedAtMs = nowMs;
          return (release: _cachedSummary, error: null, fromCache: true);
        }
        if (resp.statusCode >= 200 && resp.statusCode < 300) {
          final String? etag = resp.headers['etag'];
          if (etag != null && etag.isNotEmpty) _githubEtag = etag;
          final Object? parsed = jsonDecode(resp.body);
          if (parsed is List) {
            _githubRawReleases = parsed
                .whereType<Map<dynamic, dynamic>>()
                .map((Map<dynamic, dynamic> m) => Map<String, dynamic>.from(m))
                .toList();
            final Map<String, dynamic>? chosen = selectLatestReleaseRecord(
              _githubRawReleases!,
              includePrereleases: includePrereleases,
            );
            if (chosen != null) {
              final RemoteReleaseRecord? rec = await _buildRemoteRecord(
                source: 'github',
                chosen: chosen,
                nowMs: nowMs,
                isGithub: true,
              );
              if (rec != null && rec.ed25519Status == 'verified') {
                _cachedSummary = rec;
                _checkedAtMs = nowMs;
                return (release: rec, error: null, fromCache: false);
              }
              if (rec != null) {
                ghError = 'GitHub manifest verification failed: ${rec.ed25519Reason ?? rec.ed25519Status}';
              }
            }
          }
        } else {
          ghError = 'GitHub API returned HTTP ${resp.statusCode}';
        }
      } catch (e) {
        ghError = 'GitHub unreachable: $e';
      }
    }

    // 2. GitLab Releases fallback with ETag caching
    String glError = 'No releases found in GitLab response';
    if (gitlabReleasesApiUrl.isNotEmpty) {
      try {
        final Map<String, String> headers = <String, String>{
          'Accept': 'application/json',
          'User-Agent': userAgent,
          if (_gitlabEtag != null) 'If-None-Match': _gitlabEtag!,
        };
        final http.Response resp = await _apiClient
            .get(Uri.parse(gitlabReleasesApiUrl), headers: headers)
            .timeout(remoteTimeout);
        if (resp.statusCode == HttpStatus.notModified &&
            _gitlabRawReleases != null &&
            _cachedSummary?.source == 'gitlab') {
          _checkedAtMs = nowMs;
          return (release: _cachedSummary, error: null, fromCache: true);
        }
        if (resp.statusCode >= 200 && resp.statusCode < 300) {
          final String? etag = resp.headers['etag'];
          if (etag != null && etag.isNotEmpty) _gitlabEtag = etag;
          final Object? parsed = jsonDecode(resp.body);
          if (parsed is List) {
            _gitlabRawReleases = parsed
                .whereType<Map<dynamic, dynamic>>()
                .map((Map<dynamic, dynamic> m) => Map<String, dynamic>.from(m))
                .toList();
            final Map<String, dynamic>? chosen = selectLatestReleaseRecord(
              _gitlabRawReleases!,
              includePrereleases: includePrereleases,
            );
            if (chosen != null) {
              final RemoteReleaseRecord? rec = await _buildRemoteRecord(
                source: 'gitlab',
                chosen: chosen,
                nowMs: nowMs,
                isGithub: false,
              );
              if (rec != null && rec.ed25519Status == 'verified') {
                _cachedSummary = rec;
                _checkedAtMs = nowMs;
                return (release: rec, error: null, fromCache: false);
              }
              if (rec != null) {
                glError = 'GitLab manifest verification failed: ${rec.ed25519Reason ?? rec.ed25519Status}';
              }
            }
          }
        } else {
          glError = 'GitLab API returned HTTP ${resp.statusCode}';
        }
      } catch (e) {
        glError = 'GitLab unreachable: $e';
      }
    }

    return (release: null, error: '$ghError; $glError', fromCache: false);
  }

  Future<RemoteReleaseRecord?> _buildRemoteRecord({
    required String source,
    required Map<String, dynamic> chosen,
    required int nowMs,
    required bool isGithub,
  }) async {
    final String tag = (chosen['tag_name'] ?? '').toString().trim();
    if (tag.isEmpty) return null;
    final String encTag = Uri.encodeComponent(tag);

    String manifestUrl;
    String sigUrl;
    if (isGithub) {
      String? foundMan;
      String? foundSig;
      if (chosen['assets'] is List) {
        for (final Object? asset in chosen['assets'] as List) {
          if (asset is Map) {
            final String name = (asset['name'] ?? '').toString();
            final String dl = (asset['browser_download_url'] ?? '').toString();
            if (name == 'RELEASE_MANIFEST.json' && dl.isNotEmpty) {
              foundMan = dl;
            } else if (name == 'RELEASE_MANIFEST.json.sig' && dl.isNotEmpty) {
              foundSig = dl;
            }
          }
        }
      }
      manifestUrl =
          foundMan ?? '$kGithubReleaseDlBase/$encTag/RELEASE_MANIFEST.json';
      sigUrl =
          foundSig ?? '$kGithubReleaseDlBase/$encTag/RELEASE_MANIFEST.json.sig';
    } else {
      String? foundMan;
      String? foundSig;
      if (chosen['assets'] is Map && (chosen['assets'] as Map)['links'] is List) {
        for (final Object? link in (chosen['assets'] as Map)['links'] as List) {
          if (link is Map) {
            final String name = (link['name'] ?? '').toString();
            final String url = (link['direct_asset_url'] ?? link['url'] ?? '').toString();
            if (name == 'RELEASE_MANIFEST.json' && url.isNotEmpty) {
              foundMan = url;
            } else if (name == 'RELEASE_MANIFEST.json.sig' && url.isNotEmpty) {
              foundSig = url;
            }
          }
        }
      }
      manifestUrl =
          foundMan ?? '$kGitlabGenericPkgBase/$encTag/RELEASE_MANIFEST.json';
      sigUrl =
          foundSig ?? '$kGitlabGenericPkgBase/$encTag/RELEASE_MANIFEST.json.sig';
    }

    ReleaseManifest? verifiedManifest;
    Map<String, dynamic>? rawMap;
    String? sigB64;
    String edStatus = 'missing';
    String? edReason;

    if (isTrustedReleaseAssetUrl(manifestUrl) &&
        isTrustedReleaseAssetUrl(sigUrl)) {
      try {
        final ({ReleaseManifest manifest, String signatureB64}) fetched =
            await _fetcher.fetchVerifiedManifest(<ReleaseMirrorTarget>[
          ReleaseMirrorTarget(
            name: source,
            manifestUri: Uri.parse(manifestUrl),
            sigUri: Uri.parse(sigUrl),
          ),
        ]);
        verifiedManifest = fetched.manifest;
        sigB64 = fetched.signatureB64;
        rawMap = _manifestToMap(fetched.manifest);
        edStatus = 'verified';
        edReason = 'Ed25519 signature verified via ainet_core';
      } catch (e) {
        edStatus = 'invalid';
        edReason = '$e';
      }
    } else {
      edStatus = 'invalid';
      edReason = 'Untrusted remote manifest asset URL rejected';
    }

    final String rawBody =
        (chosen['body'] ?? chosen['description'] ?? '').toString();
    final String boundedBody =
        rawBody.length > 2000 ? rawBody.substring(0, 2000) : rawBody;
    final String htmlUrl = isGithub
        ? (chosen['html_url'] ?? '$kGithubReleaseTagBase/$encTag').toString()
        : ((chosen['_links'] is Map
                    ? (chosen['_links'] as Map)['self']
                    : null) ??
                '$kGitlabReleaseTagBase/$encTag')
            .toString();

    return RemoteReleaseRecord(
      source: source,
      tag: tag,
      prerelease: chosen['prerelease'] == true || isPrereleaseSemver(tag),
      htmlUrl: htmlUrl,
      body: boundedBody,
      publishedAt: (chosen['published_at'] ?? chosen['released_at'])?.toString(),
      fetchedAtMs: nowMs,
      manifest: verifiedManifest,
      rawManifest: rawMap,
      signatureB64: sigB64,
      ed25519Status: edStatus,
      ed25519Reason: edReason,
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
        'androidVersionCode': m.androidVersionCode,
        'androidCertSha256': m.androidCertSha256,
        'publishedAt': m.publishedAt,
        'mirrors': m.mirrors,
        'artifacts':
            m.artifacts.map((ReleaseArtifact a) => a.toJson()).toList(),
      };

  Future<Map<String, dynamic>> getMergedLatestRelease({
    bool forceRemote = false,
  }) async {
    final local = selfUpdater.findLocalReleaseManifest();
    final remoteRes = await queryLatestRemoteRelease(force: forceRemote);
    final RemoteReleaseRecord? remote = remoteRes.release;

    final String localTag = local?.manifest.tag ?? 'v$appVersion';
    final String remoteTag = remote?.tag ?? '';

    final bool remoteVerified =
        remote != null && remote.manifest != null && remote.ed25519Status == 'verified';
    final bool useRemote = remoteVerified &&
        (local == null || compareSemver(remoteTag, localTag) >= 0);

    final String effectiveTag =
        (useRemote && remoteTag.isNotEmpty) ? remoteTag : localTag;
    final Map<String, dynamic>? chosenRawManifest =
        useRemote ? remote.rawManifest : local?.rawManifest;
    final ReleaseManifest? chosenManifest =
        useRemote ? remote.manifest : local?.manifest;
    final String? sigRaw =
        useRemote ? remote.signatureB64 : local?.signatureB64;

    final Map<String, dynamic> verification;
    if (useRemote) {
      verification = <String, dynamic>{
        'ed25519Status': remote.ed25519Status,
        'ed25519Reason': remote.ed25519Reason,
      };
    } else if (local != null) {
      verification = <String, dynamic>{
        'ed25519Status': 'verified',
        'ed25519Reason': 'Ed25519 signature verified via ainet_core',
      };
    } else if (remote != null && remote.ed25519Status == 'invalid') {
      verification = <String, dynamic>{
        'ed25519Status': 'invalid',
        'ed25519Reason': remote.ed25519Reason ??
            'Remote Ed25519 manifest signature verification failed',
      };
    } else {
      verification = <String, dynamic>{
        'ed25519Status': 'missing',
        'ed25519Reason': 'No signed manifest cached locally or reachable remotely',
      };
    }

    String localPatchNotes = '';
    if (repoRootDir != null) {
      final File pn = File(p.join(repoRootDir!.path, 'PATCH_NOTES.md'));
      if (pn.existsSync()) localPatchNotes = pn.readAsStringSync();
    }

    final Map<String, String> mirrors = (chosenManifest != null &&
            chosenManifest.mirrors.isNotEmpty)
        ? chosenManifest.mirrors
        : buildReleaseMirrors(effectiveTag);

    return <String, dynamic>{
      'success': true,
      'latestTag': effectiveTag,
      'source': useRemote
          ? remote.source
          : (local != null ? 'local' : 'fallback'),
      'fromCache': remoteRes.fromCache,
      if (remoteRes.error != null) 'remoteCheckError': remoteRes.error,
      'manifest': chosenRawManifest,
      'localManifest': local?.rawManifest,
      'remoteManifest': remote?.rawManifest,
      'signatureRawText': sigRaw,
      'verification': verification,
      'mirrors': mirrors,
      'releaseNotes': (useRemote && remote.body.isNotEmpty)
          ? remote.body
          : localPatchNotes,
      'versionMeta': <String, dynamic>{
        'semver': appVersion,
        'channel': chosenManifest?.channel ??
            (isPrereleaseSemver(appVersion) ? 'beta' : 'stable'),
        'minCompatibleAgent':
            chosenManifest?.minCompatibleAgent ?? '0.120.0',
      },
    };
  }
}
