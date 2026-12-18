import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../security/network_validators.dart';
import 'release_manifest.dart';

/// Mirror endpoint pair for fetching signed `RELEASE_MANIFEST.json` + `.sig`.
@immutable
class ReleaseMirrorTarget {
  final String name;
  final Uri manifestUri;
  final Uri sigUri;

  const ReleaseMirrorTarget({
    required this.name,
    required this.manifestUri,
    required this.sigUri,
  });
}

/// Abstract transport for fetching manifests and streaming verified artifacts.
abstract interface class UpdateTransport {
  Future<({Uint8List bytes, int statusCode})> getBytes(Uri uri);

  Future<void> downloadToFile({
    required Uri uri,
    required File partFile,
    int? expectedTotalBytes,
    void Function(int received, int total)? onProgress,
  });
}

/// Default `package:http` transport with 8 MiB manifest cap and `.part` resume.
class DefaultHttpUpdateTransport implements UpdateTransport {
  static const int maxManifestBytes = 8 * 1024 * 1024;
  static const int maxArtifactBytes = 512 * 1024 * 1024;

  final http.Client _client;
  final bool _ownsClient;
  final Duration timeout;
  final String userAgent;

  DefaultHttpUpdateTransport({
    http.Client? client,
    this.timeout = const Duration(seconds: 20),
    this.userAgent = 'AINetController-Core-Updater/1.0',
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null;

  @override
  Future<({Uint8List bytes, int statusCode})> getBytes(Uri uri) async {
    final http.Request req = http.Request('GET', uri)
      ..headers['user-agent'] = userAgent
      ..headers['accept'] = 'application/json, text/plain, */*';
    final http.StreamedResponse resp = await _client.send(req).timeout(timeout);
    final BytesBuilder builder = BytesBuilder(copy: false);
    await for (final List<int> chunk in resp.stream.timeout(timeout)) {
      if (builder.length + chunk.length > maxManifestBytes) {
        throw StateError('Manifest response exceeded $maxManifestBytes bytes');
      }
      builder.add(chunk);
    }
    return (bytes: builder.takeBytes(), statusCode: resp.statusCode);
  }

  @override
  Future<void> downloadToFile({
    required Uri uri,
    required File partFile,
    int? expectedTotalBytes,
    void Function(int received, int total)? onProgress,
  }) async {
    if (!partFile.parent.existsSync()) {
      partFile.parent.createSync(recursive: true);
    }
    int existingBytes = partFile.existsSync() ? partFile.lengthSync() : 0;
    if (expectedTotalBytes != null &&
        expectedTotalBytes > 0 &&
        existingBytes > expectedTotalBytes) {
      partFile.deleteSync();
      existingBytes = 0;
    }

    final http.Request req = http.Request('GET', uri)
      ..headers['user-agent'] = userAgent;
    if (existingBytes > 0) {
      req.headers['range'] = 'bytes=$existingBytes-';
    }
    final http.StreamedResponse resp = await _client.send(req).timeout(timeout);

    final bool append;
    int received;
    if (resp.statusCode == HttpStatus.partialContent && existingBytes > 0) {
      append = true;
      received = existingBytes;
    } else if (resp.statusCode == HttpStatus.ok) {
      append = false;
      received = 0;
    } else if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
        expectedTotalBytes != null &&
        existingBytes == expectedTotalBytes) {
      await resp.stream.drain<void>().catchError((_) {});
      onProgress?.call(existingBytes, expectedTotalBytes);
      return;
    } else {
      await resp.stream.drain<void>().catchError((_) {});
      throw HttpException(
        'HTTP ${resp.statusCode} while downloading update artifact',
        uri: uri,
      );
    }

    final int contentLen = resp.contentLength ?? 0;
    final int total = (expectedTotalBytes != null && expectedTotalBytes > 0)
        ? expectedTotalBytes
        : (contentLen > 0 ? (append ? existingBytes + contentLen : contentLen) : 0);

    final RandomAccessFile raf =
        await partFile.open(mode: append ? FileMode.append : FileMode.write);
    try {
      await for (final List<int> chunk
          in resp.stream.timeout(const Duration(seconds: 45))) {
        received += chunk.length;
        if (received > maxArtifactBytes) {
          throw StateError(
            'Artifact download exceeded $maxArtifactBytes byte limit',
          );
        }
        await raf.writeFrom(chunk);
        onProgress?.call(received, total);
      }
      await raf.flush();
    } finally {
      await raf.close();
    }
  }

  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }
}

/// Multi-mirror manifest fetcher and SHA-256-verified artifact downloader.
class MultiMirrorReleaseFetcher {
  final UpdateTransport transport;
  final String publicKeyB64;

  const MultiMirrorReleaseFetcher({
    required this.transport,
    this.publicKeyB64 = kDefaultReleaseManifestEd25519PubkeyB64,
  });

  /// Closes the underlying HTTP transport if owned by [DefaultHttpUpdateTransport].
  void close() {
    if (transport case final DefaultHttpUpdateTransport httpTransport) {
      httpTransport.close();
    }
  }

  /// Fetches and Ed25519-verifies a manifest across [mirrors] in order.
  ///
  /// Refuses insecure non-HTTPS URLs (except loopback) and rejects any mirror
  /// whose `.sig` does not verify under [publicKeyB64].
  Future<({ReleaseManifest manifest, String signatureB64})>
      fetchVerifiedManifest(List<ReleaseMirrorTarget> mirrors) async {
    Object? lastError;
    for (final ReleaseMirrorTarget mirror in mirrors) {
      try {
        _assertSafeUpdateUri(mirror.manifestUri);
        _assertSafeUpdateUri(mirror.sigUri);

        final ({Uint8List bytes, int statusCode}) manResp =
            await transport.getBytes(mirror.manifestUri);
        if (manResp.statusCode < 200 || manResp.statusCode >= 300) {
          throw StateError(
            'Mirror ${mirror.name} returned HTTP ${manResp.statusCode} for manifest',
          );
        }

        final ({Uint8List bytes, int statusCode}) sigResp =
            await transport.getBytes(mirror.sigUri);
        if (sigResp.statusCode < 200 || sigResp.statusCode >= 300) {
          throw StateError(
            'Mirror ${mirror.name} returned HTTP ${sigResp.statusCode} for signature',
          );
        }
        final String sigB64 = String.fromCharCodes(sigResp.bytes).trim();
        final ReleaseManifest manifest = verifyAndParseManifest(
          rawManifestBytes: manResp.bytes,
          signatureB64: sigB64,
          publicKeyB64: publicKeyB64,
          sourceMirror: mirror.name,
        );
        return (manifest: manifest, signatureB64: sigB64);
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError(
      'All release mirrors failed verification: ${lastError ?? "no mirrors provided"}',
    );
  }

  /// Collects ordered candidate download URLs for [artifact] across mirrors.
  static List<Uri> collectArtifactUris(
    ReleaseManifest manifest,
    ReleaseArtifact artifact, {
    List<String> extraUrls = const <String>[],
  }) {
    final List<Uri> out = <Uri>[];
    final Set<String> seen = <String>{};

    void tryAdd(String raw) {
      final String clean = raw.trim();
      if (clean.isEmpty || !seen.add(clean)) return;
      final UrlValidationResult check = validateExternalHttpUrlSyntax(
        clean,
        requireHttps: false,
        allowLoopback: true,
      );
      if (!check.valid || check.uri == null) return;
      final Uri uri = check.uri!;
      if (uri.scheme.toLowerCase() == 'https' || _isLoopbackHost(uri.host)) {
        out.add(uri);
      }
    }

    for (final String u in extraUrls) {
      tryAdd(u);
    }
    for (final String key in const <String>['github', 'gitlab', 'local']) {
      final String? u = artifact.mirrors[key];
      if (u != null) tryAdd(u);
    }
    tryAdd(artifact.downloadUrl);
    if (artifact.filename.isNotEmpty) {
      for (final String key in const <String>['github', 'gitlab', 'local']) {
        final String? base = manifest.mirrors[key];
        if (base != null && base.trim().isNotEmpty) {
          tryAdd('${base.trim().replaceAll(RegExp(r'/+$'), '')}/${artifact.filename}');
        }
      }
    }
    return out;
  }

  /// Downloads [artifact] across mirror URLs into [destination], verifying SHA-256
  /// before atomically promoting `.part` -> [destination].
  Future<File> downloadAndVerifyArtifact({
    required ReleaseManifest manifest,
    required ReleaseArtifact artifact,
    required File destination,
    List<String> extraUrls = const <String>[],
    void Function(int received, int total)? onProgress,
  }) async {
    final List<Uri> uris = collectArtifactUris(
      manifest,
      artifact,
      extraUrls: extraUrls,
    );
    if (uris.isEmpty) {
      throw StateError('No safe HTTPS/loopback download URLs for ${artifact.filename}');
    }

    final File partFile = File('${destination.path}.part');
    Object? lastError;

    for (final Uri uri in uris) {
      try {
        await transport.downloadToFile(
          uri: uri,
          partFile: partFile,
          expectedTotalBytes: artifact.sizeBytes > 0 ? artifact.sizeBytes : null,
          onProgress: onProgress,
        );
        if (artifact.sha256.isNotEmpty) {
          final bool ok = await verifyFileSha256(partFile, artifact.sha256);
          if (!ok) {
            if (partFile.existsSync()) partFile.deleteSync();
            throw StateError(
              'SHA-256 verification failed for ${artifact.filename} from $uri',
            );
          }
        }
        if (destination.existsSync()) destination.deleteSync();
        return partFile.renameSync(destination.path);
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError(
      'Failed to download and verify ${artifact.filename}: $lastError',
    );
  }

  static void _assertSafeUpdateUri(Uri uri) {
    final String scheme = uri.scheme.toLowerCase();
    if (scheme == 'https' && uri.host.trim().isNotEmpty) return;
    if (scheme == 'http' && _isLoopbackHost(uri.host)) return;
    throw ArgumentError('Refusing insecure update URL: $uri');
  }

  static bool _isLoopbackHost(String host) {
    String h = host.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']')) {
      h = h.substring(1, h.length - 1);
    }
    return h == '127.0.0.1' || h == 'localhost' || h == '::1';
  }
}
