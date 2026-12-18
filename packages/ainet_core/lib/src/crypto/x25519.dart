import 'dart:math';
import 'dart:typed_data';

import 'memory_zeroize.dart';

/// Constant-time RFC 7748 Curve25519 (X25519) ECDH engine.
///
/// Uses a 16-limb signed 64-bit integer field representation (`Int64List(16)`)
/// with branchless constant-time conditional swap (`_cswap`) and fixed
/// addition-chain field inversion (`_inv25519` for $p - 2 = 2^{255} - 21$).
///
/// Contains ZERO secret-dependent branches and ZERO `BigInt.modPow` calls.
abstract final class X25519 {
  /// Clamps a 32-byte X25519 private scalar per RFC 7748 Section 5.
  static Uint8List clampScalar(Uint8List k) {
    if (k.length != 32) {
      throw ArgumentError.value(
        k.length,
        'k',
        'X25519 scalar must be exactly 32 bytes',
      );
    }
    final Uint8List out = Uint8List.fromList(k);
    out[0] &= 248;
    out[31] &= 127;
    out[31] |= 64;
    return out;
  }

  /// Generates a cryptographically random 32-byte X25519 private key.
  static Uint8List generatePrivateKey([Random? random]) {
    final Random rnd = random ?? Random.secure();
    final Uint8List priv = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      priv[i] = rnd.nextInt(256);
    }
    return priv;
  }

  /// Computes the 32-byte X25519 public key from a 32-byte [privateKey].
  static Uint8List publicFromPrivate(Uint8List privateKey) {
    final Uint8List basePoint = Uint8List(32);
    basePoint[0] = 9;
    return scalarMult(privateKey, basePoint);
  }

  /// Generates an ephemeral `(privateKey, publicKey)` X25519 keypair.
  static ({Uint8List privateKey, Uint8List publicKey}) generateKeyPair([
    Random? random,
  ]) {
    final Uint8List priv = generatePrivateKey(random);
    final Uint8List pub = publicFromPrivate(priv);
    return (privateKey: priv, publicKey: pub);
  }

  /// Evaluates `X25519(k, u)` in constant time using the Montgomery ladder.
  static Uint8List scalarMult(Uint8List kBytes, Uint8List uBytes) {
    if (kBytes.length != 32) {
      throw ArgumentError.value(
        kBytes.length,
        'kBytes',
        'X25519 scalar must be 32 bytes',
      );
    }
    if (uBytes.length != 32) {
      throw ArgumentError.value(
        uBytes.length,
        'uBytes',
        'X25519 u-coordinate must be 32 bytes',
      );
    }

    final Uint8List z = clampScalar(kBytes);
    final Int64List x = Int64List(16);
    final Int64List a = Int64List(16);
    final Int64List b = Int64List(16);
    final Int64List c = Int64List(16);
    final Int64List d = Int64List(16);
    final Int64List e = Int64List(16);
    final Int64List f = Int64List(16);
    final Int64List scratch = Int64List(31);

    try {
      _unpack25519(x, uBytes);
      a[0] = 1;
      for (int i = 0; i < 16; i++) {
        b[i] = x[i];
      }
      d[0] = 1;

      for (int i = 254; i >= 0; i--) {
        final int r = (z[i >>> 3] >>> (i & 7)) & 1;
        _cswap(a, b, r);
        _cswap(c, d, r);

        _add(e, a, c);
        _sub(a, a, c);
        _add(c, b, d);
        _sub(b, b, d);
        _sq(d, e, scratch);
        _sq(f, a, scratch);
        _mul(a, c, a, scratch);
        _mul(c, b, e, scratch);
        _add(e, a, c);
        _sub(a, a, c);
        _sq(b, a, scratch);
        _sub(c, d, f);
        _mulA24(a, c);
        _add(a, a, d);
        _mul(c, c, a, scratch);
        _mul(a, d, f, scratch);
        _mul(d, b, x, scratch);
        _sq(b, e, scratch);

        _cswap(a, b, r);
        _cswap(c, d, r);
      }

      _inv25519(c, c, scratch);
      _mul(a, a, c, scratch);

      final Uint8List out = Uint8List(32);
      _pack25519(out, a);
      return out;
    } finally {
      zeroBytes(z);
      zeroInt64Limbs(x);
      zeroInt64Limbs(a);
      zeroInt64Limbs(b);
      zeroInt64Limbs(c);
      zeroInt64Limbs(d);
      zeroInt64Limbs(e);
      zeroInt64Limbs(f);
      zeroInt64Limbs(scratch);
    }
  }

  /// Returns `true` if [sharedSecret] is all zeros (RFC 7748 low-order point).
  static bool isAllZero(Uint8List sharedSecret) {
    int acc = 0;
    for (int i = 0; i < sharedSecret.length; i++) {
      acc |= sharedSecret[i];
    }
    return acc == 0;
  }

  /// Constant-time conditional swap of 16-limb elements [p] and [q] when [bit] == 1.
  static void _cswap(Int64List p, Int64List q, int bit) {
    final int mask = ~(bit - 1);
    for (int i = 0; i < 16; i++) {
      final int t = mask & (p[i] ^ q[i]);
      p[i] ^= t;
      q[i] ^= t;
    }
  }

  static void _add(Int64List o, Int64List a, Int64List b) {
    for (int i = 0; i < 16; i++) {
      o[i] = a[i] + b[i];
    }
  }

  static void _sub(Int64List o, Int64List a, Int64List b) {
    for (int i = 0; i < 16; i++) {
      o[i] = a[i] - b[i];
    }
  }

  static void _car25519(Int64List o) {
    for (int i = 0; i < 15; i++) {
      o[i] += 65536;
      final int c = o[i] >> 16;
      o[i + 1] += c - 1;
      o[i] -= c << 16;
    }
    o[15] += 65536;
    final int c15 = o[15] >> 16;
    o[0] += 38 * (c15 - 1);
    o[15] -= c15 << 16;
  }

  static void _mul(Int64List o, Int64List a, Int64List b, Int64List t) {
    for (int i = 0; i < 31; i++) {
      t[i] = 0;
    }
    for (int i = 0; i < 16; i++) {
      final int ai = a[i];
      for (int j = 0; j < 16; j++) {
        t[i + j] += ai * b[j];
      }
    }
    for (int i = 0; i < 15; i++) {
      t[i] += 38 * t[i + 16];
    }
    for (int i = 0; i < 16; i++) {
      o[i] = t[i];
    }
    _car25519(o);
    _car25519(o);
  }

  static void _mulA24(Int64List o, Int64List a) {
    for (int i = 0; i < 16; i++) {
      o[i] = a[i] * 121665;
    }
    _car25519(o);
    _car25519(o);
  }

  static void _sq(Int64List o, Int64List a, Int64List t) {
    for (int i = 0; i < 31; i++) {
      t[i] = 0;
    }
    for (int i = 0; i < 16; i++) {
      final int ai = a[i];
      t[i + i] += ai * ai;
      final int twoAi = ai << 1;
      for (int j = i + 1; j < 16; j++) {
        t[i + j] += twoAi * a[j];
      }
    }
    for (int i = 0; i < 15; i++) {
      t[i] += 38 * t[i + 16];
    }
    for (int i = 0; i < 16; i++) {
      o[i] = t[i];
    }
    _car25519(o);
    _car25519(o);
  }

  /// Constant-time modular inversion $o = i^{p - 2} \pmod p$ where $p = 2^{255}-19$
  /// via the standard 11-multiplication RFC 7748 addition chain.
  static void _inv25519(Int64List o, Int64List i, Int64List mulScratch) {
    final Int64List z2 = Int64List(16);
    final Int64List z9 = Int64List(16);
    final Int64List z11 = Int64List(16);
    final Int64List t0 = Int64List(16);
    final Int64List t1 = Int64List(16);
    final Int64List t2 = Int64List(16);
    final Int64List t3 = Int64List(16);
    try {
      // 2, 4, 8, 9, 11
      _sq(z2, i, mulScratch);
      _sq(t1, z2, mulScratch);
      _sq(t0, t1, mulScratch);
      _mul(z9, t0, i, mulScratch);
      _mul(z11, z9, z2, mulScratch);

      // 2^5 - 1
      _sq(t0, z11, mulScratch);
      _mul(t0, t0, z9, mulScratch);

      // 2^10 - 1
      _sq(t1, t0, mulScratch);
      for (int s = 1; s < 5; s++) {
        _sq(t1, t1, mulScratch);
      }
      _mul(t1, t1, t0, mulScratch);

      // 2^20 - 1
      _sq(t2, t1, mulScratch);
      for (int s = 1; s < 10; s++) {
        _sq(t2, t2, mulScratch);
      }
      _mul(t2, t2, t1, mulScratch);

      // 2^40 - 1
      _sq(t3, t2, mulScratch);
      for (int s = 1; s < 20; s++) {
        _sq(t3, t3, mulScratch);
      }
      _mul(t3, t3, t2, mulScratch);

      // 2^50 - 1
      for (int s = 0; s < 10; s++) {
        _sq(t3, t3, mulScratch);
      }
      _mul(t1, t3, t1, mulScratch);

      // 2^100 - 1
      _sq(t2, t1, mulScratch);
      for (int s = 1; s < 50; s++) {
        _sq(t2, t2, mulScratch);
      }
      _mul(t2, t2, t1, mulScratch);

      // 2^200 - 1
      _sq(t3, t2, mulScratch);
      for (int s = 1; s < 100; s++) {
        _sq(t3, t3, mulScratch);
      }
      _mul(t3, t3, t2, mulScratch);

      // 2^250 - 1
      for (int s = 0; s < 50; s++) {
        _sq(t3, t3, mulScratch);
      }
      _mul(t1, t3, t1, mulScratch);

      // 2^255 - 21
      for (int s = 0; s < 5; s++) {
        _sq(t1, t1, mulScratch);
      }
      _mul(o, t1, z11, mulScratch);
    } finally {
      zeroInt64Limbs(z2);
      zeroInt64Limbs(z9);
      zeroInt64Limbs(z11);
      zeroInt64Limbs(t0);
      zeroInt64Limbs(t1);
      zeroInt64Limbs(t2);
      zeroInt64Limbs(t3);
    }
  }

  static void _unpack25519(Int64List o, Uint8List n) {
    for (int i = 0; i < 16; i++) {
      o[i] = n[2 * i] | (n[2 * i + 1] << 8);
    }
    // RFC 7748 Section 5: mask the most significant bit (bit 255).
    o[15] &= 0x7fff;
  }

  static void _pack25519(Uint8List o, Int64List n) {
    final Int64List m = Int64List(16);
    final Int64List t = Int64List(16);
    for (int i = 0; i < 16; i++) {
      t[i] = n[i];
    }
    _car25519(t);
    _car25519(t);
    _car25519(t);
    for (int j = 0; j < 2; j++) {
      m[0] = t[0] - 0xffed;
      for (int i = 1; i < 15; i++) {
        m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1);
        m[i - 1] &= 0xffff;
      }
      m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1);
      final int b = (m[15] >> 16) & 1;
      m[14] &= 0xffff;
      _cswap(t, m, 1 - b);
    }
    for (int i = 0; i < 16; i++) {
      o[2 * i] = t[i] & 0xff;
      o[2 * i + 1] = (t[i] >> 8) & 0xff;
    }
    zeroInt64Limbs(m);
    zeroInt64Limbs(t);
  }
}
