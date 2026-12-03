import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as crypto_pkg;

/// Zero-Trust Hardened Cryptographic Engine (Mobile / Flutter Client)
/// ============================================================================
/// RFC 7748 (Curve25519 / X25519 Ephemeral ECDH Key Exchange)
/// RFC 5869 (HKDF-SHA256 Key Derivation for Twin Directional Session Keys)
/// RFC 8439 (ChaCha20-Poly1305 AEAD Authenticated Encryption with Associated Data)
/// RFC 6479 (128-bit Sliding Window Anti-Replay Engine)
/// Constant-Time Byte Verification & Secure Memory Zeroization
/// ============================================================================

const String kProtocolMagic = "CST_ECDH_V2";
const List<int> kMagicBytes = [0x43, 0x53, 0x54, 0x5F, 0x45, 0x43, 0x44, 0x48, 0x5F, 0x56, 0x32];
const String kCtxClientTx = "cst-client-tx";
const String kCtxHostTx = "cst-host-tx";
const int kKeySize = 32;
const int kNonceSize = 12;
const int kTagSize = 16;
const int kSaltSize = 16;
const int kWindowSize = 128;

/// Secure in-place buffer zeroization helper (safe against unmodifiable views)
void zeroize(Uint8List buffer) {
  try {
    for (int i = 0; i < buffer.length; i++) {
      buffer[i] = 0;
    }
  } on UnsupportedError {
    // UnmodifiableUint8ListView cannot be mutated in place
  }
}

/// Constant-Time Byte Array Equality Checker (Mitigates timing side-channels)
bool constantTimeEquals(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  int result = 0;
  for (int i = 0; i < a.length; i++) {
    result |= a[i] ^ b[i];
  }
  return result == 0;
}

/// RFC 6479 Sliding-Window Anti-Replay Engine (zero-allocation bitset fast path up to 1024)
class SlidingWindowReplayGuard {
  final int windowSize;
  int _maxSeq = 0;
  // Zero-allocation 32-bit word bitset used for all windowSize <= 1024 (including default 128).
  late final Uint32List _words;
  late final int _topWordIndex;
  late final int _topWordMask;
  // Fallback BigInt bitset only when a caller requests windowSize > 1024.
  BigInt _bitmap = BigInt.zero;
  late final BigInt _bigWindowMask;
  bool _initialized = false;

  SlidingWindowReplayGuard({this.windowSize = kWindowSize}) {
    if (windowSize <= 0) {
      throw ArgumentError.value(windowSize, 'windowSize', 'must be > 0');
    }
    if (windowSize <= 1024) {
      final int wordCount = (windowSize + 31) >> 5;
      _words = Uint32List(wordCount);
      _topWordIndex = wordCount - 1;
      final int rem = windowSize & 31;
      _topWordMask = rem == 0 ? 0xFFFFFFFF : ((1 << rem) - 1);
      _bigWindowMask = BigInt.zero;
    } else {
      _words = Uint32List(0);
      _topWordIndex = 0;
      _topWordMask = 0xFFFFFFFF;
      _bigWindowMask = (BigInt.one << windowSize) - BigInt.one;
    }
  }

  /// Non-mutating check to ensure replay state is not polluted before AEAD tag verification.
  bool canAccept(int seq) {
    if (seq <= 0) return false;
    if (!_initialized) return true;
    final int diff = seq - _maxSeq;
    if (diff > 0) return true;
    final int absDiff = -diff;
    if (absDiff >= windowSize) return false;
    if (windowSize <= 1024) {
      return (_words[absDiff >> 5] & (1 << (absDiff & 31))) == 0;
    }
    final BigInt bitMask = BigInt.one << absDiff;
    return (_bitmap & bitMask) == BigInt.zero;
  }

  bool validateAndUpdate(int seq) {
    if (seq <= 0) return false;
    if (!_initialized) {
      _maxSeq = seq;
      if (windowSize <= 1024) {
        _words[0] = 1;
        for (int i = 1; i < _words.length; i++) {
          _words[i] = 0;
        }
      } else {
        _bitmap = BigInt.one;
      }
      _initialized = true;
      return true;
    }

    final int diff = seq - _maxSeq;
    if (windowSize <= 1024) {
      if (diff > 0) {
        if (diff >= windowSize) {
          _words[0] = 1;
          for (int i = 1; i < _words.length; i++) {
            _words[i] = 0;
          }
        } else {
          final int wordShift = diff >> 5;
          final int bitShift = diff & 31;
          for (int i = _topWordIndex; i >= 0; i--) {
            final int src = i - wordShift;
            int v = src >= 0 ? _words[src] : 0;
            if (bitShift != 0) {
              v = (v << bitShift) & 0xFFFFFFFF;
              if (src - 1 >= 0) {
                v |= (_words[src - 1] >>> (32 - bitShift));
              }
            }
            _words[i] = v;
          }
          _words[0] |= 1;
          _words[_topWordIndex] &= _topWordMask;
        }
        _maxSeq = seq;
        return true;
      } else {
        final int absDiff = -diff;
        if (absDiff >= windowSize) {
          return false; // Packet fallen outside sliding window
        }
        final int wordIdx = absDiff >> 5;
        final int bitMask = 1 << (absDiff & 31);
        if ((_words[wordIdx] & bitMask) != 0) {
          return false; // Duplicate packet detected
        }
        _words[wordIdx] |= bitMask;
        return true;
      }
    }

    if (diff > 0) {
      if (diff < windowSize) {
        _bitmap = ((_bitmap << diff) | BigInt.one) & _bigWindowMask;
      } else {
        _bitmap = BigInt.one;
      }
      _maxSeq = seq;
      return true;
    } else {
      final int absDiff = -diff;
      if (absDiff >= windowSize) {
        return false; // Packet fallen outside sliding window
      }
      final BigInt bitMask = BigInt.one << absDiff;
      if ((_bitmap & bitMask) != BigInt.zero) {
        return false; // Duplicate packet detected
      }
      _bitmap = _bitmap | bitMask;
      return true;
    }
  }
}

/// Pure Dart RFC 7748 Curve25519 Engine
class X25519 {
  static final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _a24 = BigInt.from(121665);

  static Uint8List clampScalar(Uint8List k) {
    if (k.length != 32) {
      throw ArgumentError.value(k.length, 'k', 'X25519 scalar must be 32 bytes');
    }
    final Uint8List res = Uint8List.fromList(k);
    res[0] &= 248;
    res[31] &= 127;
    res[31] |= 64;
    return res;
  }

  static Uint8List generatePrivateKey() {
    final Random rnd = Random.secure();
    final Uint8List priv = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      priv[i] = rnd.nextInt(256);
    }
    return priv;
  }

  static BigInt _bytesToBigInt(Uint8List bytes) {
    BigInt result = BigInt.zero;
    for (int i = bytes.length - 1; i >= 0; i--) {
      result = (result << 8) | BigInt.from(bytes[i]);
    }
    return result;
  }

  static Uint8List _bigIntToBytes(BigInt value, int length) {
    final Uint8List result = Uint8List(length);
    BigInt temp = value;
    for (int i = 0; i < length; i++) {
      result[i] = (temp & BigInt.from(0xFF)).toInt();
      temp = temp >> 8;
    }
    return result;
  }

  static BigInt _modInverse(BigInt a, BigInt m) {
    return a.modPow(m - BigInt.two, m);
  }

  static Uint8List scalarMult(Uint8List kBytes, Uint8List uBytes) {
    if (uBytes.length != 32) {
      throw ArgumentError.value(uBytes.length, 'uBytes', 'X25519 u-coordinate must be 32 bytes');
    }
    final Uint8List clamped = clampScalar(kBytes);
    final BigInt k = _bytesToBigInt(clamped);
    // RFC 7748 Section 5: mask bit 255 of u-coordinate and reduce mod p
    final BigInt mask255 = (BigInt.one << 255) - BigInt.one;
    final BigInt u = (_bytesToBigInt(uBytes) & mask255) % _p;

    BigInt x1 = u;
    BigInt x2 = BigInt.one;
    BigInt z2 = BigInt.zero;
    BigInt x3 = u;
    BigInt z3 = BigInt.one;
    int swap = 0;

    for (int t = 254; t >= 0; t--) {
      final int kt = (k >> t & BigInt.one).toInt();
      swap ^= kt;
      if (swap != 0) {
        final BigInt tx = x2; x2 = x3; x3 = tx;
        final BigInt tz = z2; z2 = z3; z3 = tz;
      }
      swap = kt;

      final BigInt a = (x2 + z2) % _p;
      final BigInt aa = (a * a) % _p;
      final BigInt b = (x2 - z2) % _p;
      final BigInt bb = (b * b) % _p;
      final BigInt e = (aa - bb) % _p;
      final BigInt c = (x3 + z3) % _p;
      final BigInt d = (x3 - z3) % _p;
      final BigInt da = (d * a) % _p;
      final BigInt cb = (c * b) % _p;
      x3 = ((da + cb) * (da + cb)) % _p;
      z3 = (x1 * ((da - cb) * (da - cb))) % _p;
      x2 = (aa * bb) % _p;
      z2 = (e * (aa + _a24 * e)) % _p;
    }

    if (swap != 0) {
      final BigInt tx = x2; x2 = x3; x3 = tx;
      final BigInt tz = z2; z2 = z3; z3 = tz;
    }

    final BigInt result = (x2 * _modInverse(z2, _p)) % _p;
    zeroize(clamped);
    return _bigIntToBytes(result, 32);
  }

  static Uint8List publicFromPrivate(Uint8List privateKey) {
    final Uint8List basePoint = Uint8List(32);
    basePoint[0] = 9;
    return scalarMult(privateKey, basePoint);
  }
}

/// Instance-based RFC 8439 ChaCha20-Poly1305 Implementation (Zero-Alloc 26-bit Limb Engine).
///
/// Each instance owns isolated scratch buffers so background isolates and main-thread
/// control channels can encrypt/decrypt concurrently without shared mutable state.
class ChaCha20Poly1305Cipher {
  static final bool _isLittleEndian = Endian.host == Endian.little;

  final Uint32List _keyWords = Uint32List(8);
  final Uint32List _state = Uint32List(16);
  final Uint8List _blockBytes = Uint8List(64);
  late final ByteData _blockBd = ByteData.sublistView(_blockBytes);
  late final Uint32List _blockWords =
      _blockBytes.buffer.asUint32List(_blockBytes.offsetInBytes, 16);
  final Uint8List _polyKey = Uint8List(32);
  late final ByteData _polyKeyBd = ByteData.sublistView(_polyKey);
  final Uint8List _polyPad = Uint8List(16);
  late final ByteData _polyPadBd = ByteData.sublistView(_polyPad);
  final Uint8List _computedTag = Uint8List(16);

  void _prepareKeyState(Uint8List key, Uint8List nonce) {
    final ByteData keyBd = ByteData.sublistView(key);
    final ByteData nonceBd = ByteData.sublistView(nonce);
    _state[0] = 0x61707865;
    _state[1] = 0x3320646e;
    _state[2] = 0x79622d32;
    _state[3] = 0x6b206574;
    for (int i = 0; i < 8; i++) {
      final int w = keyBd.getUint32(i * 4, Endian.little);
      _keyWords[i] = w;
      _state[4 + i] = w;
    }
    _state[13] = nonceBd.getUint32(0, Endian.little);
    _state[14] = nonceBd.getUint32(4, Endian.little);
    _state[15] = nonceBd.getUint32(8, Endian.little);
  }

  void _chachaBlockToScratch(int counter) {
    const int m32 = 0xFFFFFFFF;
    final int s0 = _state[0];
    final int s1 = _state[1];
    final int s2 = _state[2];
    final int s3 = _state[3];
    final int s4 = _state[4];
    final int s5 = _state[5];
    final int s6 = _state[6];
    final int s7 = _state[7];
    final int s8 = _state[8];
    final int s9 = _state[9];
    final int s10 = _state[10];
    final int s11 = _state[11];
    final int s12 = counter & m32;
    final int s13 = _state[13];
    final int s14 = _state[14];
    final int s15 = _state[15];
    _state[12] = s12;

    int x0 = s0, x1 = s1, x2 = s2, x3 = s3;
    int x4 = s4, x5 = s5, x6 = s6, x7 = s7;
    int x8 = s8, x9 = s9, x10 = s10, x11 = s11;
    int x12 = s12, x13 = s13, x14 = s14, x15 = s15;

    for (int i = 0; i < 10; i++) {
      // Column round
      x0 = (x0 + x4) & m32; x12 ^= x0; x12 = ((x12 << 16) | (x12 >> 16)) & m32;
      x8 = (x8 + x12) & m32; x4 ^= x8; x4 = ((x4 << 12) | (x4 >> 20)) & m32;
      x0 = (x0 + x4) & m32; x12 ^= x0; x12 = ((x12 << 8) | (x12 >> 24)) & m32;
      x8 = (x8 + x12) & m32; x4 ^= x8; x4 = ((x4 << 7) | (x4 >> 25)) & m32;

      x1 = (x1 + x5) & m32; x13 ^= x1; x13 = ((x13 << 16) | (x13 >> 16)) & m32;
      x9 = (x9 + x13) & m32; x5 ^= x9; x5 = ((x5 << 12) | (x5 >> 20)) & m32;
      x1 = (x1 + x5) & m32; x13 ^= x1; x13 = ((x13 << 8) | (x13 >> 24)) & m32;
      x9 = (x9 + x13) & m32; x5 ^= x9; x5 = ((x5 << 7) | (x5 >> 25)) & m32;

      x2 = (x2 + x6) & m32; x14 ^= x2; x14 = ((x14 << 16) | (x14 >> 16)) & m32;
      x10 = (x10 + x14) & m32; x6 ^= x10; x6 = ((x6 << 12) | (x6 >> 20)) & m32;
      x2 = (x2 + x6) & m32; x14 ^= x2; x14 = ((x14 << 8) | (x14 >> 24)) & m32;
      x10 = (x10 + x14) & m32; x6 ^= x10; x6 = ((x6 << 7) | (x6 >> 25)) & m32;

      x3 = (x3 + x7) & m32; x15 ^= x3; x15 = ((x15 << 16) | (x15 >> 16)) & m32;
      x11 = (x11 + x15) & m32; x7 ^= x11; x7 = ((x7 << 12) | (x7 >> 20)) & m32;
      x3 = (x3 + x7) & m32; x15 ^= x3; x15 = ((x15 << 8) | (x15 >> 24)) & m32;
      x11 = (x11 + x15) & m32; x7 ^= x11; x7 = ((x7 << 7) | (x7 >> 25)) & m32;

      // Diagonal round
      x0 = (x0 + x5) & m32; x15 ^= x0; x15 = ((x15 << 16) | (x15 >> 16)) & m32;
      x10 = (x10 + x15) & m32; x5 ^= x10; x5 = ((x5 << 12) | (x5 >> 20)) & m32;
      x0 = (x0 + x5) & m32; x15 ^= x0; x15 = ((x15 << 8) | (x15 >> 24)) & m32;
      x10 = (x10 + x15) & m32; x5 ^= x10; x5 = ((x5 << 7) | (x5 >> 25)) & m32;

      x1 = (x1 + x6) & m32; x12 ^= x1; x12 = ((x12 << 16) | (x12 >> 16)) & m32;
      x11 = (x11 + x12) & m32; x6 ^= x11; x6 = ((x6 << 12) | (x6 >> 20)) & m32;
      x1 = (x1 + x6) & m32; x12 ^= x1; x12 = ((x12 << 8) | (x12 >> 24)) & m32;
      x11 = (x11 + x12) & m32; x6 ^= x11; x6 = ((x6 << 7) | (x6 >> 25)) & m32;

      x2 = (x2 + x7) & m32; x13 ^= x2; x13 = ((x13 << 16) | (x13 >> 16)) & m32;
      x8 = (x8 + x13) & m32; x7 ^= x8; x7 = ((x7 << 12) | (x7 >> 20)) & m32;
      x2 = (x2 + x7) & m32; x13 ^= x2; x13 = ((x13 << 8) | (x13 >> 24)) & m32;
      x8 = (x8 + x13) & m32; x7 ^= x8; x7 = ((x7 << 7) | (x7 >> 25)) & m32;

      x3 = (x3 + x4) & m32; x14 ^= x3; x14 = ((x14 << 16) | (x14 >> 16)) & m32;
      x9 = (x9 + x14) & m32; x4 ^= x9; x4 = ((x4 << 12) | (x4 >> 20)) & m32;
      x3 = (x3 + x4) & m32; x14 ^= x3; x14 = ((x14 << 8) | (x14 >> 24)) & m32;
      x9 = (x9 + x14) & m32; x4 ^= x9; x4 = ((x4 << 7) | (x4 >> 25)) & m32;
    }

    if (_isLittleEndian) {
      _blockWords[0] = (x0 + s0) & m32;
      _blockWords[1] = (x1 + s1) & m32;
      _blockWords[2] = (x2 + s2) & m32;
      _blockWords[3] = (x3 + s3) & m32;
      _blockWords[4] = (x4 + s4) & m32;
      _blockWords[5] = (x5 + s5) & m32;
      _blockWords[6] = (x6 + s6) & m32;
      _blockWords[7] = (x7 + s7) & m32;
      _blockWords[8] = (x8 + s8) & m32;
      _blockWords[9] = (x9 + s9) & m32;
      _blockWords[10] = (x10 + s10) & m32;
      _blockWords[11] = (x11 + s11) & m32;
      _blockWords[12] = (x12 + s12) & m32;
      _blockWords[13] = (x13 + s13) & m32;
      _blockWords[14] = (x14 + s14) & m32;
      _blockWords[15] = (x15 + s15) & m32;
    } else {
      _blockBd.setUint32(0, (x0 + s0) & m32, Endian.little);
      _blockBd.setUint32(4, (x1 + s1) & m32, Endian.little);
      _blockBd.setUint32(8, (x2 + s2) & m32, Endian.little);
      _blockBd.setUint32(12, (x3 + s3) & m32, Endian.little);
      _blockBd.setUint32(16, (x4 + s4) & m32, Endian.little);
      _blockBd.setUint32(20, (x5 + s5) & m32, Endian.little);
      _blockBd.setUint32(24, (x6 + s6) & m32, Endian.little);
      _blockBd.setUint32(28, (x7 + s7) & m32, Endian.little);
      _blockBd.setUint32(32, (x8 + s8) & m32, Endian.little);
      _blockBd.setUint32(36, (x9 + s9) & m32, Endian.little);
      _blockBd.setUint32(40, (x10 + s10) & m32, Endian.little);
      _blockBd.setUint32(44, (x11 + s11) & m32, Endian.little);
      _blockBd.setUint32(48, (x12 + s12) & m32, Endian.little);
      _blockBd.setUint32(52, (x13 + s13) & m32, Endian.little);
      _blockBd.setUint32(56, (x14 + s14) & m32, Endian.little);
      _blockBd.setUint32(60, (x15 + s15) & m32, Endian.little);
    }
  }

  void _xorChunk(
    ByteData srcBd,
    int srcOffset,
    ByteData dstBd,
    int dstOffset,
    int count,
  ) {
    int i = 0;
    if (_isLittleEndian) {
      final int fast16 = count & ~15;
      while (i < fast16) {
        final int wIdx = i >> 2;
        final int sOff = srcOffset + i;
        final int dOff = dstOffset + i;
        dstBd.setUint32(
          dOff,
          srcBd.getUint32(sOff, Endian.little) ^ _blockWords[wIdx],
          Endian.little,
        );
        dstBd.setUint32(
          dOff + 4,
          srcBd.getUint32(sOff + 4, Endian.little) ^ _blockWords[wIdx + 1],
          Endian.little,
        );
        dstBd.setUint32(
          dOff + 8,
          srcBd.getUint32(sOff + 8, Endian.little) ^ _blockWords[wIdx + 2],
          Endian.little,
        );
        dstBd.setUint32(
          dOff + 12,
          srcBd.getUint32(sOff + 12, Endian.little) ^ _blockWords[wIdx + 3],
          Endian.little,
        );
        i += 16;
      }
      final int fast4 = count & ~3;
      while (i < fast4) {
        dstBd.setUint32(
          dstOffset + i,
          srcBd.getUint32(srcOffset + i, Endian.little) ^ _blockWords[i >> 2],
          Endian.little,
        );
        i += 4;
      }
    } else {
      final int fast4 = count & ~3;
      while (i < fast4) {
        dstBd.setUint32(
          dstOffset + i,
          srcBd.getUint32(srcOffset + i, Endian.little) ^
              _blockBd.getUint32(i, Endian.little),
          Endian.little,
        );
        i += 4;
      }
    }
    while (i < count) {
      dstBd.setUint8(
        dstOffset + i,
        srcBd.getUint8(srcOffset + i) ^ _blockBytes[i],
      );
      i++;
    }
  }

  void _computeAeadTagInto(
    Uint8List aad,
    Uint8List ctBuf,
    ByteData ctBd,
    int ctOffset,
    int ctLen,
    Uint8List tagOut,
    int tagOutOffset,
  ) {
    final int t0 = _polyKeyBd.getUint32(0, Endian.little);
    final int t1 = _polyKeyBd.getUint32(4, Endian.little);
    final int t2 = _polyKeyBd.getUint32(8, Endian.little);
    final int t3 = _polyKeyBd.getUint32(12, Endian.little);

    final int r0 = t0 & 0x03FFFFFF;
    final int r1 = ((t0 >> 26) | (t1 << 6)) & 0x03FFFF03;
    final int r2 = ((t1 >> 20) | (t2 << 12)) & 0x03FFC0FF;
    final int r3 = ((t2 >> 14) | (t3 << 18)) & 0x03F03FFF;
    final int r4 = (t3 >> 8) & 0x000FFFFF;

    final int s1 = r1 * 5;
    final int s2 = r2 * 5;
    final int s3 = r3 * 5;
    final int s4 = r4 * 5;

    int h0 = 0, h1 = 0, h2 = 0, h3 = 0, h4 = 0;

    void processBlock(ByteData blkBd, int off) {
      final int b0 = blkBd.getUint32(off, Endian.little);
      final int b1 = blkBd.getUint32(off + 4, Endian.little);
      final int b2 = blkBd.getUint32(off + 8, Endian.little);
      final int b3 = blkBd.getUint32(off + 12, Endian.little);

      h0 += b0 & 0x03FFFFFF;
      h1 += ((b0 >> 26) | (b1 << 6)) & 0x03FFFFFF;
      h2 += ((b1 >> 20) | (b2 << 12)) & 0x03FFFFFF;
      h3 += ((b2 >> 14) | (b3 << 18)) & 0x03FFFFFF;
      h4 += (b3 >> 8) | (1 << 24);

      final int d0 = h0 * r0 + h1 * s4 + h2 * s3 + h3 * s2 + h4 * s1;
      int d1 = h0 * r1 + h1 * r0 + h2 * s4 + h3 * s3 + h4 * s2;
      int d2 = h0 * r2 + h1 * r1 + h2 * r0 + h3 * s4 + h4 * s3;
      int d3 = h0 * r3 + h1 * r2 + h2 * r1 + h3 * r0 + h4 * s4;
      int d4 = h0 * r4 + h1 * r3 + h2 * r2 + h3 * r1 + h4 * r0;

      int c = d0 >> 26; h0 = d0 & 0x03FFFFFF; d1 += c;
      c = d1 >> 26; h1 = d1 & 0x03FFFFFF; d2 += c;
      c = d2 >> 26; h2 = d2 & 0x03FFFFFF; d3 += c;
      c = d3 >> 26; h3 = d3 & 0x03FFFFFF; d4 += c;
      c = d4 >> 26; h4 = d4 & 0x03FFFFFF; h0 += c * 5;
      c = h0 >> 26; h0 &= 0x03FFFFFF; h1 += c;
    }

    void feedPadded(Uint8List src, ByteData srcBd, int baseOff, int len) {
      int pos = 0;
      while (pos + 16 <= len) {
        processBlock(srcBd, baseOff + pos);
        pos += 16;
      }
      final int rem = len - pos;
      if (rem > 0) {
        for (int i = 0; i < rem; i++) {
          _polyPad[i] = src[baseOff + pos + i];
        }
        for (int i = rem; i < 16; i++) {
          _polyPad[i] = 0;
        }
        processBlock(_polyPadBd, 0);
      }
    }

    final ByteData aadBd = ByteData.sublistView(aad);
    feedPadded(aad, aadBd, 0, aad.length);
    feedPadded(ctBuf, ctBd, ctOffset, ctLen);

    _polyPadBd.setUint32(0, aad.length & 0xFFFFFFFF, Endian.little);
    _polyPadBd.setUint32(4, (aad.length >> 32) & 0xFFFFFFFF, Endian.little);
    _polyPadBd.setUint32(8, ctLen & 0xFFFFFFFF, Endian.little);
    _polyPadBd.setUint32(12, (ctLen >> 32) & 0xFFFFFFFF, Endian.little);
    processBlock(_polyPadBd, 0);

    int c = h1 >> 26; h1 &= 0x03FFFFFF; h2 += c;
    c = h2 >> 26; h2 &= 0x03FFFFFF; h3 += c;
    c = h3 >> 26; h3 &= 0x03FFFFFF; h4 += c;
    c = h4 >> 26; h4 &= 0x03FFFFFF; h0 += c * 5;
    c = h0 >> 26; h0 &= 0x03FFFFFF; h1 += c;

    int g0 = h0 + 5; c = g0 >> 26; g0 &= 0x03FFFFFF;
    int g1 = h1 + c; c = g1 >> 26; g1 &= 0x03FFFFFF;
    int g2 = h2 + c; c = g2 >> 26; g2 &= 0x03FFFFFF;
    int g3 = h3 + c; c = g3 >> 26; g3 &= 0x03FFFFFF;
    final int g4 = h4 + c - (1 << 26);

    final int selectG = (((g4 >> 31) & 1) - 1) & 0x03FFFFFF;
    final int keepH = selectG ^ 0x03FFFFFF;
    h0 = (h0 & keepH) | (g0 & selectG);
    h1 = (h1 & keepH) | (g1 & selectG);
    h2 = (h2 & keepH) | (g2 & selectG);
    h3 = (h3 & keepH) | (g3 & selectG);
    h4 = (h4 & keepH) | (g4 & selectG);

    final int f0 = (h0 | (h1 << 26)) & 0xFFFFFFFF;
    final int f1 = ((h1 >> 6) | (h2 << 20)) & 0xFFFFFFFF;
    final int f2 = ((h2 >> 12) | (h3 << 14)) & 0xFFFFFFFF;
    final int f3 = ((h3 >> 18) | (h4 << 8)) & 0xFFFFFFFF;

    final int p0 = f0 + _polyKeyBd.getUint32(16, Endian.little);
    final int p1 =
        f1 + _polyKeyBd.getUint32(20, Endian.little) + ((p0 >> 32) & 0xFFFFFFFF);
    final int p2 =
        f2 + _polyKeyBd.getUint32(24, Endian.little) + ((p1 >> 32) & 0xFFFFFFFF);
    final int p3 =
        f3 + _polyKeyBd.getUint32(28, Endian.little) + ((p2 >> 32) & 0xFFFFFFFF);

    final ByteData tagOutBd = ByteData.sublistView(tagOut);
    tagOutBd.setUint32(tagOutOffset, p0 & 0xFFFFFFFF, Endian.little);
    tagOutBd.setUint32(tagOutOffset + 4, p1 & 0xFFFFFFFF, Endian.little);
    tagOutBd.setUint32(tagOutOffset + 8, p2 & 0xFFFFFFFF, Endian.little);
    tagOutBd.setUint32(tagOutOffset + 12, p3 & 0xFFFFFFFF, Endian.little);
  }

  void _scrubScratch() {
    for (int i = 0; i < 8; i++) {
      _keyWords[i] = 0;
    }
    for (int i = 0; i < 16; i++) {
      _state[i] = 0;
    }
    zeroize(_blockBytes);
    zeroize(_polyKey);
    zeroize(_polyPad);
  }

  static final Uint8List _emptyBytes = Uint8List(0);

  /// Scrubs all internal scratch buffers held by this cipher instance.
  void dispose() {
    _scrubScratch();
    zeroize(_computedTag);
  }

  /// Encrypts [plaintext] directly into [out] at [outOffset], writing `[ciphertext][16B tag]`.
  void encryptInto(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List out,
    int outOffset, {
    Uint8List? aad,
  }) {
    if (key.length != 32 || nonce.length != 12) {
      throw ArgumentError(
          'ChaCha20-Poly1305 requires a 32-byte key and 12-byte nonce');
    }
    if (outOffset < 0 || outOffset + plaintext.length + 16 > out.length) {
      throw RangeError(
        'Output buffer too small for ciphertext + 16-byte tag at offset $outOffset',
      );
    }
    final Uint8List aadData = aad ?? _emptyBytes;
    final ByteData srcBd = ByteData.sublistView(plaintext);
    final ByteData dstBd = ByteData.sublistView(out);
    try {
      _prepareKeyState(key, nonce);
      _chachaBlockToScratch(0);
      _polyKey.setRange(0, 32, _blockBytes);

      final int ptLen = plaintext.length;
      int ctr = 1;
      int offset = 0;
      while (offset < ptLen) {
        _chachaBlockToScratch(ctr);
        final int take = min(64, ptLen - offset);
        _xorChunk(srcBd, offset, dstBd, outOffset + offset, take);
        offset += take;
        ctr++;
      }

      _computeAeadTagInto(
          aadData, out, dstBd, outOffset, ptLen, out, outOffset + ptLen);
    } finally {
      _scrubScratch();
    }
  }

  Uint8List encrypt(Uint8List key, Uint8List nonce, Uint8List plaintext,
      {Uint8List? aad}) {
    final Uint8List result = Uint8List(plaintext.length + 16);
    encryptInto(key, nonce, plaintext, result, 0, aad: aad);
    return result;
  }

  Uint8List? decrypt(
      Uint8List key, Uint8List nonce, Uint8List ciphertextAndTag,
      {Uint8List? aad}) {
    if (key.length != 32 ||
        nonce.length != 12 ||
        ciphertextAndTag.length < 16) {
      return null;
    }
    final Uint8List aadData = aad ?? _emptyBytes;
    final int ctLen = ciphertextAndTag.length - 16;
    final ByteData ctBd = ByteData.sublistView(ciphertextAndTag);

    try {
      _prepareKeyState(key, nonce);
      _chachaBlockToScratch(0);
      _polyKey.setRange(0, 32, _blockBytes);

      _computeAeadTagInto(
          aadData, ciphertextAndTag, ctBd, 0, ctLen, _computedTag, 0);

      int diff = 0;
      for (int i = 0; i < 16; i++) {
        diff |= _computedTag[i] ^ ciphertextAndTag[ctLen + i];
      }
      if (diff != 0) {
        return null;
      }

      final Uint8List plaintext = Uint8List(ctLen);
      final ByteData ptBd = ByteData.sublistView(plaintext);
      int ctr = 1;
      int offset = 0;
      while (offset < ctLen) {
        _chachaBlockToScratch(ctr);
        final int take = min(64, ctLen - offset);
        _xorChunk(ctBd, offset, ptBd, offset, take);
        offset += take;
        ctr++;
      }
      return plaintext;
    } finally {
      _scrubScratch();
      zeroize(_computedTag);
    }
  }
}

/// RFC 8439 ChaCha20-Poly1305 Static Facade (delegates to shared instance cipher)
class ChaCha20Poly1305 {
  static final ChaCha20Poly1305Cipher _shared = ChaCha20Poly1305Cipher();

  /// Encrypts [plaintext] directly into [out] at [outOffset], writing `[ciphertext][16B tag]`.
  static void encryptInto(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List out,
    int outOffset, {
    Uint8List? aad,
  }) =>
      _shared.encryptInto(key, nonce, plaintext, out, outOffset, aad: aad);

  static Uint8List encrypt(Uint8List key, Uint8List nonce, Uint8List plaintext,
          {Uint8List? aad}) =>
      _shared.encrypt(key, nonce, plaintext, aad: aad);

  static Uint8List? decrypt(
          Uint8List key, Uint8List nonce, Uint8List ciphertextAndTag,
          {Uint8List? aad}) =>
      _shared.decrypt(key, nonce, ciphertextAndTag, aad: aad);
}

/// RFC 5869 HKDF-SHA256 Extract step.
Uint8List hkdfExtract(Uint8List salt, Uint8List ikm) {
  final Uint8List actualSalt = salt.isEmpty ? Uint8List(32) : salt;
  final crypto_pkg.Hmac hmacPrk = crypto_pkg.Hmac(crypto_pkg.sha256, actualSalt);
  return Uint8List.fromList(hmacPrk.convert(ikm).bytes);
}

/// RFC 5869 HKDF-SHA256 Expand step without per-iteration builder churn.
Uint8List hkdfExpand(Uint8List prk, List<int> info, int length) {
  if (length < 0 || length > 255 * 32) {
    throw RangeError.range(length, 0, 255 * 32, 'length');
  }
  if (length == 0) return Uint8List(0);

  final crypto_pkg.Hmac hmacOkm = crypto_pkg.Hmac(crypto_pkg.sha256, prk);
  final int blocks = (length + 31) ~/ 32;
  final Uint8List okm = Uint8List(blocks * 32);
  final Uint8List stepBuf = Uint8List(32 + info.length + 1);
  try {
    if (info.isNotEmpty) {
      stepBuf.setRange(32, 32 + info.length, info);
    }

    for (int i = 1; i <= blocks; i++) {
      final int inputStart = (i == 1) ? 32 : 0;
      stepBuf[32 + info.length] = i;
      final List<int> digest =
          hmacOkm.convert(Uint8List.sublistView(stepBuf, inputStart)).bytes;
      stepBuf.setRange(0, 32, digest);
      okm.setRange((i - 1) * 32, i * 32, digest);
    }

    return Uint8List.fromList(Uint8List.sublistView(okm, 0, length));
  } finally {
    zeroize(stepBuf);
    zeroize(okm);
  }
}

/// RFC 5869 HKDF-SHA256 Extract + Expand Implementation.
Uint8List hkdfExpandAndExtract(
    Uint8List salt, Uint8List ikm, Uint8List info, int length) {
  final Uint8List prk = hkdfExtract(salt, ikm);
  try {
    return hkdfExpand(prk, info, length);
  } finally {
    zeroize(prk);
  }
}

/// Client-Side Cryptographic Session Manager
class CryptoEngine {
  final String preSharedKey;
  Uint8List? _kSend; // Client Tx Key (Host Rx)
  Uint8List? _kRecv; // Client Rx Key (Host Tx)
  bool _isEstablished = false;
  bool _disposed = false;
  int _txSeq = 0;
  final SlidingWindowReplayGuard _replayGuard =
      SlidingWindowReplayGuard(windowSize: 512);

  late final Uint8List _clientPrivKey;
  late final Uint8List _clientPubKey;
  late final Uint8List _clientNonceN1;
  late final Uint8List _mutualClientChallenge;

  bool get isEstablished => _isEstablished;

  CryptoEngine({required this.preSharedKey}) {
    if (preSharedKey.trim().isEmpty) {
      throw ArgumentError("preSharedKey cannot be empty");
    }
    _clientPrivKey = X25519.generatePrivateKey();
    _clientPubKey = X25519.publicFromPrivate(_clientPrivKey);

    final Random rnd = Random.secure();
    _clientNonceN1 = Uint8List(kSaltSize);
    _mutualClientChallenge = Uint8List(kSaltSize);
    for (int i = 0; i < kSaltSize; i++) {
      _clientNonceN1[i] = rnd.nextInt(256);
      _mutualClientChallenge[i] = rnd.nextInt(256);
    }
  }

  /// Builds 34-byte mutual-auth vault initiation payload (`INIT_ECDH_VAULT_M:` + 16B client challenge).
  Uint8List buildMutualInitPayload() {
    final List<int> prefix = utf8.encode("INIT_ECDH_VAULT_M:");
    final Uint8List out = Uint8List(prefix.length + kSaltSize);
    out.setRange(0, prefix.length, prefix);
    out.setRange(prefix.length, out.length, _mutualClientChallenge);
    return out;
  }

  /// Verifies 91-byte mutual host challenge (`59B challenge + 32B HMAC-SHA256("CST_HOST_CHAL_M:" + clientChal + challenge59)`)
  /// before deriving keys and constructing the 80B client response.
  Uint8List? processMutualHostChallenge(Uint8List hostChallengePayload) {
    if (_disposed || _isEstablished) {
      return null;
    }
    if (hostChallengePayload.length != 91) {
      return null;
    }
    final Uint8List core59 = Uint8List.sublistView(hostChallengePayload, 0, 59);
    final Uint8List hostMac = Uint8List.sublistView(hostChallengePayload, 59, 91);

    final List<int> tagPrefix = utf8.encode("CST_HOST_CHAL_M:");
    final Uint8List msg = Uint8List(tagPrefix.length + _mutualClientChallenge.length + 59);
    msg.setRange(0, tagPrefix.length, tagPrefix);
    msg.setRange(tagPrefix.length, tagPrefix.length + _mutualClientChallenge.length, _mutualClientChallenge);
    msg.setRange(tagPrefix.length + _mutualClientChallenge.length, msg.length, core59);

    final Uint8List pskBytes = utf8.encode(preSharedKey.trim());
    final crypto_pkg.Hmac hmac = crypto_pkg.Hmac(crypto_pkg.sha256, pskBytes);
    final Uint8List expectedMac = Uint8List.fromList(hmac.convert(msg).bytes);
    zeroize(msg);
    zeroize(pskBytes);
    final bool macValid = constantTimeEquals(hostMac, expectedMac);
    zeroize(expectedMac);
    if (!macValid) {
      return null;
    }
    return processHostChallenge(core59);
  }

  /// Evaluates Host Handshake Challenge (Opcode 0x06):
  /// Expects: [11B MAGIC] [32B HOST_PUBKEY] [16B HOST_NONCE_N2]
  /// Returns response payload to send to Host:
  /// [32B CLIENT_PUBKEY] [16B CLIENT_NONCE_N1] [32B HMAC_PROOF]
  Uint8List? processHostChallenge(Uint8List hostChallengePayload) {
    if (_disposed || _isEstablished) {
      return null;
    }
    if (hostChallengePayload.length != 59) return null;

    final Uint8List magic = Uint8List.sublistView(hostChallengePayload, 0, 11);
    if (!constantTimeEquals(magic, Uint8List.fromList(kMagicBytes))) {
      return null;
    }

    final Uint8List hostPub = Uint8List.sublistView(hostChallengePayload, 11, 43);
    final Uint8List hostNonceN2 = Uint8List.sublistView(hostChallengePayload, 43, 59);

    // Compute Shared Secret via Curve25519 and reject low-order all-zero shared secrets (RFC 7748)
    final Uint8List sharedSecret = X25519.scalarMult(_clientPrivKey, hostPub);
    final Uint8List proofBuf = Uint8List(11 + 32 + 32 + 16 + 16);
    final Uint8List salt = Uint8List(_clientNonceN1.length + hostNonceN2.length);
    final Uint8List pskBytes = utf8.encode(preSharedKey.trim());
    try {
      int nonZero = 0;
      for (int i = 0; i < sharedSecret.length; i++) {
        nonZero |= sharedSecret[i];
      }
      if (nonZero == 0) {
        return null;
      }

      // Compute HMAC Proof with PSK
      proofBuf.setRange(0, 11, kMagicBytes);
      proofBuf.setRange(11, 43, hostPub);
      proofBuf.setRange(43, 75, _clientPubKey);
      proofBuf.setRange(75, 91, _clientNonceN1);
      proofBuf.setRange(91, 107, hostNonceN2);

      final crypto_pkg.Hmac hmac = crypto_pkg.Hmac(crypto_pkg.sha256, pskBytes);
      final List<int> hmacDigest = hmac.convert(proofBuf).bytes;

      // Derive Twin Keys via HKDF-SHA256
      salt.setRange(0, _clientNonceN1.length, _clientNonceN1);
      salt.setRange(_clientNonceN1.length, salt.length, hostNonceN2);

      // Client TX key = Host RX key
      _kSend = hkdfExpandAndExtract(
        salt,
        sharedSecret,
        Uint8List.fromList(utf8.encode(kCtxClientTx)),
        kKeySize,
      );
      // Client RX key = Host TX key
      _kRecv = hkdfExpandAndExtract(
        salt,
        sharedSecret,
        Uint8List.fromList(utf8.encode(kCtxHostTx)),
        kKeySize,
      );

      _isEstablished = true;
      zeroize(_clientPrivKey);

      // Assemble response
      final Uint8List resp = Uint8List(80);
      resp.setRange(0, 32, _clientPubKey);
      resp.setRange(32, 48, _clientNonceN1);
      resp.setRange(48, 80, hmacDigest);
      return resp;
    } finally {
      zeroize(sharedSecret);
      zeroize(proofBuf);
      zeroize(salt);
      zeroize(pskBytes);
    }
  }

  /// Encrypts an outgoing packet payload into a single allocation:
  /// `[12B IV (Nonce)] + [Ciphertext] + [16B Tag]`
  Uint8List encryptPacket(Uint8List plaintext, {Uint8List? aad, int? forcedSeq}) {
    if (_disposed || !_isEstablished || _kSend == null) {
      throw StateError("CryptoEngine is not established.");
    }
    if (forcedSeq != null) {
      if (forcedSeq <= 0 || forcedSeq <= _txSeq) {
        throw ArgumentError("forcedSeq must advance strictly beyond current _txSeq ($_txSeq).");
      }
      _txSeq = forcedSeq;
    } else {
      if (_txSeq >= 0x7FFFFFFFFFFFFFFE) {
        throw StateError("CryptoEngine nonce sequence exhausted; rekey required.");
      }
      _txSeq++;
    }

    final Uint8List out = Uint8List(kNonceSize + plaintext.length + kTagSize);
    final int seq = _txSeq;
    out[0] = 0;
    out[1] = 0;
    out[2] = 0;
    out[3] = 0;
    out[4] = (seq >>> 56) & 0xFF;
    out[5] = (seq >>> 48) & 0xFF;
    out[6] = (seq >>> 40) & 0xFF;
    out[7] = (seq >>> 32) & 0xFF;
    out[8] = (seq >>> 24) & 0xFF;
    out[9] = (seq >>> 16) & 0xFF;
    out[10] = (seq >>> 8) & 0xFF;
    out[11] = seq & 0xFF;
    final Uint8List nonceView = Uint8List.sublistView(out, 0, kNonceSize);

    ChaCha20Poly1305.encryptInto(_kSend!, nonceView, plaintext, out, kNonceSize, aad: aad);
    return out;
  }

  /// Builds a complete 12-byte canonical wire packet with AEAD flag `0x02` in a single buffer allocation:
  /// `[0xC5, 0x71, opcode, 0x02, seq(4B BE), wireLen(4B BE), 12B nonce, ciphertext, 16B tag]`
  Uint8List encryptWirePacket(int opcode, Uint8List plaintext, {int? forcedSeq}) {
    if (_disposed || !_isEstablished || _kSend == null) {
      throw StateError("CryptoEngine is not established.");
    }
    if (forcedSeq != null) {
      if (forcedSeq <= 0 || forcedSeq <= _txSeq) {
        throw ArgumentError("forcedSeq must advance strictly beyond current _txSeq ($_txSeq).");
      }
      _txSeq = forcedSeq;
    } else {
      if (_txSeq >= 0x7FFFFFFFFFFFFFFE) {
        throw StateError("CryptoEngine nonce sequence exhausted; rekey required.");
      }
      _txSeq++;
    }

    final int seq = _txSeq;
    final int wireLen = kNonceSize + plaintext.length + kTagSize;
    final Uint8List out = Uint8List(12 + wireLen);
    out[0] = 0xC5;
    out[1] = 0x71;
    out[2] = opcode & 0xFF;
    out[3] = 0x02;
    out[4] = (seq >>> 24) & 0xFF;
    out[5] = (seq >>> 16) & 0xFF;
    out[6] = (seq >>> 8) & 0xFF;
    out[7] = seq & 0xFF;
    out[8] = (wireLen >>> 24) & 0xFF;
    out[9] = (wireLen >>> 16) & 0xFF;
    out[10] = (wireLen >>> 8) & 0xFF;
    out[11] = wireLen & 0xFF;
    out[12] = 0;
    out[13] = 0;
    out[14] = 0;
    out[15] = 0;
    out[16] = (seq >>> 56) & 0xFF;
    out[17] = (seq >>> 48) & 0xFF;
    out[18] = (seq >>> 40) & 0xFF;
    out[19] = (seq >>> 32) & 0xFF;
    out[20] = (seq >>> 24) & 0xFF;
    out[21] = (seq >>> 16) & 0xFF;
    out[22] = (seq >>> 8) & 0xFF;
    out[23] = seq & 0xFF;

    final Uint8List hdrAad = Uint8List.sublistView(out, 0, 12);
    final Uint8List nonceView = Uint8List.sublistView(out, 12, 24);
    ChaCha20Poly1305.encryptInto(_kSend!, nonceView, plaintext, out, 24, aad: hdrAad);
    return out;
  }

  /// Decrypts an incoming packet with replay window verification (zero-copy view slices).
  /// Expects payload: [12B Nonce] + [Ciphertext] + [16B Tag]
  Uint8List? decryptPacket(Uint8List framedPayload, {Uint8List? aad}) {
    if (_disposed || !_isEstablished || _kRecv == null || framedPayload.length < 28) {
      return null;
    }

    final int epoch = (framedPayload[0] << 24) |
        (framedPayload[1] << 16) |
        (framedPayload[2] << 8) |
        framedPayload[3];
    if (epoch != 0) {
      return null;
    }
    final int seq = (framedPayload[4] << 56) |
        (framedPayload[5] << 48) |
        (framedPayload[6] << 40) |
        (framedPayload[7] << 32) |
        (framedPayload[8] << 24) |
        (framedPayload[9] << 16) |
        (framedPayload[10] << 8) |
        framedPayload[11];

    // Check replay eligibility BEFORE committing state, then verify Poly1305 MAC first
    if (!_replayGuard.canAccept(seq)) {
      return null;
    }

    final Uint8List nonce = Uint8List.sublistView(framedPayload, 0, kNonceSize);
    final Uint8List ctAndTag = Uint8List.sublistView(framedPayload, kNonceSize);
    final Uint8List? plaintext = ChaCha20Poly1305.decrypt(_kRecv!, nonce, ctAndTag, aad: aad);
    if (plaintext == null) {
      return null;
    }
    if (!_replayGuard.validateAndUpdate(seq)) {
      return null;
    }
    return plaintext;
  }

  /// Decrypts a full 12-byte-prefixed binary wire frame requiring AEAD flag `0x02`.
  Uint8List? decryptWirePacket(Uint8List rawWireFrame) {
    if (rawWireFrame.length < 12 + 28) return null;
    if (rawWireFrame[0] != 0xC5 || rawWireFrame[1] != 0x71) return null;
    if ((rawWireFrame[3] & 0x02) == 0) return null;
    final int wireLen = ByteData.sublistView(rawWireFrame).getUint32(8, Endian.big);
    if (rawWireFrame.length != 12 + wireLen) return null;
    final Uint8List aad = Uint8List.sublistView(rawWireFrame, 0, 12);
    final Uint8List payload = Uint8List.sublistView(rawWireFrame, 12);
    return decryptPacket(payload, aad: aad);
  }

  /// Returns a fresh 32-byte copy of the inbound decryption key for off-thread
  /// isolate decryption, or `null` if the vault is not established or disposed.
  Uint8List? copyRecvKeyForIsolate() {
    if (_disposed || !_isEstablished || _kRecv == null) {
      return null;
    }
    return Uint8List.fromList(_kRecv!);
  }

  /// Non-mutating anti-replay eligibility check for [seq] before off-thread AEAD decryption.
  bool canAcceptInboundSeq(int seq) {
    if (_disposed || !_isEstablished) return false;
    return _replayGuard.canAccept(seq);
  }

  /// Commits [seq] into the replay guard only after off-thread AEAD verification succeeds.
  bool commitInboundSeq(int seq) {
    if (_disposed || !_isEstablished) return false;
    return _replayGuard.validateAndUpdate(seq);
  }

  void dispose() {
    _disposed = true;
    if (_kSend != null) {
      zeroize(_kSend!);
      _kSend = null;
    }
    if (_kRecv != null) {
      zeroize(_kRecv!);
      _kRecv = null;
    }
    zeroize(_clientPrivKey);
    zeroize(_clientNonceN1);
    zeroize(_mutualClientChallenge);
    _isEstablished = false;
  }
}
