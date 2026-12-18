import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;

/// Pure-Dart RFC 8032 Ed25519 signature verifier (public-key only, using SHA-512).
abstract final class Ed25519Verifier {
  static final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _l = (BigInt.one << 252) +
      BigInt.parse('27742317777372353535851937790883648493');
  static final BigInt _d = _mod(
    BigInt.from(-121665) * BigInt.from(121666).modInverse(_p),
    _p,
  );
  static final BigInt _sqrtM1 =
      BigInt.from(2).modPow((_p - BigInt.one) >> 2, _p);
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
    final BigInt r = v % m;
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
    final Uint8List copy = Uint8List.fromList(compressed);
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

  static _ExtPoint _neg(_ExtPoint p) {
    return _ExtPoint(
      p.x == BigInt.zero ? BigInt.zero : _p - p.x,
      p.y,
      p.z,
      p.t == BigInt.zero ? BigInt.zero : _p - p.t,
    );
  }

  static Uint8List _encodeLittleEndian32(BigInt v) {
    final Uint8List out = Uint8List(32);
    BigInt rem = v;
    for (int i = 0; i < 32 && rem > BigInt.zero; i++) {
      out[i] = (rem & BigInt.from(0xFF)).toInt();
      rem >>= 8;
    }
    return out;
  }

  /// Evaluates `[s]B + [k]A` simultaneously using Shamir's trick.
  static _ExtPoint _doubleScalarMult(
    Uint8List sBytes,
    _ExtPoint b,
    Uint8List kBytes,
    _ExtPoint a,
  ) {
    final _ExtPoint bPlusA = _add(b, a);
    _ExtPoint acc = _ExtPoint.identity;
    bool hasValue = false;

    for (int bit = 255; bit >= 0; bit--) {
      final int byteIdx = bit >> 3;
      final int bitShift = bit & 7;
      final int mask =
          (((sBytes[byteIdx] >> bitShift) & 1) << 1) |
              ((kBytes[byteIdx] >> bitShift) & 1);
      if (hasValue) {
        acc = _double(acc);
        if (mask == 1) {
          acc = _add(acc, a);
        } else if (mask == 2) {
          acc = _add(acc, b);
        } else if (mask == 3) {
          acc = _add(acc, bPlusA);
        }
      } else if (mask != 0) {
        hasValue = true;
        acc = mask == 1 ? a : (mask == 2 ? b : bPlusA);
      }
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

    final Uint8List digestInput = Uint8List(64 + message.length);
    digestInput.setRange(0, 32, rBytes);
    digestInput.setRange(32, 64, publicKey);
    digestInput.setRange(64, digestInput.length, message);
    final List<int> digest = crypto_pkg.sha512.convert(digestInput).bytes;
    final BigInt k = _mod(_decodeLittleEndian(digest), _l);
    final Uint8List kBytes = _encodeLittleEndian32(k);

    // Cofactor-cleared RFC 8032 check: [8]([S]B - [k]A) == [8]R
    final _ExtPoint diff = _doubleScalarMult(
      sBytes,
      _basePoint,
      kBytes,
      _neg(aPoint),
    );
    final _ExtPoint lhs = _double(_double(_double(diff)));
    final _ExtPoint rhs = _double(_double(_double(rPoint)));
    return _pointsEqual(lhs, rhs);
  }

  /// Verifies a base64-encoded Ed25519 signature & public key over [message].
  static bool verifyBase64({
    required String publicKeyB64,
    required Uint8List message,
    required String signatureB64,
  }) {
    try {
      final Uint8List pk = base64Decode(publicKeyB64.trim());
      final Uint8List sig = base64Decode(signatureB64.trim());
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

/// Verifies an Ed25519 [sigB64] signature over [canonicalManifestBytes]
/// using the 32-byte raw Ed25519 public key [pubkeyB64].
bool verifyManifestSignature(
  Uint8List canonicalManifestBytes,
  String sigB64,
  String pubkeyB64,
) {
  if (sigB64.trim().isEmpty || pubkeyB64.trim().isEmpty) return false;
  return Ed25519Verifier.verifyBase64(
    publicKeyB64: pubkeyB64,
    message: canonicalManifestBytes,
    signatureB64: sigB64,
  );
}
