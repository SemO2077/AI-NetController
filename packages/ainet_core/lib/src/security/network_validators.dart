import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Result of validating an external HTTP(S) URL against SSRF rules.
@immutable
class UrlValidationResult {
  final bool valid;
  final Uri? uri;
  final String? error;

  const UrlValidationResult._({
    required this.valid,
    this.uri,
    this.error,
  });

  const UrlValidationResult.ok(Uri uri)
      : this._(valid: true, uri: uri);

  const UrlValidationResult.rejected(String error)
      : this._(valid: false, error: error);
}

/// Result of validating a target Host Agent LAN / loopback address.
@immutable
class LanHostValidationResult {
  final bool ok;
  final String? host;
  final String? wsHost;
  final String? error;

  const LanHostValidationResult._({
    required this.ok,
    this.host,
    this.wsHost,
    this.error,
  });

  const LanHostValidationResult.ok({
    required String host,
    required String wsHost,
  }) : this._(ok: true, host: host, wsHost: wsHost);

  const LanHostValidationResult.rejected(String error)
      : this._(ok: false, error: error);
}

/// Returns `true` if [rawIp] falls inside private, loopback, link-local,
/// multicast, CGNAT, or reserved IPv4/IPv6 ranges.
bool isPrivateOrSpecialIp(String rawIp) {
  String candidate = rawIp.trim().toLowerCase();
  if (candidate.startsWith('[') && candidate.endsWith(']')) {
    candidate = candidate.substring(1, candidate.length - 1);
  }
  final int zoneIdx = candidate.indexOf('%');
  if (zoneIdx >= 0) {
    candidate = candidate.substring(0, zoneIdx);
  }
  final InternetAddress? addr = InternetAddress.tryParse(candidate);
  if (addr == null) return false;
  return _isPrivateOrSpecialAddress(addr);
}

bool _isPrivateOrSpecialAddress(InternetAddress addr) {
  final Uint8List raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
    final int a = raw[0], b = raw[1], c = raw[2], d = raw[3];
    if (a == 0) return true; // 0.0.0.0/8 unspecified
    if (a == 10) return true; // 10.0.0.0/8 RFC 1918
    if (a == 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 CGNAT / Alibaba IMDS
    if (a == 127) return true; // 127.0.0.0/8 loopback
    if (a == 169 && b == 254) return true; // 169.254.0.0/16 link-local / AWS/GCP/Azure IMDS
    if (a == 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12 RFC 1918
    if (a == 192 && b == 0 && c == 0) return true; // 192.0.0.0/24 IETF protocol
    if (a == 192 && b == 0 && c == 2) return true; // TEST-NET-1
    if (a == 192 && b == 168) return true; // 192.168.0.0/16 RFC 1918
    if (a == 198 && (b == 18 || b == 19)) return true; // benchmarking
    if (a == 198 && b == 51 && c == 100) return true; // TEST-NET-2
    if (a == 203 && b == 0 && c == 113) return true; // TEST-NET-3
    if (a >= 224) return true; // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
    if (a == 255 && b == 255 && c == 255 && d == 255) return true;
    return false;
  }

  if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
    final bool allZero = raw.every((int x) => x == 0);
    if (allZero) return true; // ::
    bool isLoopback = true;
    for (int i = 0; i < 15; i++) {
      if (raw[i] != 0) {
        isLoopback = false;
        break;
      }
    }
    if (isLoopback && raw[15] == 1) return true; // ::1

    // IPv4-mapped IPv6 (::ffff:a.b.c.d)
    bool isV4Mapped = true;
    for (int i = 0; i < 10; i++) {
      if (raw[i] != 0) {
        isV4Mapped = false;
        break;
      }
    }
    if (isV4Mapped && raw[10] == 0xFF && raw[11] == 0xFF) {
      final InternetAddress mapped = InternetAddress.fromRawAddress(
        Uint8List.sublistView(raw, 12, 16),
      );
      return _isPrivateOrSpecialAddress(mapped);
    }

    if (raw[0] == 0xFE && (raw[1] & 0xC0) == 0x80) return true; // fe80::/10 link-local
    if ((raw[0] & 0xFE) == 0xFC) return true; // fc00::/7 ULA
    if (raw[0] == 0xFF) return true; // ff00::/8 multicast
    if (raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0x0D && raw[3] == 0xB8) {
      return true; // 2001:db8::/32 documentation
    }
    return false;
  }
  return false;
}

final RegExp _strictOctetRe = RegExp(r'^(0|[1-9]\d{0,2})$');
final RegExp _lanHostForbiddenRe = RegExp(r'[\s@/\\?#%]');
final RegExp _nonPrintableAsciiRe = RegExp(r'[^\x21-\x7e]');

bool _isStrictIpv4LanOrLoopback(String candidate) {
  final List<String> parts = candidate.split('.');
  if (parts.length != 4) return false;
  final List<int> nums = <int>[];
  for (final String part in parts) {
    if (!_strictOctetRe.hasMatch(part)) return false;
    final int? val = int.tryParse(part);
    if (val == null || val < 0 || val > 255) return false;
    nums.add(val);
  }
  final int a = nums[0], b = nums[1], c = nums[2], d = nums[3];
  if (a == 127 && b == 0 && c == 0 && d == 1) return true;
  if (a == 10) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  if (a == 192 && b == 168) return true;
  return false;
}

bool _isAllowedIpv6LanOrLoopback(String candidate) {
  final InternetAddress? addr = InternetAddress.tryParse(candidate);
  if (addr == null || addr.type != InternetAddressType.IPv6) return false;
  final Uint8List raw = addr.rawAddress;
  if (raw.length != 16) return false;
  bool isLoopback = true;
  for (int i = 0; i < 15; i++) {
    if (raw[i] != 0) {
      isLoopback = false;
      break;
    }
  }
  if (isLoopback && raw[15] == 1) return true;
  return (raw[0] & 0xFE) == 0xFC; // fc00::/7 ULA
}

/// Validates a Host Agent target address, allowing only loopback or RFC 1918 / IPv6 ULA LAN hosts.
LanHostValidationResult validateLanAgentHost(String rawHost) {
  final String trimmed = rawHost.trim();
  if (trimmed.isEmpty) {
    return const LanHostValidationResult.ok(
      host: '127.0.0.1',
      wsHost: '127.0.0.1',
    );
  }
  if (trimmed.length > 64 ||
      _lanHostForbiddenRe.hasMatch(trimmed) ||
      _nonPrintableAsciiRe.hasMatch(trimmed)) {
    return const LanHostValidationResult.rejected(
      'Invalid target agent host format (SSRF protection)',
    );
  }

  final String lower = trimmed.toLowerCase();
  if (lower == 'localhost') {
    return const LanHostValidationResult.ok(
      host: '127.0.0.1',
      wsHost: '127.0.0.1',
    );
  }

  String candidate = lower;
  bool hadBrackets = false;
  if (candidate.startsWith('[') || candidate.endsWith(']')) {
    if (!(candidate.startsWith('[') && candidate.endsWith(']'))) {
      return const LanHostValidationResult.rejected(
        'Malformed bracketed IPv6 host address',
      );
    }
    candidate = candidate.substring(1, candidate.length - 1);
    hadBrackets = true;
  }

  if (candidate.startsWith('::ffff:')) {
    final String mappedV4 = candidate.substring(7);
    if (_isStrictIpv4LanOrLoopback(mappedV4)) {
      return LanHostValidationResult.ok(host: mappedV4, wsHost: mappedV4);
    }
    return LanHostValidationResult.rejected(
      'Rejected non-LAN target IPv4-mapped address: $trimmed',
    );
  }

  if (!hadBrackets && _isStrictIpv4LanOrLoopback(candidate)) {
    return LanHostValidationResult.ok(host: candidate, wsHost: candidate);
  }

  if (_isAllowedIpv6LanOrLoopback(candidate)) {
    return LanHostValidationResult.ok(host: candidate, wsHost: '[$candidate]');
  }

  return LanHostValidationResult.rejected(
    'Target agent host "$trimmed" is outside permitted LAN/loopback ranges',
  );
}

/// Returns `true` if [rawIp] is an allowed LAN or loopback Host Agent address.
bool isAllowedAgentTargetIp(String rawIp) => validateLanAgentHost(rawIp).ok;

bool _isLoopbackAddress(InternetAddress addr) {
  if (addr.isLoopback) return true;
  final Uint8List raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
    return raw[0] == 127;
  }
  if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
    bool v4Mapped = true;
    for (int i = 0; i < 10; i++) {
      if (raw[i] != 0) {
        v4Mapped = false;
        break;
      }
    }
    if (v4Mapped && raw[10] == 0xFF && raw[11] == 0xFF) {
      return raw[12] == 127;
    }
  }
  return false;
}

/// Validates an external HTTP(S) URL with SSRF protection & DNS resolution checks.
Future<UrlValidationResult> validateExternalHttpUrl(
  String rawUrl, {
  bool requireHttps = false,
  bool allowLoopback = false,
  Future<List<InternetAddress>> Function(String host)? dnsLookup,
}) async {
  final UrlValidationResult pre = validateExternalHttpUrlSyntax(
    rawUrl,
    requireHttps: requireHttps,
    allowLoopback: allowLoopback,
  );
  if (!pre.valid || pre.uri == null) return pre;

  final Uri uri = pre.uri!;
  String host = uri.host.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  final int pct = host.indexOf('%');
  if (pct >= 0) host = host.substring(0, pct);

  if (InternetAddress.tryParse(host) != null || host == 'localhost') {
    return pre;
  }

  final Future<List<InternetAddress>> Function(String host) lookup =
      dnsLookup ?? InternetAddress.lookup;
  try {
    final List<InternetAddress> records = await lookup(host);
    if (records.isEmpty) {
      return const UrlValidationResult.rejected(
        'Hostname could not be resolved',
      );
    }
    for (final InternetAddress rec in records) {
      if (_isPrivateOrSpecialAddress(rec)) {
        if (!(allowLoopback && _isLoopbackAddress(rec))) {
          return UrlValidationResult.rejected(
            'Resolved address (${rec.address}) falls inside a restricted private/reserved CIDR range (SSRF protection)',
          );
        }
      }
    }
  } catch (_) {
    return const UrlValidationResult.rejected(
      'DNS lookup failed for target hostname',
    );
  }

  return UrlValidationResult.ok(uri);
}

/// Synchronous URL/IP/metadata SSRF validator (without DNS resolution).
UrlValidationResult validateExternalHttpUrlSyntax(
  String rawUrl, {
  bool requireHttps = false,
  bool allowLoopback = false,
}) {
  final Uri? uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || !uri.hasScheme || uri.host.trim().isEmpty) {
    return const UrlValidationResult.rejected('Malformed URL');
  }
  if (uri.userInfo.isNotEmpty) {
    return const UrlValidationResult.rejected(
      'Embedded credentials in URL are not permitted',
    );
  }
  final String scheme = uri.scheme.toLowerCase();
  if (requireHttps) {
    if (scheme != 'https') {
      return const UrlValidationResult.rejected('URL must use https://');
    }
  } else if (scheme != 'http' && scheme != 'https') {
    return const UrlValidationResult.rejected(
      'URL must use http:// or https://',
    );
  }

  String host = uri.host.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  final int pct = host.indexOf('%');
  if (pct >= 0) host = host.substring(0, pct);

  if (host == '169.254.169.254' ||
      host.startsWith('169.254.') ||
      host == '100.100.100.200' ||
      host == 'fd00:ec2::254' ||
      host == 'metadata.google.internal' ||
      host.endsWith('.internal')) {
    return const UrlValidationResult.rejected(
      'Cloud metadata and link-local hosts are forbidden (SSRF protection)',
    );
  }

  if (host == 'localhost') {
    if (!allowLoopback) {
      return const UrlValidationResult.rejected(
        'Localhost endpoints are restricted to local providers',
      );
    }
    return UrlValidationResult.ok(uri);
  }

  final InternetAddress? parsedAddr = InternetAddress.tryParse(host);
  if (parsedAddr != null) {
    if (_isPrivateOrSpecialAddress(parsedAddr)) {
      if (!(allowLoopback && _isLoopbackAddress(parsedAddr))) {
        return const UrlValidationResult.rejected(
          'Private, loopback, and reserved IP endpoints are forbidden (SSRF protection)',
        );
      }
    }
  }

  return UrlValidationResult.ok(uri);
}

/// General network validation, MAC/IPv4/port/URI helpers.
abstract final class NetworkValidators {
  static final RegExp _ipv4Re = RegExp(
    r'^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$',
  );
  static final RegExp _hostnameRe = RegExp(
    r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$',
  );
  static final RegExp _hexOnlyRe = RegExp(r'[^0-9A-Fa-f]');
  static final RegExp _ctrlCharRe = RegExp(r'[\x00-\x1F\x7F]');

  static String sanitizeLabel(String raw, {int maxLength = 48}) {
    final String cleaned = raw.replaceAll(_ctrlCharRe, '').trim();
    if (cleaned.length <= maxLength) return cleaned;
    return cleaned.substring(0, maxLength);
  }

  static bool isValidIpOrHost(String raw) {
    final String value = raw.trim();
    if (value.isEmpty || value.length > 253) return false;
    if (_ipv4Re.hasMatch(value)) return true;
    return _hostnameRe.hasMatch(value);
  }

  static bool isValidIpv4(String raw) => _ipv4Re.hasMatch(raw.trim());

  static bool isValidPort(int? port) =>
      port != null && port >= 1 && port <= 65535;

  /// Normalizes a MAC address into `AA:BB:CC:DD:EE:FF`, or returns `null`.
  static String? normalizeMac(String raw) {
    final String hex = raw.replaceAll(_hexOnlyRe, '').toUpperCase();
    if (hex.length != 12) return null;
    if (hex == '000000000000' || hex == 'FFFFFFFFFFFF') return null;
    final List<String> parts = <String>[];
    for (int i = 0; i < 12; i += 2) {
      parts.add(hex.substring(i, i + 2));
    }
    return parts.join(':');
  }

  /// Parses a MAC address into 6 raw bytes, or returns `null` if invalid/null/broadcast.
  static Uint8List? parseMacBytes(String raw) {
    final String hex = raw.replaceAll(_hexOnlyRe, '').toUpperCase();
    if (hex.length != 12 || hex == '000000000000' || hex == 'FFFFFFFFFFFF') {
      return null;
    }
    final Uint8List bytes = Uint8List(6);
    for (int i = 0; i < 6; i++) {
      bytes[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return bytes;
  }

  /// Computes a `/24` directed broadcast address when [ip] is IPv4, else `255.255.255.255`.
  static String deriveBroadcastIp(String ip) {
    final String clean = ip.trim();
    if (!isValidIpv4(clean)) return '255.255.255.255';
    final List<String> parts = clean.split('.');
    return '${parts[0]}.${parts[1]}.${parts[2]}.255';
  }

  /// Builds a validated `ws://` or `wss://` URI.
  static Uri buildWebSocketUri(String host, int port, {bool useTls = false}) {
    final String cleanHost = host.trim();
    if (!isValidIpOrHost(cleanHost)) {
      throw ArgumentError('Invalid host address: $cleanHost');
    }
    if (!isValidPort(port)) {
      throw ArgumentError('Invalid port: $port');
    }
    return Uri(scheme: useTls ? 'wss' : 'ws', host: cleanHost, port: port);
  }
}
