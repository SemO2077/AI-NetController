/// Native SIMD ChaCha20-Poly1305 [AeadBackend] backed by `ainet_native.dll`.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart' show ScatterAeadBackend;
import 'package:ffi/ffi.dart';

import '../native/native_api.dart';
import 'ainet_native_bindings.dart';

/// Wires `ainet_chacha20_poly1305_encrypt` / `_decrypt` + `ainet_zero_memory`
/// as a [ScatterAeadBackend] for `ainet_core`'s `CryptoVaultSession`.
///
/// Uses a single shared native scratch buffer (`_ioBuf`) for in-place SIMD
/// encryption/decryption and caches native `Uint8List` views across calls to
/// eliminate per-frame native heap churn and `ExternalTypedData` wrapper
/// allocations on 60/120fps `OP_FRAME` TX.
class NativeAeadBackend implements ScatterAeadBackend {
  NativeAeadBackend(this._bindings) {
    _keyView = _keyBuf.asTypedList(32);
    _nonceView = _nonceBuf.asTypedList(12);
    _tagView = _tagBuf.asTypedList(16);
  }

  final AinetNativeBindings _bindings;
  bool _disposed = false;

  Pointer<Uint8> _keyBuf = calloc<Uint8>(32);
  Pointer<Uint8> _nonceBuf = calloc<Uint8>(12);
  Pointer<Uint8> _tagBuf = calloc<Uint8>(16);

  late Uint8List _keyView;
  late Uint8List _nonceView;
  late Uint8List _tagView;

  Pointer<Uint8> _aadBuf = nullptr;
  int _aadCap = 0;
  Uint8List? _aadView;

  Pointer<Uint8> _ioBuf = nullptr;
  int _ioCap = 0;
  Uint8List? _ioView;

  @override
  String get backendName => 'ainet_native_simd_chacha20_poly1305';

  void _ensureCapacity(int aadLen, int dataLen) {
    if (aadLen > _aadCap) {
      if (_aadBuf != nullptr) {
        _bindings.zeroMemory(_aadBuf.cast<Void>(), _aadCap);
        calloc.free(_aadBuf);
      }
      _aadCap = aadLen < 64 ? 64 : aadLen;
      _aadBuf = calloc<Uint8>(_aadCap);
      _aadView = _aadBuf.asTypedList(_aadCap);
    }
    if (dataLen > _ioCap) {
      if (_ioBuf != nullptr) {
        _bindings.zeroMemory(_ioBuf.cast<Void>(), _ioCap);
        calloc.free(_ioBuf);
      }
      _ioCap = dataLen < 4096 ? 4096 : dataLen;
      _ioBuf = calloc<Uint8>(_ioCap);
      _ioView = _ioBuf.asTypedList(_ioCap);
    }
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
    if (_disposed) throw StateError('NativeAeadBackend has been disposed');
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key', 'Must be 32 bytes');
    }
    if (nonce.length != 12) {
      throw ArgumentError.value(nonce.length, 'nonce', 'Must be 12 bytes');
    }
    final int ptLen = plaintext.length;
    if (outOffset < 0 || outOffset + ptLen + 16 > out.length) {
      throw RangeError('Output buffer too small for ciphertext + 16B tag');
    }

    final int aadLen = aad?.length ?? 0;
    _ensureCapacity(aadLen, ptLen);

    _keyView.setRange(0, 32, key);
    _nonceView.setRange(0, 12, nonce);
    if (aadLen > 0) {
      _aadView!.setRange(0, aadLen, aad!);
    }
    if (ptLen > 0) {
      _ioView!.setRange(0, ptLen, plaintext);
    }

    final int st = _bindings.chacha20Poly1305Encrypt(
      _keyBuf,
      _nonceBuf,
      aadLen > 0 ? _aadBuf : nullptr,
      aadLen,
      ptLen > 0 ? _ioBuf : nullptr,
      ptLen,
      ptLen > 0 ? _ioBuf : nullptr,
      _tagBuf,
    );

    // Immediately scrub key material from native scratch.
    _bindings.zeroMemory(_keyBuf.cast<Void>(), 32);

    if (st != NativeStatus.ok) {
      throw NativeException(st, 'Native ChaCha20-Poly1305 encrypt failed ($st)');
    }

    if (ptLen > 0) {
      out.setRange(outOffset, outOffset + ptLen, _ioView!);
    }
    out.setRange(outOffset + ptLen, outOffset + ptLen + 16, _tagView);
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
    if (_disposed) throw StateError('NativeAeadBackend has been disposed');
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key', 'Must be 32 bytes');
    }
    if (nonce.length != 12) {
      throw ArgumentError.value(nonce.length, 'nonce', 'Must be 12 bytes');
    }
    final int prefixLen = prefix.length;
    final int payloadLen = payload.length;
    final int totalLen = prefixLen + payloadLen;
    if (outOffset < 0 || outOffset + totalLen + 16 > out.length) {
      throw RangeError('Output buffer too small for ciphertext + 16B tag');
    }

    final int aadLen = aad?.length ?? 0;
    _ensureCapacity(aadLen, totalLen);

    _keyView.setRange(0, 32, key);
    _nonceView.setRange(0, 12, nonce);
    if (aadLen > 0) {
      _aadView!.setRange(0, aadLen, aad!);
    }
    if (prefixLen > 0) {
      _ioView!.setRange(0, prefixLen, prefix);
    }
    if (payloadLen > 0) {
      _ioView!.setRange(prefixLen, totalLen, payload);
    }

    final int st = _bindings.chacha20Poly1305Encrypt(
      _keyBuf,
      _nonceBuf,
      aadLen > 0 ? _aadBuf : nullptr,
      aadLen,
      totalLen > 0 ? _ioBuf : nullptr,
      totalLen,
      totalLen > 0 ? _ioBuf : nullptr,
      _tagBuf,
    );

    _bindings.zeroMemory(_keyBuf.cast<Void>(), 32);

    if (st != NativeStatus.ok) {
      throw NativeException(st, 'Native ChaCha20-Poly1305 encrypt failed ($st)');
    }

    if (totalLen > 0) {
      out.setRange(outOffset, outOffset + totalLen, _ioView!);
    }
    out.setRange(outOffset + totalLen, outOffset + totalLen + 16, _tagView);
  }

  @override
  Uint8List encrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext, {
    Uint8List? aad,
  }) {
    final Uint8List out = Uint8List(plaintext.length + 16);
    encryptInto(key, nonce, plaintext, out, 0, aad: aad);
    return out;
  }

  @override
  Uint8List? decrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List ciphertextAndTag, {
    Uint8List? aad,
  }) {
    if (_disposed) throw StateError('NativeAeadBackend has been disposed');
    if (key.length != 32 || nonce.length != 12 || ciphertextAndTag.length < 16) {
      return null;
    }

    final int ctLen = ciphertextAndTag.length - 16;
    final int aadLen = aad?.length ?? 0;
    _ensureCapacity(aadLen, ctLen);

    _keyView.setRange(0, 32, key);
    _nonceView.setRange(0, 12, nonce);
    if (aadLen > 0) {
      _aadView!.setRange(0, aadLen, aad!);
    }
    if (ctLen > 0) {
      _ioView!.setRange(0, ctLen, ciphertextAndTag);
    }
    _tagView.setRange(0, 16, ciphertextAndTag, ctLen);

    final int st = _bindings.chacha20Poly1305Decrypt(
      _keyBuf,
      _nonceBuf,
      aadLen > 0 ? _aadBuf : nullptr,
      aadLen,
      ctLen > 0 ? _ioBuf : nullptr,
      ctLen,
      _tagBuf,
      ctLen > 0 ? _ioBuf : nullptr,
    );

    _bindings.zeroMemory(_keyBuf.cast<Void>(), 32);

    if (st != NativeStatus.ok) {
      if (ctLen > 0) {
        _bindings.zeroMemory(_ioBuf.cast<Void>(), ctLen);
      }
      return null;
    }

    final Uint8List result = Uint8List(ctLen);
    if (ctLen > 0) {
      result.setRange(0, ctLen, _ioView!);
    }
    return result;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _bindings.zeroMemory(_keyBuf.cast<Void>(), 32);
    _bindings.zeroMemory(_nonceBuf.cast<Void>(), 12);
    _bindings.zeroMemory(_tagBuf.cast<Void>(), 16);
    calloc.free(_keyBuf);
    calloc.free(_nonceBuf);
    calloc.free(_tagBuf);
    _keyBuf = nullptr;
    _nonceBuf = nullptr;
    _tagBuf = nullptr;

    if (_aadBuf != nullptr) {
      _bindings.zeroMemory(_aadBuf.cast<Void>(), _aadCap);
      calloc.free(_aadBuf);
      _aadBuf = nullptr;
      _aadCap = 0;
      _aadView = null;
    }
    if (_ioBuf != nullptr) {
      _bindings.zeroMemory(_ioBuf.cast<Void>(), _ioCap);
      calloc.free(_ioBuf);
      _ioBuf = nullptr;
      _ioCap = 0;
      _ioView = null;
    }
  }
}
