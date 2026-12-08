/// Native SIMD ChaCha20-Poly1305 [AeadBackend] backed by `ainet_native.dll`.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart' show AeadBackend;
import 'package:ffi/ffi.dart';

import '../native/native_api.dart';
import 'ainet_native_bindings.dart';

/// Wires `ainet_chacha20_poly1305_encrypt` / `_decrypt` + `ainet_zero_memory`
/// as an [AeadBackend] for `ainet_core`'s `CryptoVaultSession`.
///
/// Reuses native heap buffers across calls to avoid per-packet malloc/free churn
/// during 60fps video streaming, scrubbing key/data buffers with `ainet_zero_memory`
/// on [dispose].
class NativeAeadBackend implements AeadBackend {
  NativeAeadBackend(this._bindings);

  final AinetNativeBindings _bindings;
  bool _disposed = false;

  Pointer<Uint8> _keyBuf = calloc<Uint8>(32);
  Pointer<Uint8> _nonceBuf = calloc<Uint8>(12);
  Pointer<Uint8> _tagBuf = calloc<Uint8>(16);

  Pointer<Uint8> _aadBuf = nullptr;
  int _aadCap = 0;

  Pointer<Uint8> _inBuf = nullptr;
  int _inCap = 0;

  Pointer<Uint8> _outBuf = nullptr;
  int _outCap = 0;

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
    }
    if (dataLen > _inCap) {
      if (_inBuf != nullptr) {
        _bindings.zeroMemory(_inBuf.cast<Void>(), _inCap);
        calloc.free(_inBuf);
      }
      _inCap = dataLen < 4096 ? 4096 : dataLen;
      _inBuf = calloc<Uint8>(_inCap);
    }
    if (dataLen > _outCap) {
      if (_outBuf != nullptr) {
        _bindings.zeroMemory(_outBuf.cast<Void>(), _outCap);
        calloc.free(_outBuf);
      }
      _outCap = dataLen < 4096 ? 4096 : dataLen;
      _outBuf = calloc<Uint8>(_outCap);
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

    _keyBuf.asTypedList(32).setAll(0, key);
    _nonceBuf.asTypedList(12).setAll(0, nonce);
    if (aadLen > 0) {
      _aadBuf.asTypedList(aadLen).setAll(0, aad!);
    }
    if (ptLen > 0) {
      _inBuf.asTypedList(ptLen).setAll(0, plaintext);
    }

    final int st = _bindings.chacha20Poly1305Encrypt(
      _keyBuf,
      _nonceBuf,
      aadLen > 0 ? _aadBuf : nullptr,
      aadLen,
      ptLen > 0 ? _inBuf : nullptr,
      ptLen,
      ptLen > 0 ? _outBuf : nullptr,
      _tagBuf,
    );

    // Immediately scrub key material from native scratch.
    _bindings.zeroMemory(_keyBuf.cast<Void>(), 32);

    if (st != NativeStatus.ok) {
      throw NativeException(st, 'Native ChaCha20-Poly1305 encrypt failed ($st)');
    }

    if (ptLen > 0) {
      out.setRange(outOffset, outOffset + ptLen, _outBuf.asTypedList(ptLen));
    }
    out.setRange(outOffset + ptLen, outOffset + ptLen + 16, _tagBuf.asTypedList(16));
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

    _keyBuf.asTypedList(32).setAll(0, key);
    _nonceBuf.asTypedList(12).setAll(0, nonce);
    if (aadLen > 0) {
      _aadBuf.asTypedList(aadLen).setAll(0, aad!);
    }
    if (ctLen > 0) {
      _inBuf.asTypedList(ctLen).setRange(0, ctLen, ciphertextAndTag);
    }
    _tagBuf.asTypedList(16).setRange(0, 16, ciphertextAndTag, ctLen);

    final int st = _bindings.chacha20Poly1305Decrypt(
      _keyBuf,
      _nonceBuf,
      aadLen > 0 ? _aadBuf : nullptr,
      aadLen,
      ctLen > 0 ? _inBuf : nullptr,
      ctLen,
      _tagBuf,
      ctLen > 0 ? _outBuf : nullptr,
    );

    _bindings.zeroMemory(_keyBuf.cast<Void>(), 32);

    if (st != NativeStatus.ok) {
      if (ctLen > 0) {
        _bindings.zeroMemory(_outBuf.cast<Void>(), ctLen);
      }
      return null;
    }

    final Uint8List result = Uint8List(ctLen);
    if (ctLen > 0) {
      result.setRange(0, ctLen, _outBuf.asTypedList(ctLen));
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
    }
    if (_inBuf != nullptr) {
      _bindings.zeroMemory(_inBuf.cast<Void>(), _inCap);
      calloc.free(_inBuf);
      _inBuf = nullptr;
      _inCap = 0;
    }
    if (_outBuf != nullptr) {
      _bindings.zeroMemory(_outBuf.cast<Void>(), _outCap);
      calloc.free(_outBuf);
      _outBuf = nullptr;
      _outCap = 0;
    }
  }
}
