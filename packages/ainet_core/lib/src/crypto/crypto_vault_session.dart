import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;

import '../protocol/constants.dart';
import 'aead_backend.dart';
import 'hkdf.dart';
import 'memory_zeroize.dart';
import 'replay_guard.dart';
import 'x25519.dart';

const String kCryptoProtocolMagic = 'CST_ECDH_V2';
const List<int> kCryptoMagicBytes = <int>[
  0x43, 0x53, 0x54, 0x5F, 0x45, 0x43, 0x44, 0x48, 0x5F, 0x56, 0x32,
];
const String kCtxClientTx = 'cst-client-tx';
const String kCtxHostTx = 'cst-host-tx';
const String kMutualInitPrefix = 'INIT_ECDH_VAULT_M:';
const String kMutualHostChalPrefix = 'CST_HOST_CHAL_M:';
const int kCryptoKeySize = 32;
const int kCryptoNonceSize = 12;
const int kCryptoTagSize = 16;
const int kAeadOverhead = kCryptoNonceSize + kCryptoTagSize;
const int kCryptoSaltSize = 16;

enum CryptoRole { host, client }

/// Bidirectional zero-trust X25519 + HKDF-SHA256 + ChaCha20-Poly1305 session engine
/// supporting both Host Daemon (`CryptoRole.host`) and Client (`CryptoRole.client`).
class CryptoVaultSession {
  final CryptoRole role;
  final Uint8List _pskBytes;
  final AeadBackend _aead;
  final bool _ownsAead;
  final int epoch;
  final SlidingWindowReplayGuard replayGuard;

  Uint8List? _kSend;
  Uint8List? _kRecv;
  bool _isEstablished = false;
  bool _closed = false;
  int _txSeq = 0;

  late final Uint8List _localPrivKey;
  late final Uint8List _localPubKey;
  late final Uint8List _localNonce;
  late final Uint8List _mutualClientChallenge;

  bool get isEstablished => _isEstablished;
  bool get isClosed => _closed;
  int get txSeq => _txSeq;
  Uint8List get localPublicKey => Uint8List.fromList(_localPubKey);
  Uint8List get localNonce => Uint8List.fromList(_localNonce);

  CryptoVaultSession({
    required this.role,
    required String preSharedKey,
    AeadBackend? aeadBackend,
    this.epoch = 0,
    int replayWindowSize = 128,
    Random? random,
  })  : _pskBytes = Uint8List.fromList(utf8.encode(preSharedKey.trim())),
        _aead = aeadBackend ?? PureDartChaCha20Poly1305Backend(),
        _ownsAead = aeadBackend == null,
        replayGuard = SlidingWindowReplayGuard(windowSize: replayWindowSize) {
    if (_pskBytes.isEmpty) {
      throw ArgumentError('preSharedKey cannot be empty');
    }
    final Random rnd = random ?? Random.secure();
    final ({Uint8List privateKey, Uint8List publicKey}) kp =
        X25519.generateKeyPair(rnd);
    _localPrivKey = kp.privateKey;
    _localPubKey = kp.publicKey;
    _localNonce = Uint8List(kCryptoSaltSize);
    _mutualClientChallenge = Uint8List(kCryptoSaltSize);
    for (int i = 0; i < kCryptoSaltSize; i++) {
      _localNonce[i] = rnd.nextInt(256);
      _mutualClientChallenge[i] = rnd.nextInt(256);
    }
  }

  /// Client: builds 34-byte mutual-auth vault initiation (`INIT_ECDH_VAULT_M:` + 16B challenge).
  Uint8List buildMutualInitPayload() {
    if (role != CryptoRole.client) {
      throw StateError('buildMutualInitPayload is only valid for client role');
    }
    final List<int> prefix = utf8.encode(kMutualInitPrefix);
    final Uint8List out = Uint8List(prefix.length + kCryptoSaltSize);
    out.setRange(0, prefix.length, prefix);
    out.setRange(prefix.length, out.length, _mutualClientChallenge);
    return out;
  }

  /// Host: creates 59-byte handshake challenge `[11B MAGIC][32B HOST_PUB][16B N2]`.
  Uint8List createHostChallenge() {
    if (_closed) throw StateError('CryptoVaultSession has been closed');
    if (role != CryptoRole.host) {
      throw StateError('createHostChallenge is only valid for host role');
    }
    final Uint8List out = Uint8List(59);
    out.setRange(0, 11, kCryptoMagicBytes);
    out.setRange(11, 43, _localPubKey);
    out.setRange(43, 59, _localNonce);
    return out;
  }

  /// Host: creates 91-byte mutual-auth challenge `[59B core][32B HMAC]`.
  Uint8List createMutualHostChallenge(Uint8List clientChallenge16) {
    if (clientChallenge16.length != kCryptoSaltSize) {
      throw ArgumentError.value(
        clientChallenge16.length,
        'clientChallenge16',
        'Must be 16 bytes',
      );
    }
    final Uint8List core59 = createHostChallenge();
    final List<int> prefix = utf8.encode(kMutualHostChalPrefix);
    final Uint8List msg =
        Uint8List(prefix.length + clientChallenge16.length + core59.length);
    try {
      msg.setRange(0, prefix.length, prefix);
      msg.setRange(
        prefix.length,
        prefix.length + clientChallenge16.length,
        clientChallenge16,
      );
      msg.setRange(prefix.length + clientChallenge16.length, msg.length, core59);

      final crypto_pkg.Hmac hmac =
          crypto_pkg.Hmac(crypto_pkg.sha256, _pskBytes);
      final List<int> mac = hmac.convert(msg).bytes;

      final Uint8List out = Uint8List(91);
      out.setRange(0, 59, core59);
      out.setRange(59, 91, mac);
      return out;
    } finally {
      zeroBytes(msg);
    }
  }

  /// Client: verifies 91-byte mutual host challenge and returns 80-byte response.
  Uint8List? processMutualHostChallenge(Uint8List hostChallengePayload) {
    if (_closed || _isEstablished || role != CryptoRole.client) return null;
    if (hostChallengePayload.length != 91) return null;
    final Uint8List core59 = Uint8List.sublistView(hostChallengePayload, 0, 59);
    final Uint8List hostMac =
        Uint8List.sublistView(hostChallengePayload, 59, 91);

    final List<int> prefix = utf8.encode(kMutualHostChalPrefix);
    final Uint8List msg =
        Uint8List(prefix.length + _mutualClientChallenge.length + 59);
    try {
      msg.setRange(0, prefix.length, prefix);
      msg.setRange(
        prefix.length,
        prefix.length + _mutualClientChallenge.length,
        _mutualClientChallenge,
      );
      msg.setRange(
        prefix.length + _mutualClientChallenge.length,
        msg.length,
        core59,
      );
      final crypto_pkg.Hmac hmac =
          crypto_pkg.Hmac(crypto_pkg.sha256, _pskBytes);
      final Uint8List expectedMac = Uint8List.fromList(hmac.convert(msg).bytes);
      final bool valid = constantTimeEquals(hostMac, expectedMac);
      zeroBytes(expectedMac);
      if (!valid) return null;
    } finally {
      zeroBytes(msg);
    }
    return processHostChallenge(core59);
  }

  /// Client: processes 59-byte host challenge and returns 80-byte response.
  Uint8List? processHostChallenge(Uint8List hostChallengePayload) {
    if (_closed || _isEstablished || role != CryptoRole.client) return null;
    if (hostChallengePayload.length != 59) return null;

    final Uint8List magic = Uint8List.sublistView(hostChallengePayload, 0, 11);
    if (!constantTimeEquals(magic, kCryptoMagicBytes)) return null;

    final Uint8List hostPub =
        Uint8List.sublistView(hostChallengePayload, 11, 43);
    final Uint8List hostNonceN2 =
        Uint8List.sublistView(hostChallengePayload, 43, 59);

    final Uint8List sharedSecret = X25519.scalarMult(_localPrivKey, hostPub);
    final Uint8List proofBuf = Uint8List(107);
    final Uint8List salt = Uint8List(32);
    try {
      if (X25519.isAllZero(sharedSecret)) return null;

      proofBuf.setRange(0, 11, kCryptoMagicBytes);
      proofBuf.setRange(11, 43, hostPub);
      proofBuf.setRange(43, 75, _localPubKey);
      proofBuf.setRange(75, 91, _localNonce);
      proofBuf.setRange(91, 107, hostNonceN2);

      final crypto_pkg.Hmac hmac =
          crypto_pkg.Hmac(crypto_pkg.sha256, _pskBytes);
      final List<int> hmacDigest = hmac.convert(proofBuf).bytes;

      salt.setRange(0, 16, _localNonce);
      salt.setRange(16, 32, hostNonceN2);

      _kSend = hkdfExtractAndExpand(
        salt,
        sharedSecret,
        utf8.encode(kCtxClientTx),
        kCryptoKeySize,
      );
      _kRecv = hkdfExtractAndExpand(
        salt,
        sharedSecret,
        utf8.encode(kCtxHostTx),
        kCryptoKeySize,
      );
      _isEstablished = true;
      zeroBytes(_localPrivKey);

      final Uint8List resp = Uint8List(80);
      resp.setRange(0, 32, _localPubKey);
      resp.setRange(32, 48, _localNonce);
      resp.setRange(48, 80, hmacDigest);
      return resp;
    } finally {
      zeroBytes(sharedSecret);
      zeroBytes(proofBuf);
      zeroBytes(salt);
    }
  }

  /// Host: verifies 80-byte client handshake response and establishes twin directional keys.
  bool completeHostHandshake(Uint8List clientPayload) {
    if (_closed || _isEstablished || role != CryptoRole.host) return false;
    if (clientPayload.length != 80) return false;

    final Uint8List clientPub = Uint8List.sublistView(clientPayload, 0, 32);
    final Uint8List clientN1 = Uint8List.sublistView(clientPayload, 32, 48);
    final Uint8List clientHmac = Uint8List.sublistView(clientPayload, 48, 80);

    final Uint8List proofBuf = Uint8List(107);
    final Uint8List salt = Uint8List(32);
    Uint8List? sharedSecret;
    try {
      proofBuf.setRange(0, 11, kCryptoMagicBytes);
      proofBuf.setRange(11, 43, _localPubKey);
      proofBuf.setRange(43, 75, clientPub);
      proofBuf.setRange(75, 91, clientN1);
      proofBuf.setRange(91, 107, _localNonce);

      final crypto_pkg.Hmac hmac =
          crypto_pkg.Hmac(crypto_pkg.sha256, _pskBytes);
      final Uint8List expectedHmac =
          Uint8List.fromList(hmac.convert(proofBuf).bytes);
      final bool macValid = constantTimeEquals(clientHmac, expectedHmac);
      zeroBytes(expectedHmac);
      if (!macValid) return false;

      sharedSecret = X25519.scalarMult(_localPrivKey, clientPub);
      if (X25519.isAllZero(sharedSecret)) return false;

      salt.setRange(0, 16, clientN1);
      salt.setRange(16, 32, _localNonce);

      _kSend = hkdfExtractAndExpand(
        salt,
        sharedSecret,
        utf8.encode(kCtxHostTx),
        kCryptoKeySize,
      );
      _kRecv = hkdfExtractAndExpand(
        salt,
        sharedSecret,
        utf8.encode(kCtxClientTx),
        kCryptoKeySize,
      );
      _isEstablished = true;
      zeroBytes(_localPrivKey);
      return true;
    } finally {
      if (sharedSecret != null) zeroBytes(sharedSecret);
      zeroBytes(proofBuf);
      zeroBytes(salt);
    }
  }

  int _nextTxSeq(int? forcedSeq) {
    if (forcedSeq != null) {
      if (forcedSeq <= 0 || forcedSeq <= _txSeq) {
        throw ArgumentError(
          'forcedSeq ($forcedSeq) must advance strictly beyond current txSeq ($_txSeq)',
        );
      }
      _txSeq = forcedSeq;
    } else {
      if (_txSeq >= 0x7FFFFFFFFFFFFFFE) {
        throw StateError('AEAD 64-bit nonce sequence exhausted; rekey required.');
      }
      _txSeq++;
    }
    return _txSeq;
  }

  static void _writeNonce(Uint8List dst, int offset, int epoch, int seq) {
    dst[offset] = (epoch >>> 24) & 0xFF;
    dst[offset + 1] = (epoch >>> 16) & 0xFF;
    dst[offset + 2] = (epoch >>> 8) & 0xFF;
    dst[offset + 3] = epoch & 0xFF;
    dst[offset + 4] = (seq >>> 56) & 0xFF;
    dst[offset + 5] = (seq >>> 48) & 0xFF;
    dst[offset + 6] = (seq >>> 40) & 0xFF;
    dst[offset + 7] = (seq >>> 32) & 0xFF;
    dst[offset + 8] = (seq >>> 24) & 0xFF;
    dst[offset + 9] = (seq >>> 16) & 0xFF;
    dst[offset + 10] = (seq >>> 8) & 0xFF;
    dst[offset + 11] = seq & 0xFF;
  }

  /// Encrypts [plaintext] into `[12B nonce][ciphertext][16B tag]`.
  ({Uint8List framedPayload, int seq}) encryptFrame(
    Uint8List plaintext, {
    Uint8List? aad,
    int? forcedSeq,
  }) {
    if (_closed || !_isEstablished || _kSend == null) {
      throw StateError('CryptoVaultSession is not established or closed');
    }
    if (plaintext.length + kAeadOverhead > kMaxPayloadSize) {
      throw RangeError.range(
        plaintext.length,
        0,
        kMaxPayloadSize - kAeadOverhead,
        'plaintext.length',
        'Plaintext + AEAD overhead ($kAeadOverhead B) exceeds kMaxPayloadSize ($kMaxPayloadSize B)',
      );
    }
    final int seq = _nextTxSeq(forcedSeq);
    final Uint8List out = Uint8List(plaintext.length + kAeadOverhead);
    _writeNonce(out, 0, epoch, seq);
    final Uint8List nonceView = Uint8List.sublistView(out, 0, kCryptoNonceSize);
    _aead.encryptInto(_kSend!, nonceView, plaintext, out, kCryptoNonceSize, aad: aad);
    return (framedPayload: out, seq: seq);
  }

  /// Builds a complete canonical 12B-prefixed wire packet with AEAD flag `0x02`.
  Uint8List encryptWirePacket(
    int opcode,
    Uint8List plaintext, {
    int extraFlags = 0,
    int? forcedSeq,
  }) =>
      encryptWirePacketWithHeaderSeq(
        opcode,
        plaintext,
        extraFlags: extraFlags,
        forcedVaultSeq: forcedSeq,
      );

  /// Builds a complete canonical 12B-prefixed wire packet with an explicit
  /// outer header `seq` (or the vault `txSeq` when `headerSeq <= 0`) in a
  /// single allocation.
  Uint8List encryptWirePacketWithHeaderSeq(
    int opcode,
    Uint8List plaintext, {
    int extraFlags = 0,
    int headerSeq = 0,
    int? forcedVaultSeq,
  }) {
    if (_closed || !_isEstablished || _kSend == null) {
      throw StateError('CryptoVaultSession is not established or closed');
    }
    if (plaintext.length + kAeadOverhead > kMaxPayloadSize) {
      throw RangeError.range(
        plaintext.length,
        0,
        kMaxPayloadSize - kAeadOverhead,
        'plaintext.length',
        'Plaintext + AEAD overhead ($kAeadOverhead B) exceeds kMaxPayloadSize ($kMaxPayloadSize B)',
      );
    }
    final int seq = _nextTxSeq(forcedVaultSeq);
    final int outHdrSeq = headerSeq > 0 ? headerSeq : seq;
    final int wireLen = plaintext.length + kAeadOverhead;
    final Uint8List out = Uint8List(kHeaderSize + wireLen);
    _writeWireHeaderAndNonce(
      out,
      opcode: opcode,
      flags: (ProtocolFlags.encrypted | extraFlags) & 0xFF,
      headerSeq: outHdrSeq,
      wireLen: wireLen,
      nonceSeq: seq,
    );

    final Uint8List hdrAad = Uint8List.sublistView(out, 0, kHeaderSize);
    final Uint8List nonceView =
        Uint8List.sublistView(out, kHeaderSize, kHeaderSize + kCryptoNonceSize);
    _aead.encryptInto(
      _kSend!,
      nonceView,
      plaintext,
      out,
      kHeaderSize + kCryptoNonceSize,
      aad: hdrAad,
    );
    return out;
  }

  /// Builds a complete canonical 12B-prefixed encrypted wire packet from
  /// `(prefix, payload)` (e.g., 18-byte `FrameEnvelope` + encoded media bytes)
  /// without allocating an intermediate concatenated plaintext buffer.
  Uint8List encryptWirePacketParts(
    int opcode,
    Uint8List prefix,
    Uint8List payload, {
    int extraFlags = 0,
    int headerSeq = 0,
    int? forcedVaultSeq,
  }) {
    if (_closed || !_isEstablished || _kSend == null) {
      throw StateError('CryptoVaultSession is not established or closed');
    }
    final int totalPtLen = prefix.length + payload.length;
    if (totalPtLen + kAeadOverhead > kMaxPayloadSize) {
      throw RangeError.range(
        totalPtLen,
        0,
        kMaxPayloadSize - kAeadOverhead,
        'totalPtLen',
        'Combined plaintext + AEAD overhead ($kAeadOverhead B) exceeds kMaxPayloadSize ($kMaxPayloadSize B)',
      );
    }
    final int seq = _nextTxSeq(forcedVaultSeq);
    final int outHdrSeq = headerSeq > 0 ? headerSeq : seq;
    final int wireLen = totalPtLen + kAeadOverhead;
    final Uint8List out = Uint8List(kHeaderSize + wireLen);
    _writeWireHeaderAndNonce(
      out,
      opcode: opcode,
      flags: (ProtocolFlags.encrypted | extraFlags) & 0xFF,
      headerSeq: outHdrSeq,
      wireLen: wireLen,
      nonceSeq: seq,
    );

    final Uint8List hdrAad = Uint8List.sublistView(out, 0, kHeaderSize);
    final Uint8List nonceView =
        Uint8List.sublistView(out, kHeaderSize, kHeaderSize + kCryptoNonceSize);
    final AeadBackend backend = _aead;
    if (backend is ScatterAeadBackend) {
      backend.encryptPartsInto(
        _kSend!,
        nonceView,
        prefix,
        payload,
        out,
        kHeaderSize + kCryptoNonceSize,
        aad: hdrAad,
      );
    } else {
      final Uint8List combined = Uint8List(totalPtLen);
      combined.setRange(0, prefix.length, prefix);
      combined.setRange(prefix.length, totalPtLen, payload);
      backend.encryptInto(
        _kSend!,
        nonceView,
        combined,
        out,
        kHeaderSize + kCryptoNonceSize,
        aad: hdrAad,
      );
    }
    return out;
  }

  void _writeWireHeaderAndNonce(
    Uint8List out, {
    required int opcode,
    required int flags,
    required int headerSeq,
    required int wireLen,
    required int nonceSeq,
  }) {
    out[0] = kMagicByte0;
    out[1] = kMagicByte1;
    out[2] = opcode & 0xFF;
    out[3] = flags & 0xFF;
    out[4] = (headerSeq >>> 24) & 0xFF;
    out[5] = (headerSeq >>> 16) & 0xFF;
    out[6] = (headerSeq >>> 8) & 0xFF;
    out[7] = headerSeq & 0xFF;
    out[8] = (wireLen >>> 24) & 0xFF;
    out[9] = (wireLen >>> 16) & 0xFF;
    out[10] = (wireLen >>> 8) & 0xFF;
    out[11] = wireLen & 0xFF;
    _writeNonce(out, kHeaderSize, epoch, nonceSeq);
  }

  /// Decrypts `[12B nonce][ciphertext][16B tag]`, checking epoch, replay window, and AEAD tag.
  ({Uint8List plaintext, int seq})? decryptFrame(
    Uint8List framedPayload, {
    Uint8List? aad,
  }) {
    if (_closed || !_isEstablished || _kRecv == null) return null;
    if (framedPayload.length < kCryptoNonceSize + kCryptoTagSize) return null;

    final Uint8List nonce = Uint8List.sublistView(framedPayload, 0, kCryptoNonceSize);
    final NonceEpochSeq? parsed =
        parseAndValidateNonceEpoch(nonce, expectedEpoch: epoch);
    if (parsed == null) return null;

    if (!replayGuard.canAccept(parsed.seq)) return null;

    final Uint8List ctAndTag =
        Uint8List.sublistView(framedPayload, kCryptoNonceSize);
    final Uint8List? pt = _aead.decrypt(_kRecv!, nonce, ctAndTag, aad: aad);
    if (pt == null) return null;

    if (!replayGuard.validateAndUpdate(parsed.seq)) return null;
    return (plaintext: pt, seq: parsed.seq);
  }

  /// Decrypts a full 12-byte-prefixed binary wire frame requiring AEAD flag `0x02`.
  ///
  /// Exposes both the outer 12-byte header sequence ([headerSeq]) and the
  /// authenticated AEAD nonce sequence ([nonceSeq], also aliased as [seq]) so
  /// `OP_FRAME_ACK` / echo paths never drift from nonce sequence counters.
  ({
    Uint8List plaintext,
    int opcode,
    int flags,
    int seq,
    int headerSeq,
    int nonceSeq,
  })? decryptWirePacket(
    Uint8List rawWireFrame,
  ) {
    if (rawWireFrame.length < kHeaderSize + kAeadOverhead) {
      return null;
    }
    if (rawWireFrame[0] != kMagicByte0 || rawWireFrame[1] != kMagicByte1) {
      return null;
    }
    final int flags = rawWireFrame[3];
    if ((flags & ProtocolFlags.encrypted) == 0) return null;

    final ByteData hdr = ByteData.sublistView(rawWireFrame);
    final int headerSeq = hdr.getUint32(4, Endian.big);
    final int wireLen = hdr.getUint32(8, Endian.big);
    if (wireLen > kMaxPayloadSize || rawWireFrame.length != kHeaderSize + wireLen) {
      return null;
    }

    final Uint8List aad = Uint8List.sublistView(rawWireFrame, 0, kHeaderSize);
    final Uint8List payload = Uint8List.sublistView(rawWireFrame, kHeaderSize);
    final ({Uint8List plaintext, int seq})? dec = decryptFrame(payload, aad: aad);
    if (dec == null) return null;

    return (
      plaintext: dec.plaintext,
      opcode: rawWireFrame[2],
      flags: flags,
      seq: dec.seq,
      headerSeq: headerSeq,
      nonceSeq: dec.seq,
    );
  }

  /// Returns a fresh 32-byte copy of the inbound decryption key for isolate workers.
  Uint8List? copyRecvKey() {
    if (_closed || !_isEstablished || _kRecv == null) return null;
    return Uint8List.fromList(_kRecv!);
  }

  /// Returns a fresh 32-byte copy of the outbound encryption key.
  Uint8List? copySendKey() {
    if (_closed || !_isEstablished || _kSend == null) return null;
    return Uint8List.fromList(_kSend!);
  }

  /// Zeroizes all cryptographic key material and permanently seals this session.
  void close() {
    _closed = true;
    _isEstablished = false;
    zeroBytes(_pskBytes);
    zeroBytes(_localPrivKey);
    zeroBytes(_localNonce);
    zeroBytes(_mutualClientChallenge);
    if (_kSend != null) {
      zeroBytes(_kSend!);
      _kSend = null;
    }
    if (_kRecv != null) {
      zeroBytes(_kRecv!);
      _kRecv = null;
    }
    if (_ownsAead) {
      _aead.dispose();
    }
  }

  void dispose() => close();
}
