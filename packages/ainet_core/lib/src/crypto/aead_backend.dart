import 'dart:math';
import 'dart:typed_data';

import 'memory_zeroize.dart';

/// Pluggable RFC 8439 ChaCha20-Poly1305 AEAD backend interface.
///
/// Allows transparent acceleration via native FFI/JNI SIMD backends (e.g.
/// `ainet_chacha20_poly1305_encrypt` in `ainet_native.dll`) while falling back
/// cleanly to [PureDartChaCha20Poly1305Backend].
abstract interface class AeadBackend {
  String get backendName;

  void encryptInto(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List out,
    int outOffset, {
    Uint8List? aad,
  });

  Uint8List encrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext, {
    Uint8List? aad,
  });

  Uint8List? decrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List ciphertextAndTag, {
    Uint8List? aad,
  });

  void dispose();
}

/// Optional scatter-gather AEAD interface allowing zero-copy encryption of
/// `(prefix, payload)` directly into a single pre-allocated output packet buffer.
abstract interface class ScatterAeadBackend implements AeadBackend {
  void encryptPartsInto(
    Uint8List key,
    Uint8List nonce,
    Uint8List prefix,
    Uint8List payload,
    Uint8List out,
    int outOffset, {
    Uint8List? aad,
  });
}

/// Fast pure-Dart RFC 8439 ChaCha20-Poly1305 implementation (26-bit limb Poly1305).
///
/// Each instance owns isolated scratch buffers so background isolates and control
/// channels can run concurrently without shared mutable state.
class PureDartChaCha20Poly1305Backend implements ScatterAeadBackend {
  static final bool _isLittleEndian = Endian.host == Endian.little;
  static final Uint8List _emptyBytes = Uint8List(0);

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

  @override
  String get backendName => 'pure-dart-26bit';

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

    // 1. AAD full 16-byte blocks
    final ByteData aadBd = ByteData.sublistView(aad);
    final int aadLen = aad.length;
    int pos = 0;
    while (pos + 16 <= aadLen) {
      final int b0 = aadBd.getUint32(pos, Endian.little);
      final int b1 = aadBd.getUint32(pos + 4, Endian.little);
      final int b2 = aadBd.getUint32(pos + 8, Endian.little);
      final int b3 = aadBd.getUint32(pos + 12, Endian.little);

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
      pos += 16;
    }
    final int aadRem = aadLen - pos;
    if (aadRem > 0) {
      for (int i = 0; i < aadRem; i++) {
        _polyPad[i] = aad[pos + i];
      }
      for (int i = aadRem; i < 16; i++) {
        _polyPad[i] = 0;
      }
      final int b0 = _polyPadBd.getUint32(0, Endian.little);
      final int b1 = _polyPadBd.getUint32(4, Endian.little);
      final int b2 = _polyPadBd.getUint32(8, Endian.little);
      final int b3 = _polyPadBd.getUint32(12, Endian.little);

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

    // 2. Ciphertext full 16-byte blocks
    pos = 0;
    while (pos + 16 <= ctLen) {
      final int off = ctOffset + pos;
      final int b0 = ctBd.getUint32(off, Endian.little);
      final int b1 = ctBd.getUint32(off + 4, Endian.little);
      final int b2 = ctBd.getUint32(off + 8, Endian.little);
      final int b3 = ctBd.getUint32(off + 12, Endian.little);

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
      pos += 16;
    }
    final int ctRem = ctLen - pos;
    if (ctRem > 0) {
      final int srcBase = ctOffset + pos;
      for (int i = 0; i < ctRem; i++) {
        _polyPad[i] = ctBuf[srcBase + i];
      }
      for (int i = ctRem; i < 16; i++) {
        _polyPad[i] = 0;
      }
      final int b0 = _polyPadBd.getUint32(0, Endian.little);
      final int b1 = _polyPadBd.getUint32(4, Endian.little);
      final int b2 = _polyPadBd.getUint32(8, Endian.little);
      final int b3 = _polyPadBd.getUint32(12, Endian.little);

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

    // 3. Lengths block (aadLen || ctLen)
    {
      final int b0 = aadLen & 0xFFFFFFFF;
      final int b1 = (aadLen >> 32) & 0xFFFFFFFF;
      final int b2 = ctLen & 0xFFFFFFFF;
      final int b3 = (ctLen >> 32) & 0xFFFFFFFF;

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
    zeroBytes(_blockBytes);
    zeroBytes(_polyKey);
    zeroBytes(_polyPad);
  }

  @override
  void dispose() {
    _scrubScratch();
    zeroBytes(_computedTag);
  }

  @override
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
        'ChaCha20-Poly1305 requires a 32-byte key and 12-byte nonce',
      );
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
        aadData,
        out,
        dstBd,
        outOffset,
        ptLen,
        out,
        outOffset + ptLen,
      );
    } finally {
      _scrubScratch();
    }
  }

  @override
  void encryptPartsInto(
    Uint8List key,
    Uint8List nonce,
    Uint8List prefix,
    Uint8List payload,
    Uint8List out,
    int outOffset, {
    Uint8List? aad,
  }) {
    final int prefixLen = prefix.length;
    final int payloadLen = payload.length;
    final int totalLen = prefixLen + payloadLen;
    if (key.length != 32 || nonce.length != 12) {
      throw ArgumentError(
        'ChaCha20-Poly1305 requires a 32-byte key and 12-byte nonce',
      );
    }
    if (outOffset < 0 || outOffset + totalLen + 16 > out.length) {
      throw RangeError(
        'Output buffer too small for ciphertext + 16-byte tag at offset $outOffset',
      );
    }
    if (prefixLen > 0) {
      out.setRange(outOffset, outOffset + prefixLen, prefix);
    }
    if (payloadLen > 0) {
      out.setRange(outOffset + prefixLen, outOffset + totalLen, payload);
    }
    final Uint8List aadData = aad ?? _emptyBytes;
    final ByteData dstBd = ByteData.sublistView(out);
    try {
      _prepareKeyState(key, nonce);
      _chachaBlockToScratch(0);
      _polyKey.setRange(0, 32, _blockBytes);

      int ctr = 1;
      int offset = 0;
      while (offset < totalLen) {
        _chachaBlockToScratch(ctr);
        final int take = min(64, totalLen - offset);
        _xorChunk(dstBd, outOffset + offset, dstBd, outOffset + offset, take);
        offset += take;
        ctr++;
      }

      _computeAeadTagInto(
        aadData,
        out,
        dstBd,
        outOffset,
        totalLen,
        out,
        outOffset + totalLen,
      );
    } finally {
      _scrubScratch();
    }
  }

  @override
  Uint8List encrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext, {
    Uint8List? aad,
  }) {
    final Uint8List result = Uint8List(plaintext.length + 16);
    encryptInto(key, nonce, plaintext, result, 0, aad: aad);
    return result;
  }

  @override
  Uint8List? decrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List ciphertextAndTag, {
    Uint8List? aad,
  }) {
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
        aadData,
        ciphertextAndTag,
        ctBd,
        0,
        ctLen,
        _computedTag,
        0,
      );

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
      zeroBytes(_computedTag);
    }
  }
}

/// Alias for existing mobile naming.
typedef ChaCha20Poly1305Cipher = PureDartChaCha20Poly1305Backend;

/// Static facade for ChaCha20-Poly1305 AEAD with optional native backend override.
abstract final class ChaCha20Poly1305 {
  static AeadBackend _backend = PureDartChaCha20Poly1305Backend();

  static AeadBackend get defaultBackend => _backend;

  /// Installs a global accelerated [AeadBackend] (e.g., native FFI/JNI SIMD).
  static void setDefaultBackend(AeadBackend backend) {
    _backend = backend;
  }

  /// Restores the built-in pure-Dart backend.
  static void resetDefaultBackend() {
    _backend = PureDartChaCha20Poly1305Backend();
  }

  static void encryptInto(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List out,
    int outOffset, {
    Uint8List? aad,
  }) =>
      _backend.encryptInto(key, nonce, plaintext, out, outOffset, aad: aad);

  static Uint8List encrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext, {
    Uint8List? aad,
  }) =>
      _backend.encrypt(key, nonce, plaintext, aad: aad);

  static Uint8List? decrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List ciphertextAndTag, {
    Uint8List? aad,
  }) =>
      _backend.decrypt(key, nonce, ciphertextAndTag, aad: aad);
}
