/// Static Asset Server with startup pre-compressed `.br` (Brotli) / `.gz` (Gzip)
/// asset indexing, path-traversal protection, and O(1) SPA fallback.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

class _IndexedAsset {
  const _IndexedAsset({
    required this.rawFile,
    required this.rawLength,
    required this.contentType,
    required this.isImmutableAsset,
    this.brFile,
    this.brLength,
    this.gzFile,
    this.gzLength,
  });

  final File rawFile;
  final int rawLength;
  final String contentType;
  final bool isImmutableAsset;
  final File? brFile;
  final int? brLength;
  final File? gzFile;
  final int? gzLength;
}

class StaticFileServer {
  StaticFileServer({required this.rootDir}) {
    warmIndex();
  }

  final Directory rootDir;
  String? _canonicalRoot;
  bool _indexBuilt = false;
  final Map<String, _IndexedAsset> _assets = <String, _IndexedAsset>{};
  _IndexedAsset? _indexFallback;

  static const Map<String, String> _mimeTypes = <String, String>{
    '.html': 'text/html; charset=utf-8',
    '.htm': 'text/html; charset=utf-8',
    '.js': 'application/javascript; charset=utf-8',
    '.mjs': 'application/javascript; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.svg': 'image/svg+xml',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.webp': 'image/webp',
    '.gif': 'image/gif',
    '.ico': 'image/x-icon',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
    '.ttf': 'font/ttf',
    '.wasm': 'application/wasm',
    '.txt': 'text/plain; charset=utf-8',
    '.map': 'application/json; charset=utf-8',
    '.webmanifest': 'application/manifest+json; charset=utf-8',
  };

  int get indexedAssetCount => _assets.length;

  /// Scans [rootDir] once at startup to cache resolved asset paths, byte
  /// lengths, MIME types, and `.br` / `.gz` pre-compressed variants.
  void warmIndex() {
    _assets.clear();
    _indexFallback = null;
    _indexBuilt = false;
    if (!rootDir.existsSync()) {
      _canonicalRoot = null;
      return;
    }

    final String root = p.canonicalize(rootDir.path);
    _canonicalRoot = root;

    final Map<String, ({File file, int length})> rawFiles =
        <String, ({File file, int length})>{};
    final Map<String, ({File file, int length})> brVariants =
        <String, ({File file, int length})>{};
    final Map<String, ({File file, int length})> gzVariants =
        <String, ({File file, int length})>{};

    for (final FileSystemEntity ent
        in Directory(root).listSync(recursive: true, followLinks: false)) {
      if (ent is! File) continue;
      final String rel = p.relative(ent.path, from: root).replaceAll('\\', '/');
      final int len = ent.lengthSync();
      if (rel.endsWith('.br') && rel.length > 3) {
        brVariants[rel.substring(0, rel.length - 3)] = (file: ent, length: len);
      } else if (rel.endsWith('.gz') && rel.length > 3) {
        gzVariants[rel.substring(0, rel.length - 3)] = (file: ent, length: len);
      } else {
        rawFiles[rel] = (file: ent, length: len);
      }
    }

    for (final MapEntry<String, ({File file, int length})> e
        in rawFiles.entries) {
      final String rel = e.key;
      final String ext = p.extension(rel).toLowerCase();
      final ({File file, int length})? br = brVariants[rel];
      final ({File file, int length})? gz = gzVariants[rel];
      final _IndexedAsset asset = _IndexedAsset(
        rawFile: e.value.file,
        rawLength: e.value.length,
        contentType: _mimeTypes[ext] ?? 'application/octet-stream',
        isImmutableAsset: rel.startsWith('assets/'),
        brFile: br?.file,
        brLength: br?.length,
        gzFile: gz?.file,
        gzLength: gz?.length,
      );
      _assets[rel] = asset;
    }

    _indexFallback = _assets['index.html'];
    _indexBuilt = true;
  }

  _IndexedAsset? _probeAndCacheMiss(String canonicalRoot, String relPath) {
    final String candidatePath = p.canonicalize(p.join(canonicalRoot, relPath));
    if (candidatePath != canonicalRoot &&
        !p.isWithin(canonicalRoot, candidatePath)) {
      return null;
    }
    final File target = File(candidatePath);
    if (!target.existsSync() || FileSystemEntity.isDirectorySync(candidatePath)) {
      return null;
    }
    final File brFile = File('$candidatePath.br');
    final File gzFile = File('$candidatePath.gz');
    final bool hasBr = brFile.existsSync();
    final bool hasGz = gzFile.existsSync();
    final String ext = p.extension(target.path).toLowerCase();
    final _IndexedAsset asset = _IndexedAsset(
      rawFile: target,
      rawLength: target.lengthSync(),
      contentType: _mimeTypes[ext] ?? 'application/octet-stream',
      isImmutableAsset: relPath.startsWith('assets/'),
      brFile: hasBr ? brFile : null,
      brLength: hasBr ? brFile.lengthSync() : null,
      gzFile: hasGz ? gzFile : null,
      gzLength: hasGz ? gzFile.lengthSync() : null,
    );
    _assets[relPath] = asset;
    if (relPath == 'index.html') _indexFallback = asset;
    return asset;
  }

  /// Serves a static file or SPA `index.html` fallback for [req].
  /// Returns `true` if a response was written, `false` if [rootDir] does not exist.
  Future<bool> serve(HttpRequest req) async {
    if (!_indexBuilt) {
      warmIndex();
    }
    final String? canonicalRoot = _canonicalRoot;
    if (canonicalRoot == null) return false;

    final String rawPath = req.uri.path;

    // Decode & strip leading slashes safely
    String relPath;
    try {
      relPath = Uri.decodeComponent(rawPath);
    } catch (_) {
      req.response
        ..statusCode = HttpStatus.badRequest
        ..write('Bad path encoding');
      await req.response.close();
      return true;
    }
    if (relPath.contains('\x00') || relPath.contains('\\')) {
      req.response
        ..statusCode = HttpStatus.forbidden
        ..write('Forbidden');
      await req.response.close();
      return true;
    }
    while (relPath.startsWith('/')) {
      relPath = relPath.substring(1);
    }
    if (relPath.isEmpty) {
      relPath = 'index.html';
    }

    final String candidatePath = p.canonicalize(p.join(canonicalRoot, relPath));
    if (candidatePath != canonicalRoot &&
        !p.isWithin(canonicalRoot, candidatePath)) {
      req.response
        ..statusCode = HttpStatus.forbidden
        ..write('Path traversal blocked');
      await req.response.close();
      return true;
    }

    _IndexedAsset? asset = _assets[relPath];
    asset ??= _probeAndCacheMiss(canonicalRoot, relPath);

    bool isSpaFallback = false;
    if (asset == null) {
      final _IndexedAsset? idx =
          _indexFallback ?? _probeAndCacheMiss(canonicalRoot, 'index.html');
      if (idx == null) {
        req.response
          ..statusCode = HttpStatus.notFound
          ..write('Not Found');
        await req.response.close();
        return true;
      }
      asset = idx;
      isSpaFallback = true;
    }

    final String acceptEncoding =
        (req.headers.value('accept-encoding') ?? '').toLowerCase();
    File toServe = asset.rawFile;
    int length = asset.rawLength;
    String? contentEncoding;

    // Prefer pre-compressed .br over .gz when client advertises support
    if (asset.brFile != null && _supportsEncoding(acceptEncoding, 'br')) {
      toServe = asset.brFile!;
      length = asset.brLength!;
      contentEncoding = 'br';
    } else if (asset.gzFile != null &&
        _supportsEncoding(acceptEncoding, 'gzip')) {
      toServe = asset.gzFile!;
      length = asset.gzLength!;
      contentEncoding = 'gzip';
    }

    req.response.statusCode = HttpStatus.ok;
    req.response.headers.set('Content-Type', asset.contentType);
    req.response.headers.set('Content-Length', '$length');
    req.response.headers.set('Vary', 'Accept-Encoding');
    if (contentEncoding != null) {
      req.response.headers.set('Content-Encoding', contentEncoding);
    }
    if (!isSpaFallback && asset.isImmutableAsset) {
      req.response.headers
          .set('Cache-Control', 'public, max-age=31536000, immutable');
    } else {
      req.response.headers.set('Cache-Control', 'no-cache');
    }

    if (req.method == 'HEAD') {
      await req.response.close();
      return true;
    }

    await req.response.addStream(toServe.openRead());
    await req.response.close();
    return true;
  }

  static bool _supportsEncoding(String acceptEncoding, String encoding) {
    for (final String part in acceptEncoding.split(',')) {
      final List<String> pieces = part.trim().split(';');
      if (pieces.isEmpty) continue;
      if (pieces.first.trim() == encoding) {
        // Respect explicit q=0 rejection
        for (final String param in pieces.skip(1)) {
          final String norm = param.trim().replaceAll(' ', '');
          if (norm == 'q=0' ||
              norm == 'q=0.0' ||
              norm == 'q=0.00' ||
              norm == 'q=0.000') {
            return false;
          }
        }
        return true;
      }
    }
    return false;
  }
}
