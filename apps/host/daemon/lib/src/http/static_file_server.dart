/// Static Asset Server with automatic `.br` (Brotli) and `.gz` (Gzip)
/// pre-compressed asset negotiation, path-traversal protection, and SPA fallback.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

class StaticFileServer {
  StaticFileServer({required this.rootDir});

  final Directory rootDir;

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

  /// Serves a static file or SPA `index.html` fallback for [req].
  /// Returns `true` if a response was written, `false` if [rootDir] does not exist.
  Future<bool> serve(HttpRequest req) async {
    if (!rootDir.existsSync()) return false;
    final String canonicalRoot = p.canonicalize(rootDir.path);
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
    if (candidatePath != canonicalRoot && !p.isWithin(canonicalRoot, candidatePath)) {
      req.response
        ..statusCode = HttpStatus.forbidden
        ..write('Path traversal blocked');
      await req.response.close();
      return true;
    }

    File target = File(candidatePath);
    bool isSpaFallback = false;
    if (!target.existsSync() || FileSystemEntity.isDirectorySync(candidatePath)) {
      // Only fall back to index.html for navigation routes (no file extension or .html)
      final File indexFile = File(p.join(canonicalRoot, 'index.html'));
      if (!indexFile.existsSync()) {
        req.response
          ..statusCode = HttpStatus.notFound
          ..write('Not Found');
        await req.response.close();
        return true;
      }
      target = indexFile;
      isSpaFallback = true;
    }

    final String acceptEncoding =
        (req.headers.value('accept-encoding') ?? '').toLowerCase();
    File toServe = target;
    String? contentEncoding;

    // Prefer pre-compressed .br over .gz when client advertises support
    if (_supportsEncoding(acceptEncoding, 'br')) {
      final File brFile = File('${target.path}.br');
      if (brFile.existsSync()) {
        toServe = brFile;
        contentEncoding = 'br';
      }
    }
    if (contentEncoding == null && _supportsEncoding(acceptEncoding, 'gzip')) {
      final File gzFile = File('${target.path}.gz');
      if (gzFile.existsSync()) {
        toServe = gzFile;
        contentEncoding = 'gzip';
      }
    }

    final String ext = p.extension(target.path).toLowerCase();
    final String contentType = _mimeTypes[ext] ?? 'application/octet-stream';
    final int length = toServe.lengthSync();

    req.response.statusCode = HttpStatus.ok;
    req.response.headers.set('Content-Type', contentType);
    req.response.headers.set('Content-Length', '$length');
    req.response.headers.set('Vary', 'Accept-Encoding');
    if (contentEncoding != null) {
      req.response.headers.set('Content-Encoding', contentEncoding);
    }
    if (!isSpaFallback && relPath.startsWith('assets/')) {
      req.response.headers.set('Cache-Control', 'public, max-age=31536000, immutable');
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
          if (norm == 'q=0' || norm == 'q=0.0' || norm == 'q=0.00' || norm == 'q=0.000') {
            return false;
          }
        }
        return true;
      }
    }
    return false;
  }
}
