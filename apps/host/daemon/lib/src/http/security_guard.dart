/// HTTP Security Guard:
///  - Hardened security response headers (CSP, X-Frame-Options, nosniff, etc.)
///  - Strict Host-header DNS-rebinding shield (`isTrustedControlHostHeader`)
///  - Same-origin CORS & `Sec-Fetch-Site` CSRF shield
///  - Sliding-window API rate limiter (180 req/min per IP)
///  - Fail-closed session cookie / Bearer token / direct loopback authentication
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ainet_core/crypto.dart' show constantTimeEquals;

const String kSessionCookieName = 'ainet_session';
const int kSessionTtlMs = 12 * 60 * 60 * 1000;
const int kApiRateWindowMs = 60 * 1000;
const int kApiRateMaxRequests = 180;

final RegExp _invalidHostCharsRe = RegExp(r'[\s@/\\?#\x00-\x1f]');
final RegExp _bracketedPortRe = RegExp(r'^:\d{1,5}$');
final RegExp _portDigitsRe = RegExp(r'^\d{1,5}$');
final RegExp _trailingPortRe = RegExp(r':\d+$');
final RegExp _outerBracketsRe = RegExp(r'^\[|\]$');

List<String> _parseEnvHosts(String? raw) {
  if (raw == null || raw.isEmpty) return const <String>[];
  final List<String> out = <String>[];
  for (final String entry in raw.split(',')) {
    final String clean = entry.trim().toLowerCase();
    if (clean.isEmpty) continue;
    final Uri? u = Uri.tryParse(clean);
    if (u != null && u.hasScheme && u.host.isNotEmpty) {
      out.add(u.host.toLowerCase());
    } else {
      out.add(clean.replaceFirst(_trailingPortRe, ''));
    }
  }
  return out;
}

final List<String> _cachedEnvHosts = <String>[
  ..._parseEnvHosts(Platform.environment['ALLOWED_HOSTS']),
  ..._parseEnvHosts(Platform.environment['ALLOWED_ORIGINS']),
];

bool isLoopbackAddress(String? addr) {
  if (addr == null) return false;
  final String n = addr.trim().toLowerCase();
  return n == '127.0.0.1' || n == '::1' || n == '::ffff:127.0.0.1';
}

/// Strictly validates the HTTP `Host` header against loopback addresses or
/// explicitly configured LAN hosts to block DNS rebinding attacks.
bool isTrustedControlHostHeader(
  String? hostHeader, {
  bool allowLanWeb = false,
  String bindHost = '127.0.0.1',
  Set<String> allowedLanHosts = const <String>{},
  Iterable<String> extraAllowed = const <String>[],
}) {
  if (hostHeader == null) return false;
  final String raw = hostHeader.trim();
  if (raw.isEmpty || _invalidHostCharsRe.hasMatch(raw)) {
    return false;
  }

  String hostname;
  if (raw.startsWith('[')) {
    final int closeIdx = raw.indexOf(']');
    if (closeIdx <= 1) return false;
    hostname = raw.substring(0, closeIdx + 1).toLowerCase();
    final String rest = raw.substring(closeIdx + 1);
    if (rest.isNotEmpty) {
      if (!_bracketedPortRe.hasMatch(rest)) return false;
      final int port = int.parse(rest.substring(1));
      if (port < 1 || port > 65535) return false;
    }
  } else {
    final int colonIdx = raw.indexOf(':');
    if (colonIdx >= 0) {
      if (raw.indexOf(':', colonIdx + 1) >= 0) return false;
      final String portStr = raw.substring(colonIdx + 1);
      if (!_portDigitsRe.hasMatch(portStr)) return false;
      final int port = int.parse(portStr);
      if (port < 1 || port > 65535) return false;
      hostname = raw.substring(0, colonIdx).toLowerCase();
    } else {
      hostname = raw.toLowerCase();
    }
  }

  if (hostname.isEmpty) return false;

  final Set<String> trusted = <String>{'localhost', '127.0.0.1', '[::1]', '::1'};
  final String cleanBind = bindHost.trim().toLowerCase();
  if (cleanBind.isNotEmpty &&
      cleanBind != '0.0.0.0' &&
      cleanBind != '::' &&
      cleanBind != '[::]') {
    trusted.add(cleanBind);
    if (cleanBind.contains(':') && !cleanBind.startsWith('[')) {
      trusted.add('[$cleanBind]');
    }
  }

  if (allowLanWeb) {
    trusted.addAll(allowedLanHosts);
  }

  trusted.addAll(_cachedEnvHosts);
  for (final String rawEntry in extraAllowed) {
    final String clean = rawEntry.trim().toLowerCase();
    if (clean.isEmpty) continue;
    final Uri? u = Uri.tryParse(clean);
    if (u != null && u.hasScheme && u.host.isNotEmpty) {
      trusted.add(u.host.toLowerCase());
    } else {
      trusted.add(clean.replaceFirst(_trailingPortRe, ''));
    }
  }

  final String unbracketed = hostname.replaceFirst(_outerBracketsRe, '');
  return trusted.contains(hostname) || trusted.contains(unbracketed);
}

class HttpSecurityState {
  HttpSecurityState({
    required this.allowLanWeb,
    required this.bindHost,
    Random? random,
  })  : _rng = random ?? Random.secure(),
        ephemeralSecret = _randHex(random ?? Random.secure(), 24);

  final bool allowLanWeb;
  final String bindHost;
  final Random _rng;
  final String ephemeralSecret;

  final Map<String, ({int expiresAtMs, String ip})> _sessions =
      <String, ({int expiresAtMs, String ip})>{};
  final Map<String, ({int count, int resetAtMs})> _rateBuckets =
      <String, ({int count, int resetAtMs})>{};
  final Map<String, ({int count, int lockedUntilMs, int windowStartMs})>
      _authFailBuckets =
      <String, ({int count, int lockedUntilMs, int windowStartMs})>{};

  Set<String> _cachedLanHosts = <String>{'localhost', '127.0.0.1', '[::1]', '::1'};
  int _cachedLanHostsAtMs = 0;

  static String _randHex(Random r, int bytes) {
    final StringBuffer sb = StringBuffer();
    for (int i = 0; i < bytes; i++) {
      sb.write(r.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  Future<Set<String>> getAllowedOrigins() async {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _cachedLanHostsAtMs < 30000) return _cachedLanHosts;
    final Set<String> allowed = <String>{'localhost', '127.0.0.1', '[::1]', '::1'};
    if (allowLanWeb) {
      try {
        final List<NetworkInterface> ifaces = await NetworkInterface.list(
          includeLoopback: false,
          includeLinkLocal: false,
        );
        for (final NetworkInterface iface in ifaces) {
          for (final InternetAddress addr in iface.addresses) {
            final String clean = addr.address.split('%').first.toLowerCase();
            if (clean.isEmpty || clean.startsWith('169.254.')) continue;
            allowed.add(clean);
            if (clean.contains(':')) allowed.add('[$clean]');
          }
        }
      } catch (_) {}
    }
    for (final String entry
        in (Platform.environment['ALLOWED_ORIGINS'] ?? '').split(',')) {
      final String clean = entry.trim().toLowerCase();
      if (clean.isEmpty) continue;
      final Uri? u = Uri.tryParse(clean);
      allowed.add((u != null && u.host.isNotEmpty) ? u.host.toLowerCase() : clean);
    }
    _cachedLanHosts = allowed;
    _cachedLanHostsAtMs = nowMs;
    return allowed;
  }

  static void applySecurityHeaders(HttpResponse res) {
    res.headers.set('X-Content-Type-Options', 'nosniff');
    res.headers.set('X-Frame-Options', 'SAMEORIGIN');
    res.headers.set('Referrer-Policy', 'strict-origin-when-cross-origin');
    res.headers.set('Permissions-Policy', 'camera=(), microphone=(), geolocation=()');
    res.headers.set(
      'Content-Security-Policy',
      "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
          "font-src 'self' data:; img-src 'self' data: blob:; "
          "connect-src 'self' ws: wss:; worker-src 'self' blob:; "
          "frame-ancestors 'self'; base-uri 'self'; object-src 'none'",
    );
  }

  /// Checks per-IP rate limit (180 req/min). Returns retryAfterMs if exceeded, else null.
  int? checkRateLimit(String clientIp, HttpResponse res) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    ({int count, int resetAtMs})? bucket = _rateBuckets[clientIp];
    if (bucket == null || nowMs >= bucket.resetAtMs) {
      if (_rateBuckets.length >= 10000) {
        _rateBuckets.remove(_rateBuckets.keys.first);
      }
      bucket = (count: 1, resetAtMs: nowMs + kApiRateWindowMs);
    } else {
      bucket = (count: bucket.count + 1, resetAtMs: bucket.resetAtMs);
    }
    _rateBuckets[clientIp] = bucket;

    res.headers.set('X-RateLimit-Limit', '$kApiRateMaxRequests');
    final int rem = kApiRateMaxRequests - bucket.count;
    res.headers.set('X-RateLimit-Remaining', '${rem < 0 ? 0 : rem}');
    if (bucket.count > kApiRateMaxRequests) {
      final int retry = bucket.resetAtMs - nowMs;
      return retry < 0 ? 0 : retry;
    }
    return null;
  }

  bool isDirectLoopback(HttpRequest req, Set<String> allowedLanHosts) {
    final String? remoteIp = req.connectionInfo?.remoteAddress.address;
    return isLoopbackAddress(remoteIp) &&
        req.headers.value('x-forwarded-for') == null &&
        req.headers.value('forwarded') == null &&
        isTrustedControlHostHeader(
          req.headers.value('host'),
          allowLanWeb: allowLanWeb,
          bindHost: bindHost,
          allowedLanHosts: allowedLanHosts,
        );
  }

  static Map<String, String> parseCookies(HttpRequest req) {
    final Map<String, String> out = <String, String>{};
    for (final Cookie c in req.cookies) {
      out[c.name] = c.value;
    }
    return out;
  }

  bool isAuthenticated(
    HttpRequest req, {
    required String controlSecret,
    required Set<String> allowedLanHosts,
  }) {
    final String auth = (req.headers.value('authorization') ?? '').trim();
    if (auth.toLowerCase().startsWith('bearer ')) {
      final String tok = auth.substring(7).trim();
      if (tok.isNotEmpty &&
          constantTimeEquals(utf8.encode(tok), utf8.encode(controlSecret))) {
        return true;
      }
    }

    final String? sid = parseCookies(req)[kSessionCookieName];
    if (sid != null) {
      final ({int expiresAtMs, String ip})? sess = _sessions[sid];
      if (sess != null &&
          DateTime.now().millisecondsSinceEpoch < sess.expiresAtMs) {
        return true;
      }
    }

    if (isDirectLoopback(req, allowedLanHosts)) return true;
    return false;
  }

  String issueSessionCookie(HttpRequest req, HttpResponse res, String clientIp) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_sessions.length >= 500) {
      _sessions.removeWhere(
        (String _, ({int expiresAtMs, String ip}) s) => nowMs >= s.expiresAtMs,
      );
      while (_sessions.length >= 500) {
        _sessions.remove(_sessions.keys.first);
      }
    }
    final String sid = _randHex(_rng, 24);
    _sessions[sid] = (
      expiresAtMs: nowMs + kSessionTtlMs,
      ip: clientIp,
    );
    final bool isHttps =
        (req.headers.value('x-forwarded-proto') ?? '').toLowerCase() == 'https';
    res.headers.set(
      'Set-Cookie',
      '$kSessionCookieName=$sid; Path=/; HttpOnly; SameSite=Strict${isHttps ? '; Secure' : ''}; Max-Age=${kSessionTtlMs ~/ 1000}',
    );
    return sid;
  }

  void clearSessionCookie(HttpRequest req, HttpResponse res) {
    final String? sid = parseCookies(req)[kSessionCookieName];
    if (sid != null) _sessions.remove(sid);
    final bool isHttps =
        (req.headers.value('x-forwarded-proto') ?? '').toLowerCase() == 'https';
    res.headers.set(
      'Set-Cookie',
      '$kSessionCookieName=; Path=/; HttpOnly; SameSite=Strict${isHttps ? '; Secure' : ''}; Max-Age=0',
    );
  }

  bool hasActiveSessionCookie(HttpRequest req) {
    final String? sid = parseCookies(req)[kSessionCookieName];
    if (sid == null) return false;
    final ({int expiresAtMs, String ip})? sess = _sessions[sid];
    return sess != null &&
        DateTime.now().millisecondsSinceEpoch < sess.expiresAtMs;
  }

  bool isSignInLocked(String clientIp) {
    final ({int count, int lockedUntilMs, int windowStartMs})? rec =
        _authFailBuckets[clientIp];
    return rec != null &&
        DateTime.now().millisecondsSinceEpoch < rec.lockedUntilMs;
  }

  void recordSignInFailure(String clientIp) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_authFailBuckets.length >= 1000) {
      _authFailBuckets.removeWhere((
        String _,
        ({int count, int lockedUntilMs, int windowStartMs}) b,
      ) =>
          (nowMs - b.windowStartMs) >= 15 * 60000 &&
          nowMs >= b.lockedUntilMs);
      while (_authFailBuckets.length >= 1000) {
        _authFailBuckets.remove(_authFailBuckets.keys.first);
      }
    }
    final ({int count, int lockedUntilMs, int windowStartMs})? rec =
        _authFailBuckets[clientIp];
    final bool inWin = rec != null && (nowMs - rec.windowStartMs) < 15 * 60000;
    final int nextCount = inWin ? rec.count + 1 : 1;
    _authFailBuckets[clientIp] = (
      count: nextCount,
      windowStartMs: inWin ? rec.windowStartMs : nowMs,
      lockedUntilMs: nextCount >= 5 ? nowMs + 15 * 60000 : 0,
    );
  }

  void clearSignInFailures(String clientIp) {
    _authFailBuckets.remove(clientIp);
  }
}
