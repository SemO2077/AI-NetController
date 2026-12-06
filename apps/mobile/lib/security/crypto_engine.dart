/// Mobile adapter over the shared [ainet_core] cryptographic primitives.
///
/// Constant-time 16-limb X25519 (RFC 7748 — replacing the old BigInt ladder),
/// HKDF-SHA256 (RFC 5869), ChaCha20-Poly1305 AEAD (RFC 8439), sliding-window
/// anti-replay (RFC 6479), zeroization, and the bidirectional session vault
/// (`CryptoVaultSession`) all live in `package:ainet_core/crypto.dart`.
library;

import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';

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

/// Client-side cryptographic session adapter backed by [CryptoVaultSession].
class CryptoEngine {
  final String preSharedKey;
  final CryptoVaultSession _session;

  bool get isEstablished => _session.isEstablished;

  CryptoEngine({required this.preSharedKey})
      : _session = CryptoVaultSession(
          role: CryptoRole.client,
          preSharedKey: preSharedKey,
          replayWindowSize: 512,
        );

  /// Builds 34-byte mutual-auth vault initiation payload (`INIT_ECDH_VAULT_M:` + 16B client challenge).
  Uint8List buildMutualInitPayload() => _session.buildMutualInitPayload();

  /// Verifies 91-byte mutual host challenge and returns 80-byte client response.
  Uint8List? processMutualHostChallenge(Uint8List hostChallengePayload) =>
      _session.processMutualHostChallenge(hostChallengePayload);

  /// Evaluates 59-byte host handshake challenge and returns 80-byte client response.
  Uint8List? processHostChallenge(Uint8List hostChallengePayload) =>
      _session.processHostChallenge(hostChallengePayload);

  /// Encrypts an outgoing payload into `[12B Nonce][Ciphertext][16B Tag]`.
  Uint8List encryptPacket(
    Uint8List plaintext, {
    Uint8List? aad,
    int? forcedSeq,
  }) =>
      _session
          .encryptFrame(plaintext, aad: aad, forcedSeq: forcedSeq)
          .framedPayload;

  /// Builds a complete 12-byte canonical wire packet with AEAD flag `0x02`.
  Uint8List encryptWirePacket(
    int opcode,
    Uint8List plaintext, {
    int? forcedSeq,
  }) =>
      _session.encryptWirePacket(opcode, plaintext, forcedSeq: forcedSeq);

  /// Decrypts `[12B Nonce][Ciphertext][16B Tag]` with replay window verification.
  Uint8List? decryptPacket(Uint8List framedPayload, {Uint8List? aad}) =>
      _session.decryptFrame(framedPayload, aad: aad)?.plaintext;

  /// Decrypts a full 12-byte-prefixed binary wire frame requiring AEAD flag `0x02`.
  Uint8List? decryptWirePacket(Uint8List rawWireFrame) =>
      _session.decryptWirePacket(rawWireFrame)?.plaintext;

  /// Returns a fresh 32-byte copy of the inbound decryption key for isolate workers.
  Uint8List? copyRecvKeyForIsolate() => _session.copyRecvKey();

  /// Non-mutating anti-replay eligibility check before off-thread AEAD decryption.
  bool canAcceptInboundSeq(int seq) {
    if (_session.isClosed || !_session.isEstablished) return false;
    return _session.replayGuard.canAccept(seq);
  }

  /// Commits [seq] into the replay guard only after off-thread AEAD verification succeeds.
  bool commitInboundSeq(int seq) {
    if (_session.isClosed || !_session.isEstablished) return false;
    return _session.replayGuard.validateAndUpdate(seq);
  }

  void dispose() => _session.dispose();
}
