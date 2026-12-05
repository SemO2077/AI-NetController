import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;

import 'memory_zeroize.dart';

/// RFC 5869 HKDF-SHA256 Extract step.
Uint8List hkdfExtract(Uint8List salt, Uint8List ikm) {
  final Uint8List actualSalt = salt.isEmpty ? Uint8List(32) : salt;
  final crypto_pkg.Hmac hmacPrk = crypto_pkg.Hmac(crypto_pkg.sha256, actualSalt);
  return Uint8List.fromList(hmacPrk.convert(ikm).bytes);
}

/// RFC 5869 HKDF-SHA256 Expand step.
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
    zeroBytes(stepBuf);
    zeroBytes(okm);
  }
}

/// RFC 5869 HKDF-SHA256 Extract + Expand key derivation.
Uint8List hkdfExtractAndExpand(
  Uint8List salt,
  Uint8List ikm,
  List<int> info,
  int length,
) {
  final Uint8List prk = hkdfExtract(salt, ikm);
  try {
    return hkdfExpand(prk, info, length);
  } finally {
    zeroBytes(prk);
  }
}

/// Alias matching existing mobile `crypto_engine.dart` function name.
Uint8List hkdfExpandAndExtract(
  Uint8List salt,
  Uint8List ikm,
  Uint8List info,
  int length,
) =>
    hkdfExtractAndExpand(salt, ikm, info, length);
