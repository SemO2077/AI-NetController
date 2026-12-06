import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;

/// Pure-Dart RFC 8032 Ed25519 key generation, PKCS#8 PEM codec, and signing.
///
/// Mirrors the exact curve constants used by `ainet_core`'s `Ed25519Verifier`
/// and emits PKCS#8 PEM keys byte-compatible with Python `cryptography`.
abstract final class Ed25519Signer {
  static final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _l = (BigInt.one << 252) +
      BigInt.parse('27742317777372353535851937790883648493');
  static final BigInt _d = _mod(
    BigInt.from(-121665) * BigInt.from(121666).modInverse(_p),
    _p,
  );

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

  /// ASN.1 DER PKCS#8 header for Ed25519 private keys (OID 1.3.101.112).
  static const List<int> _pkcs8Prefix = <int>[
    0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06,
    0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20,
  ];

  /// Generates a cryptographically random 32-byte Ed25519 seed.
  static Uint8List generateSeed() {
    final Random rng = Random.secure();
    final Uint8List seed = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      seed[i] = rng.nextInt(256);
    }
    return seed;
  }

  /// Derives the 32-byte compressed Ed25519 public key from a 32-byte [seed].
  static Uint8List publicKeyFromSeed(Uint8List seed) {
    if (seed.length != 32) {
      throw ArgumentError('Ed25519 seed must be 32 bytes (got ${seed.length})');
    }
    final List<int> h = crypto_pkg.sha512.convert(seed).bytes;
    final BigInt a = _clampScalar(h.sublist(0, 32));
    final _ExtPoint pubPoint = _scalarMult(_basePoint, a);
    return _encodePoint(pubPoint);
  }

  /// Signs [message] deterministically per RFC 8032 using a 32-byte [seed].
  static Uint8List sign({
    required Uint8List seed,
    required Uint8List message,
  }) {
    if (seed.length != 32) {
      throw ArgumentError('Ed25519 seed must be 32 bytes (got ${seed.length})');
    }
    final List<int> h = crypto_pkg.sha512.convert(seed).bytes;
    final BigInt a = _clampScalar(h.sublist(0, 32));
    final List<int> prefix = h.sublist(32, 64);

    final Uint8List pubBytes = _encodePoint(_scalarMult(_basePoint, a));

    final Uint8List rInput = Uint8List(prefix.length + message.length);
    rInput.setRange(0, prefix.length, prefix);
    rInput.setRange(prefix.length, rInput.length, message);
    final List<int> rDigest = crypto_pkg.sha512.convert(rInput).bytes;
    final BigInt r = _mod(_decodeLittleEndian(rDigest), _l);

    final Uint8List rEncoded = _encodePoint(_scalarMult(_basePoint, r));

    final Uint8List kInput = Uint8List(32 + 32 + message.length);
    kInput.setRange(0, 32, rEncoded);
    kInput.setRange(32, 64, pubBytes);
    kInput.setRange(64, kInput.length, message);
    final List<int> kDigest = crypto_pkg.sha512.convert(kInput).bytes;
    final BigInt k = _mod(_decodeLittleEndian(kDigest), _l);

    final BigInt s = _mod(r + k * a, _l);
    final Uint8List sEncoded = _encodeLittleEndian(s, 32);

    final Uint8List signature = Uint8List(64);
    signature.setRange(0, 32, rEncoded);
    signature.setRange(32, 64, sEncoded);
    return signature;
  }

  /// Signs [message] and returns standard base64 string.
  static String signBase64({
    required Uint8List seed,
    required Uint8List message,
  }) => base64Encode(sign(seed: seed, message: message));

  /// Encodes a 32-byte Ed25519 [seed] as PKCS#8 PEM (`-----BEGIN PRIVATE KEY-----`).
  static String encodePkcs8Pem(Uint8List seed) {
    if (seed.length != 32) {
      throw ArgumentError('Ed25519 seed must be 32 bytes');
    }
    final Uint8List der = Uint8List(_pkcs8Prefix.length + 32);
    der.setRange(0, _pkcs8Prefix.length, _pkcs8Prefix);
    der.setRange(_pkcs8Prefix.length, der.length, seed);
    final String b64 = base64Encode(der);
    final StringBuffer pem = StringBuffer('-----BEGIN PRIVATE KEY-----\n');
    for (int i = 0; i < b64.length; i += 64) {
      final int end = (i + 64 < b64.length) ? i + 64 : b64.length;
      pem.writeln(b64.substring(i, end));
    }
    pem.write('-----END PRIVATE KEY-----\n');
    return pem.toString();
  }

  /// Parses an Ed25519 private key from PKCS#8 PEM, raw 32-byte seed, or 64-byte keypair.
  static Uint8List parsePrivateKeyBytes(Uint8List raw) {
    final String asText = utf8.decode(raw, allowMalformed: true).trim();
    if (asText.startsWith('-----BEGIN')) {
      final String? body = _extractPemBody(asText, 'PRIVATE KEY');
      if (body == null) {
        throw const FormatException('PEM key is not a PKCS#8 PRIVATE KEY');
      }
      final Uint8List der = base64Decode(body);
      return _extractSeedFromPkcs8Der(der);
    }
    if (raw.length == 32) {
      return Uint8List.fromList(raw);
    }
    if (raw.length == 64) {
      return Uint8List.fromList(raw.sublist(0, 32));
    }
    throw FormatException(
      'Unsupported Ed25519 private key format (length=${raw.length})',
    );
  }

  static String? _extractPemBody(String pemText, String label) {
    final String begin = '-----BEGIN $label-----';
    final String end = '-----END $label-----';
    final int s = pemText.indexOf(begin);
    final int e = pemText.indexOf(end);
    if (s < 0 || e < 0 || e <= s) return null;
    final String inner = pemText.substring(s + begin.length, e);
    return inner.replaceAll(RegExp(r'\s+'), '');
  }

  static Uint8List _extractSeedFromPkcs8Der(Uint8List der) {
    if (der.length == _pkcs8Prefix.length + 32) {
      bool matches = true;
      for (int i = 0; i < _pkcs8Prefix.length; i++) {
        if (der[i] != _pkcs8Prefix[i]) {
          matches = false;
          break;
        }
      }
      if (matches) {
        return Uint8List.fromList(der.sublist(_pkcs8Prefix.length));
      }
    }
    throw const FormatException('PEM key is not an Ed25519 private key');
  }

  static BigInt _mod(BigInt v, BigInt m) {
    final BigInt r = v % m;
    return r.isNegative ? r + m : r;
  }

  static BigInt _clampScalar(List<int> bytes) {
    final Uint8List clamped = Uint8List.fromList(bytes);
    clamped[0] &= 248;
    clamped[31] &= 127;
    clamped[31] |= 64;
    return _decodeLittleEndian(clamped);
  }

  static BigInt _decodeLittleEndian(List<int> bytes) {
    BigInt acc = BigInt.zero;
    for (int i = bytes.length - 1; i >= 0; i--) {
      acc = (acc << 8) | BigInt.from(bytes[i] & 0xFF);
    }
    return acc;
  }

  static Uint8List _encodeLittleEndian(BigInt value, int length) {
    final Uint8List out = Uint8List(length);
    BigInt v = value;
    for (int i = 0; i < length; i++) {
      out[i] = (v & BigInt.from(0xFF)).toInt();
      v >>= 8;
    }
    return out;
  }

  static Uint8List _encodePoint(_ExtPoint pt) {
    final BigInt zInv = pt.z.modInverse(_p);
    final BigInt x = _mod(pt.x * zInv, _p);
    final BigInt y = _mod(pt.y * zInv, _p);
    final Uint8List out = _encodeLittleEndian(y, 32);
    if (x.isOdd) {
      out[31] |= 0x80;
    }
    return out;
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
