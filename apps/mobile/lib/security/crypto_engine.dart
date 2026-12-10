/// Mobile adapter over the shared [ainet_core] cryptographic primitives.
///
/// Constant-time 16-limb X25519 (RFC 7748), HKDF-SHA256 (RFC 5869),
/// ChaCha20-Poly1305 AEAD (RFC 8439), sliding-window anti-replay (RFC 6479),
/// zeroization, and bidirectional session primitives all live in
/// `package:ainet_core/crypto.dart`.
library;

import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart'
    show ProtocolFlags, kHeaderSize, kMagicByte0, kMagicByte1;
import 'package:crypto/crypto.dart' as crypto_pkg;

export 'package:ainet_core/crypto.dart'
    show
        AeadBackend,
        ChaCha20Poly1305,
        ChaCha20Poly1305Cipher,
        CryptoRole,
        CryptoVaultSession,
        PureDartChaCha20Poly1305Backend,
        SlidingWindowReplayGuard,
        X25519,
        constantTimeEquals,
        hkdfExpand,
        hkdfExpandAndExtract,
        hkdfExtract,
        hkdfExtractAndExpand,
        kCtxClientTx,
        kCtxHostTx,
        parseAndValidateNonceEpoch,
        zeroBytes,
        zeroize;

const String kProtocolMagic = kCryptoProtocolMagic;
const List<int> kMagicBytes = kCryptoMagicBytes;
const int kKeySize = kCryptoKeySize;
const int kNonceSize = kCryptoNonceSize;
const int kTagSize = kCryptoTagSize;
const int kSaltSize = kCryptoSaltSize;
const int kWindowSize = 128;

const String _kMutualInitPrefix = 'INIT_ECDH_VAULT_M:';
const String _kMutualHostChalPrefix = 'CST_HOST_CHAL_M:';

({
  Uint8List priv,
  Uint8List pub,
  Uint8List nonce,
  Uint8List clientChallenge,
}) _generateClientHandshakeMaterialsIsolate(int _) {
  final Random rnd = Random.secure();
  final kp = X25519.generateKeyPair(rnd);
  final Uint8List nonce = Uint8List(kCryptoSaltSize);
  final Uint8List chal = Uint8List(kCryptoSaltSize);
  for (int i = 0; i < kCryptoSaltSize; i++) {
    nonce[i] = rnd.nextInt(256);
    chal[i] = rnd.nextInt(256);
  }
  return (
    priv: kp.privateKey,
    pub: kp.publicKey,
    nonce: nonce,
    clientChallenge: chal,
  );
}

({
  Uint8List resp80,
  Uint8List kSend,
  Uint8List kRecv,
})? _completeMutualHandshakeIsolate(
  ({
    TransferableTypedData pskTtd,
    TransferableTypedData privTtd,
    TransferableTypedData pubTtd,
    TransferableTypedData nonceTtd,
    TransferableTypedData chalTtd,
    TransferableTypedData hostChalTtd,
  }) args,
) {
  final Uint8List pskBytes = args.pskTtd.materialize().asUint8List();
  final Uint8List localPriv = args.privTtd.materialize().asUint8List();
  final Uint8List localPub = args.pubTtd.materialize().asUint8List();
  final Uint8List localNonce = args.nonceTtd.materialize().asUint8List();
  final Uint8List clientChal = args.chalTtd.materialize().asUint8List();
  final Uint8List hostChal = args.hostChalTtd.materialize().asUint8List();

  try {
    if (hostChal.length != 91) return null;
    final Uint8List core59 = Uint8List.sublistView(hostChal, 0, 59);
    final Uint8List hostMac = Uint8List.sublistView(hostChal, 59, 91);

    final List<int> prefix = utf8.encode(_kMutualHostChalPrefix);
    final Uint8List msg = Uint8List(prefix.length + clientChal.length + 59);
    try {
      msg.setRange(0, prefix.length, prefix);
      msg.setRange(prefix.length, prefix.length + clientChal.length, clientChal);
      msg.setRange(prefix.length + clientChal.length, msg.length, core59);
      final crypto_pkg.Hmac hmac = crypto_pkg.Hmac(crypto_pkg.sha256, pskBytes);
      final Uint8List expectedMac = Uint8List.fromList(hmac.convert(msg).bytes);
      final bool valid = constantTimeEquals(hostMac, expectedMac);
      zeroBytes(expectedMac);
      if (!valid) return null;
    } finally {
      zeroBytes(msg);
    }

    final Uint8List magic = Uint8List.sublistView(core59, 0, 11);
    if (!constantTimeEquals(magic, kCryptoMagicBytes)) return null;

    final Uint8List hostPub = Uint8List.sublistView(core59, 11, 43);
    final Uint8List hostNonceN2 = Uint8List.sublistView(core59, 43, 59);

    final Uint8List sharedSecret = X25519.scalarMult(localPriv, hostPub);
    final Uint8List proofBuf = Uint8List(107);
    final Uint8List salt = Uint8List(32);
    try {
      if (X25519.isAllZero(sharedSecret)) return null;

      proofBuf.setRange(0, 11, kCryptoMagicBytes);
      proofBuf.setRange(11, 43, hostPub);
      proofBuf.setRange(43, 75, localPub);
      proofBuf.setRange(75, 91, localNonce);
      proofBuf.setRange(91, 107, hostNonceN2);

      final crypto_pkg.Hmac hmac = crypto_pkg.Hmac(crypto_pkg.sha256, pskBytes);
      final List<int> hmacDigest = hmac.convert(proofBuf).bytes;

      salt.setRange(0, 16, localNonce);
      salt.setRange(16, 32, hostNonceN2);

      final Uint8List kSend = hkdfExtractAndExpand(
        salt,
        sharedSecret,
        utf8.encode(kCtxClientTx),
        kCryptoKeySize,
      );
      final Uint8List kRecv = hkdfExtractAndExpand(
        salt,
        sharedSecret,
        utf8.encode(kCtxHostTx),
        kCryptoKeySize,
      );

      final Uint8List resp = Uint8List(80);
      resp.setRange(0, 32, localPub);
      resp.setRange(32, 48, localNonce);
      resp.setRange(48, 80, hmacDigest);
      return (resp80: resp, kSend: kSend, kRecv: kRecv);
    } finally {
      zeroBytes(sharedSecret);
      zeroBytes(proofBuf);
      zeroBytes(salt);
    }
  } finally {
    zeroBytes(pskBytes);
    zeroBytes(localPriv);
  }
}

/// Runs X25519 ephemeral keygen + scalar multiplication + HKDF off the UI isolate
/// for PIN pairing.
Future<({Uint8List cliPub, Uint8List pairKey})?> derivePairingKeysOffIsolate({
  required Uint8List cliPriv,
  required Uint8List cliPub,
  required Uint8List srvPub,
  required Uint8List cliNonce,
  required Uint8List srvNonce,
}) {
  final TransferableTypedData privTtd =
      TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(cliPriv)]);
  final TransferableTypedData pubTtd =
      TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(cliPub)]);
  final TransferableTypedData srvPubTtd =
      TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(srvPub)]);
  final TransferableTypedData cliNonceTtd =
      TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(cliNonce)]);
  final TransferableTypedData srvNonceTtd =
      TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(srvNonce)]);

  return Isolate.run(() {
    final Uint8List priv = privTtd.materialize().asUint8List();
    final Uint8List pub = pubTtd.materialize().asUint8List();
    final Uint8List sPub = srvPubTtd.materialize().asUint8List();
    final Uint8List cN = cliNonceTtd.materialize().asUint8List();
    final Uint8List sN = srvNonceTtd.materialize().asUint8List();
    final Uint8List shared = X25519.scalarMult(priv, sPub);
    final Uint8List salt = Uint8List(32);
    try {
      zeroize(priv);
      if (X25519.isAllZero(shared)) return null;
      salt.setRange(0, 16, cN);
      salt.setRange(16, 32, sN);
      final Uint8List pairKey = hkdfExpandAndExtract(
        salt,
        shared,
        Uint8List.fromList(utf8.encode('CST_PAIR_WRAP_V1')),
        kKeySize,
      );
      return (cliPub: pub, pairKey: pairKey);
    } finally {
      zeroize(shared);
      zeroize(salt);
    }
  });
}

/// Runs X25519 ephemeral keypair generation off the UI isolate.
Future<({Uint8List privateKey, Uint8List publicKey})>
    generateX25519KeyPairOffIsolate() {
  return Isolate.run(() => X25519.generateKeyPair(Random.secure()));
}

/// Client-side cryptographic session adapter backed by [CryptoVaultSession]
/// (or off-UI-isolate X25519 handshake state when constructed via [createAsync]).
class CryptoEngine {
  final String preSharedKey;
  final CryptoVaultSession? _session;

  // Off-UI-isolate handshake state (used when constructed via createAsync).
  final Uint8List? _pskBytes;
  final Uint8List? _localPriv;
  final Uint8List? _localPub;
  final Uint8List? _localNonce;
  final Uint8List? _mutualClientChal;
  final SlidingWindowReplayGuard? _replayGuard;
  final PureDartChaCha20Poly1305Backend? _aead;
  Uint8List? _kSend;
  Uint8List? _kRecv;
  bool _established = false;
  bool _closed = false;
  int _txSeq = 0;

  bool get isEstablished => _session?.isEstablished ?? _established;

  CryptoEngine({required this.preSharedKey})
      : _session = CryptoVaultSession(
          role: CryptoRole.client,
          preSharedKey: preSharedKey,
          replayWindowSize: 512,
        ),
        _pskBytes = null,
        _localPriv = null,
        _localPub = null,
        _localNonce = null,
        _mutualClientChal = null,
        _replayGuard = null,
        _aead = null;

  CryptoEngine._asyncInit({
    required this.preSharedKey,
    required Uint8List pskBytes,
    required Uint8List localPriv,
    required Uint8List localPub,
    required Uint8List localNonce,
    required Uint8List mutualClientChal,
  })  : _session = null,
        _pskBytes = pskBytes,
        _localPriv = localPriv,
        _localPub = localPub,
        _localNonce = localNonce,
        _mutualClientChal = mutualClientChal,
        _replayGuard = SlidingWindowReplayGuard(windowSize: 512),
        _aead = PureDartChaCha20Poly1305Backend();

  /// Constructs a [CryptoEngine] with its X25519 keypair generated off the UI isolate.
  static Future<CryptoEngine> createAsync({
    required String preSharedKey,
  }) async {
    final Uint8List psk = Uint8List.fromList(utf8.encode(preSharedKey.trim()));
    if (psk.isEmpty) {
      throw ArgumentError('preSharedKey cannot be empty');
    }
    final mat = await Isolate.run(
      () => _generateClientHandshakeMaterialsIsolate(0),
    );
    return CryptoEngine._asyncInit(
      preSharedKey: preSharedKey,
      pskBytes: psk,
      localPriv: mat.priv,
      localPub: mat.pub,
      localNonce: mat.nonce,
      mutualClientChal: mat.clientChallenge,
    );
  }

  /// Builds 34-byte mutual-auth vault initiation payload (`INIT_ECDH_VAULT_M:` + 16B client challenge).
  Uint8List buildMutualInitPayload() {
    if (_session != null) return _session.buildMutualInitPayload();
    final List<int> prefix = utf8.encode(_kMutualInitPrefix);
    final Uint8List out = Uint8List(prefix.length + kSaltSize);
    out.setRange(0, prefix.length, prefix);
    out.setRange(prefix.length, out.length, _mutualClientChal!);
    return out;
  }

  /// Verifies 91-byte mutual host challenge synchronously.
  Uint8List? processMutualHostChallenge(Uint8List hostChallengePayload) {
    if (_session != null) {
      return _session.processMutualHostChallenge(hostChallengePayload);
    }
    if (_closed || _established) return null;
    final res = _completeMutualHandshakeIsolate((
      pskTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_pskBytes!)]),
      privTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_localPriv!)]),
      pubTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_localPub!)]),
      nonceTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_localNonce!)]),
      chalTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_mutualClientChal!)]),
      hostChalTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(hostChallengePayload)]),
    ));
    if (res == null) return null;
    _kSend = res.kSend;
    _kRecv = res.kRecv;
    _established = true;
    zeroBytes(_localPriv);
    return res.resp80;
  }

  /// Verifies 91-byte mutual host challenge & runs X25519 scalarMult off the UI isolate.
  Future<Uint8List?> processMutualHostChallengeAsync(
    Uint8List hostChallengePayload,
  ) async {
    if (_session != null) {
      final Uint8List copy = Uint8List.fromList(hostChallengePayload);
      return _session.processMutualHostChallenge(copy);
    }
    if (_closed || _established) return null;
    final args = (
      pskTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_pskBytes!)]),
      privTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_localPriv!)]),
      pubTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_localPub!)]),
      nonceTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_localNonce!)]),
      chalTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(_mutualClientChal!)]),
      hostChalTtd: TransferableTypedData.fromList(<TypedData>[Uint8List.fromList(hostChallengePayload)]),
    );
    final res = await Isolate.run(() => _completeMutualHandshakeIsolate(args));
    if (_closed || res == null) {
      if (res != null) {
        zeroBytes(res.kSend);
        zeroBytes(res.kRecv);
      }
      return null;
    }
    _kSend = res.kSend;
    _kRecv = res.kRecv;
    _established = true;
    zeroBytes(_localPriv);
    return res.resp80;
  }

  /// Evaluates 59-byte host handshake challenge and returns 80-byte client response.
  Uint8List? processHostChallenge(Uint8List hostChallengePayload) =>
      _session?.processHostChallenge(hostChallengePayload);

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

  static void _writeNonce(Uint8List dst, int offset, int seq) {
    dst[offset] = 0;
    dst[offset + 1] = 0;
    dst[offset + 2] = 0;
    dst[offset + 3] = 0;
    dst[offset + 4] = (seq >>> 56) & 0xFF;
    dst[offset + 5] = (seq >>> 48) & 0xFF;
    dst[offset + 6] = (seq >>> 40) & 0xFF;
    dst[offset + 7] = (seq >>> 32) & 0xFF;
    dst[offset + 8] = (seq >>> 24) & 0xFF;
    dst[offset + 9] = (seq >>> 16) & 0xFF;
    dst[offset + 10] = (seq >>> 8) & 0xFF;
    dst[offset + 11] = seq & 0xFF;
  }

  /// Encrypts an outgoing payload into `[12B Nonce][Ciphertext][16B Tag]`.
  Uint8List encryptPacket(
    Uint8List plaintext, {
    Uint8List? aad,
    int? forcedSeq,
  }) {
    if (_session != null) {
      return _session
          .encryptFrame(plaintext, aad: aad, forcedSeq: forcedSeq)
          .framedPayload;
    }
    if (_closed || !_established || _kSend == null) {
      throw StateError('CryptoEngine is not established or closed');
    }
    final int seq = _nextTxSeq(forcedSeq);
    final Uint8List out = Uint8List(kNonceSize + plaintext.length + kTagSize);
    _writeNonce(out, 0, seq);
    _aead!.encryptInto(
      _kSend!,
      Uint8List.sublistView(out, 0, kNonceSize),
      plaintext,
      out,
      kNonceSize,
      aad: aad,
    );
    return out;
  }

  /// Builds a complete 12-byte canonical wire packet with AEAD flag `0x02`.
  Uint8List encryptWirePacket(
    int opcode,
    Uint8List plaintext, {
    int? forcedSeq,
  }) {
    if (_session != null) {
      return _session.encryptWirePacket(opcode, plaintext, forcedSeq: forcedSeq);
    }
    if (_closed || !_established || _kSend == null) {
      throw StateError('CryptoEngine is not established or closed');
    }
    final int seq = _nextTxSeq(forcedSeq);
    final int wireLen = kNonceSize + plaintext.length + kTagSize;
    final Uint8List out = Uint8List(kHeaderSize + wireLen);
    out[0] = kMagicByte0;
    out[1] = kMagicByte1;
    out[2] = opcode & 0xFF;
    out[3] = ProtocolFlags.encrypted;
    out[4] = (seq >>> 24) & 0xFF;
    out[5] = (seq >>> 16) & 0xFF;
    out[6] = (seq >>> 8) & 0xFF;
    out[7] = seq & 0xFF;
    out[8] = (wireLen >>> 24) & 0xFF;
    out[9] = (wireLen >>> 16) & 0xFF;
    out[10] = (wireLen >>> 8) & 0xFF;
    out[11] = wireLen & 0xFF;
    _writeNonce(out, kHeaderSize, seq);
    _aead!.encryptInto(
      _kSend!,
      Uint8List.sublistView(out, kHeaderSize, kHeaderSize + kNonceSize),
      plaintext,
      out,
      kHeaderSize + kNonceSize,
      aad: Uint8List.sublistView(out, 0, kHeaderSize),
    );
    return out;
  }

  /// Decrypts `[12B Nonce][Ciphertext][16B Tag]` with replay window verification.
  Uint8List? decryptPacket(Uint8List framedPayload, {Uint8List? aad}) {
    if (_session != null) {
      return _session.decryptFrame(framedPayload, aad: aad)?.plaintext;
    }
    if (_closed || !_established || _kRecv == null) return null;
    if (framedPayload.length < kNonceSize + kTagSize) return null;
    final Uint8List nonce = Uint8List.sublistView(framedPayload, 0, kNonceSize);
    final parsed = parseAndValidateNonceEpoch(nonce);
    if (parsed == null) return null;
    if (!_replayGuard!.canAccept(parsed.seq)) return null;
    final Uint8List? pt = _aead!.decrypt(
      _kRecv!,
      nonce,
      Uint8List.sublistView(framedPayload, kNonceSize),
      aad: aad,
    );
    if (pt == null) return null;
    if (!_replayGuard.validateAndUpdate(parsed.seq)) return null;
    return pt;
  }

  /// Decrypts a full 12-byte-prefixed binary wire frame requiring AEAD flag `0x02`.
  Uint8List? decryptWirePacket(Uint8List rawWireFrame) {
    if (_session != null) {
      return _session.decryptWirePacket(rawWireFrame)?.plaintext;
    }
    if (rawWireFrame.length < kHeaderSize + kNonceSize + kTagSize) return null;
    if (rawWireFrame[0] != kMagicByte0 || rawWireFrame[1] != kMagicByte1) {
      return null;
    }
    final int flags = rawWireFrame[3];
    if ((flags & ProtocolFlags.encrypted) == 0) return null;
    final int wireLen =
        ByteData.sublistView(rawWireFrame).getUint32(8, Endian.big);
    if (rawWireFrame.length != kHeaderSize + wireLen) return null;
    return decryptPacket(
      Uint8List.sublistView(rawWireFrame, kHeaderSize),
      aad: Uint8List.sublistView(rawWireFrame, 0, kHeaderSize),
    );
  }

  /// Returns a fresh 32-byte copy of the inbound decryption key for isolate workers.
  Uint8List? copyRecvKeyForIsolate() {
    if (_session != null) return _session.copyRecvKey();
    if (_closed || !_established || _kRecv == null) return null;
    return Uint8List.fromList(_kRecv!);
  }

  /// Non-mutating anti-replay eligibility check before off-thread AEAD decryption.
  bool canAcceptInboundSeq(int seq) {
    if (_session != null) {
      if (_session.isClosed || !_session.isEstablished) return false;
      return _session.replayGuard.canAccept(seq);
    }
    if (_closed || !_established) return false;
    return _replayGuard!.canAccept(seq);
  }

  /// Commits [seq] into the replay guard only after off-thread AEAD verification succeeds.
  bool commitInboundSeq(int seq) {
    if (_session != null) {
      if (_session.isClosed || !_session.isEstablished) return false;
      return _session.replayGuard.validateAndUpdate(seq);
    }
    if (_closed || !_established) return false;
    return _replayGuard!.validateAndUpdate(seq);
  }

  void dispose() {
    _session?.dispose();
    _closed = true;
    _established = false;
    if (_pskBytes != null) zeroBytes(_pskBytes);
    if (_localPriv != null) zeroBytes(_localPriv);
    if (_localNonce != null) zeroBytes(_localNonce);
    if (_mutualClientChal != null) zeroBytes(_mutualClientChal);
    if (_kSend != null) {
      zeroBytes(_kSend!);
      _kSend = null;
    }
    if (_kRecv != null) {
      zeroBytes(_kRecv!);
      _kRecv = null;
    }
    _aead?.dispose();
  }
}
