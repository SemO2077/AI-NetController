/// Static Asset Server with startup pre-compressed `.br` (Brotli) / `.gz` (Gzip)
/// asset indexing, path-traversal protection, and O(1) SPA fallback.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

class _IndexedAsset {
  _IndexedAsset({
    required this.rawFile,
    required this.rawLength,
    required this.contentType,
    required this.isImmutableAsset,
    required this.etag,
    required this.mtimeMs,
    this.brFile,
    this.brLength,
    this.brEtag,
    this.gzFile,
    this.gzLength,
    this.gzEtag,
  });

  final File rawFile;
  final int rawLength;
  final String contentType;
  final bool isImmutableAsset;
  final String etag;
  final int mtimeMs;
  final File? brFile;
  final int? brLength;
  final String? brEtag;
  final File? gzFile;
  final int? gzLength;
  final String? gzEtag;

  Uint8List? cachedRawBytes;
  Uint8List? cachedBrBytes;
  Uint8List? cachedGzBytes;
}

class StaticFileServer {
  StaticFileServer({required this.rootDir}) {
    warmIndex();
  }

  static const int maxIndexedAssets = 512;
  static const int maxInMemoryFileBytes = 512 * 1024;
  static const int maxInMemoryCacheTotalBytes = 16 * 1024 * 1024;

  final Directory rootDir;
  String? _canonicalRoot;
  bool _indexBuilt = false;
  final Map<String, _IndexedAsset> _assets = <String, _IndexedAsset>{};
  _IndexedAsset? _indexFallback;
  int _cachedMemoryBytes = 0;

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

  static String _buildEtag(int len, int mtimeMs, String suffix) =>
      '"$len-$mtimeMs$suffix"';

  /// Scans [rootDir] once at startup to cache resolved asset paths, byte
  /// lengths, MIME types, ETags, and `.br` / `.gz` pre-compressed variants.
  void warmIndex() {
    _assets.clear();
    _indexFallback = null;
    _indexBuilt = false;
    _cachedMemoryBytes = 0;
    if (!rootDir.existsSync()) {
      _canonicalRoot = null;
      return;
    }

    final String root = p.canonicalize(rootDir.path);
    _canonicalRoot = root;

    final Map<String, ({File file, int length, int mtimeMs})> rawFiles =
        <String, ({File file, int length, int mtimeMs})>{};
    final Map<String, ({File file, int length, int mtimeMs})> brVariants =
        <String, ({File file, int length, int mtimeMs})>{};
    final Map<String, ({File file, int length, int mtimeMs})> gzVariants =
        <String, ({File file, int length, int mtimeMs})>{};

    for (final FileSystemEntity ent
        in Directory(root).listSync(recursive: true, followLinks: false)) {
      if (ent is! File) continue;
      final String rel = p.relative(ent.path, from: root).replaceAll('\\', '/');
      final FileStat st = ent.statSync();
      final int len = st.size;
      final int mtimeMs = st.modified.millisecondsSinceEpoch;
      if (rel.endsWith('.br') && rel.length > 3) {
        brVariants[rel.substring(0, rel.length - 3)] =
            (file: ent, length: len, mtimeMs: mtimeMs);
      } else if (rel.endsWith('.gz') && rel.length > 3) {
        gzVariants[rel.substring(0, rel.length - 3)] =
            (file: ent, length: len, mtimeMs: mtimeMs);
      } else {
        rawFiles[rel] = (file: ent, length: len, mtimeMs: mtimeMs);
      }
    }

    for (final MapEntry<String, ({File file, int length, int mtimeMs})> e
        in rawFiles.entries) {
      final String rel = e.key;
      final String ext = p.extension(rel).toLowerCase();
      final ({File file, int length, int mtimeMs})? br = brVariants[rel];
      final ({File file, int length, int mtimeMs})? gz = gzVariants[rel];
      final _IndexedAsset asset = _IndexedAsset(
        rawFile: e.value.file,
        rawLength: e.value.length,
        contentType: _mimeTypes[ext] ?? 'application/octet-stream',
        isImmutableAsset: rel.startsWith('assets/'),
        etag: _buildEtag(e.value.length, e.value.mtimeMs, ''),
        mtimeMs: e.value.mtimeMs,
        brFile: br?.file,
        brLength: br?.length,
        brEtag: br != null ? _buildEtag(br.length, br.mtimeMs, '-br') : null,
        gzFile: gz?.file,
        gzLength: gz?.length,
        gzEtag: gz != null ? _buildEtag(gz.length, gz.mtimeMs, '-gz') : null,
      );
      _assets[rel] = asset;
    }

    _indexFallback = _assets['index.html'];
    _indexBuilt = true;
  }

  void _evictAssetsIfNeeded() {
    while (_assets.length >= maxIndexedAssets) {
      final _IndexedAsset? removed = _assets.remove(_assets.keys.first);
      if (removed != null) {
        _cachedMemoryBytes -= (removed.cachedRawBytes?.length ?? 0) +
            (removed.cachedBrBytes?.length ?? 0) +
            (removed.cachedGzBytes?.length ?? 0);
      }
    }
    if (_cachedMemoryBytes < 0) _cachedMemoryBytes = 0;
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
    final FileStat st = target.statSync();
    final File brFile = File('$candidatePath.br');
    final File gzFile = File('$candidatePath.gz');
    final FileStat? brSt = brFile.existsSync() ? brFile.statSync() : null;
    final FileStat? gzSt = gzFile.existsSync() ? gzFile.statSync() : null;
    final String ext = p.extension(target.path).toLowerCase();
    final int mtimeMs = st.modified.millisecondsSinceEpoch;
    final int? brMtime = brSt?.modified.millisecondsSinceEpoch;
    final int? gzMtime = gzSt?.modified.millisecondsSinceEpoch;
    final _IndexedAsset asset = _IndexedAsset(
      rawFile: target,
      rawLength: st.size,
      contentType: _mimeTypes[ext] ?? 'application/octet-stream',
      isImmutableAsset: relPath.startsWith('assets/'),
      etag: _buildEtag(st.size, mtimeMs, ''),
      mtimeMs: mtimeMs,
      brFile: brSt != null ? brFile : null,
      brLength: brSt?.size,
      brEtag: brSt != null ? _buildEtag(brSt.size, brMtime!, '-br') : null,
      gzFile: gzSt != null ? gzFile : null,
      gzLength: gzSt?.size,
      gzEtag: gzSt != null ? _buildEtag(gzSt.size, gzMtime!, '-gz') : null,
    );
    _evictAssetsIfNeeded();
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

    // Normalize relative path (collapse /./, //, trailing slashes) before cache lookup
    final String normRelPath = candidatePath == canonicalRoot
        ? 'index.html'
        : p.relative(candidatePath, from: canonicalRoot).replaceAll('\\', '/');

    _IndexedAsset? asset = _assets[normRelPath];
    asset ??= _probeAndCacheMiss(canonicalRoot, normRelPath);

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
    String etag = asset.etag;
    String? contentEncoding;

    // Prefer pre-compressed .br over .gz when client advertises support
    if (asset.brFile != null && _supportsEncoding(acceptEncoding, 'br')) {
      toServe = asset.brFile!;
      length = asset.brLength!;
      etag = asset.brEtag ?? asset.etag;
      contentEncoding = 'br';
    } else if (asset.gzFile != null &&
        _supportsEncoding(acceptEncoding, 'gzip')) {
      toServe = asset.gzFile!;
      length = asset.gzLength!;
      etag = asset.gzEtag ?? asset.etag;
      contentEncoding = 'gzip';
    }

    final String? ifNoneMatch = req.headers.value('if-none-match');
    req.response.headers.set('ETag', etag);
    req.response.headers.set('Vary', 'Accept-Encoding');
    if (!isSpaFallback && asset.isImmutableAsset) {
      req.response.headers
          .set('Cache-Control', 'public, max-age=31536000, immutable');
    } else {
      req.response.headers.set('Cache-Control', 'no-cache');
    }
    if (ifNoneMatch != null && _matchesEtag(ifNoneMatch, etag)) {
      req.response.statusCode = HttpStatus.notModified;
      await req.response.close();
      return true;
    }

    req.response.statusCode = HttpStatus.ok;
    req.response.headers.set('Content-Type', asset.contentType);
    req.response.headers.set('Content-Length', '$length');
    if (contentEncoding != null) {
      req.response.headers.set('Content-Encoding', contentEncoding);
    }

    if (req.method == 'HEAD') {
      await req.response.close();
      return true;
    }

    Uint8List? memBytes;
    if (contentEncoding == null) {
      memBytes = asset.cachedRawBytes;
    } else if (contentEncoding == 'br') {
      memBytes = asset.cachedBrBytes;
    } else if (contentEncoding == 'gzip') {
      memBytes = asset.cachedGzBytes;
    }
    if (memBytes != null) {
      req.response.add(memBytes);
      await req.response.close();
      return true;
    }
    if (length <= maxInMemoryFileBytes &&
        _cachedMemoryBytes + length <= maxInMemoryCacheTotalBytes) {
      try {
        final Uint8List loaded = await toServe.readAsBytes();
        if (contentEncoding == null) {
          asset.cachedRawBytes = loaded;
        } else if (contentEncoding == 'br') {
          asset.cachedBrBytes = loaded;
        } else if (contentEncoding == 'gzip') {
          asset.cachedGzBytes = loaded;
        }
        _cachedMemoryBytes += loaded.length;
        req.response.add(loaded);
        await req.response.close();
        return true;
      } catch (_) {}
    }

    await req.response.addStream(toServe.openRead());
    await req.response.close();
    return true;
  }

  static bool _matchesEtag(String header, String etag) {
    final String trimmed = header.trim();
    if (trimmed == '*') return true;
    for (final String candidate in trimmed.split(',')) {
      final String c = candidate.trim();
      if (c == etag || c == 'W/$etag') return true;
    }
    return false;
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
