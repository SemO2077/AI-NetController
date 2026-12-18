import 'dart:convert';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart';
import 'package:test/test.dart';

Uint8List _hexToBytes(String hex) {
  final String clean = hex.replaceAll(RegExp(r'\s+'), '');
  final Uint8List out = Uint8List(clean.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _bytesToHex(List<int> bytes) =>
    bytes.map((int b) => (b & 0xFF).toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('Constant-Time X25519 (RFC 7748 Test Vectors)', () {
    test('RFC 7748 Section 6.1 Diffie-Hellman test vector', () {
      final Uint8List alicePriv = _hexToBytes(
        '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a',
      );
      final Uint8List aliceExpectedPub = _hexToBytes(
        '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a',
      );
      final Uint8List bobPriv = _hexToBytes(
        '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb',
      );
      final Uint8List bobExpectedPub = _hexToBytes(
        'de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f',
      );
      final Uint8List expectedShared = _hexToBytes(
        '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742',
      );

      final Uint8List alicePub = X25519.publicFromPrivate(alicePriv);
      final Uint8List bobPub = X25519.publicFromPrivate(bobPriv);
      expect(alicePub, orderedEquals(aliceExpectedPub));
      expect(bobPub, orderedEquals(bobExpectedPub));

      final Uint8List ss1 = X25519.scalarMult(alicePriv, bobPub);
      final Uint8List ss2 = X25519.scalarMult(bobPriv, alicePub);
      expect(ss1, orderedEquals(expectedShared));
      expect(ss2, orderedEquals(expectedShared));
    });

    test('RFC 7748 Section 5.2 scalarMult vectors (1 and 1000 iterations)', () {
      final Uint8List scalar1 = _hexToBytes(
        'a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4',
      );
      final Uint8List u1 = _hexToBytes(
        'e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c',
      );
      expect(
        _bytesToHex(X25519.scalarMult(scalar1, u1)),
        'c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552',
      );

      // High-bit of u must be masked per RFC 7748 §5
      final Uint8List uHighBit = Uint8List.fromList(u1)..[31] |= 0x80;
      expect(
        _bytesToHex(X25519.scalarMult(scalar1, uHighBit)),
        'c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552',
      );

      // Iterated 1000 times starting from k = u = 9
      Uint8List k = Uint8List(32)..[0] = 9;
      Uint8List u = Uint8List(32)..[0] = 9;
      for (int i = 0; i < 1000; i++) {
        final Uint8List next = X25519.scalarMult(k, u);
        u = k;
        k = next;
      }
      expect(
        _bytesToHex(k),
        '684cf59ba83309552800ef566f2f4d3c1c3887c49360e3875f2eb94d99532c51',
      );
    });

    test('low-order all-zero point produces all-zero shared secret', () {
      final Uint8List priv = X25519.generatePrivateKey();
      final Uint8List zeroPoint = Uint8List(32);
      final Uint8List ss = X25519.scalarMult(priv, zeroPoint);
      expect(X25519.isAllZero(ss), isTrue);
    });
  });

  group('RFC 8439 ChaCha20-Poly1305 & Pluggable AeadBackend', () {
    test('RFC 8439 Section 2.8.2 AEAD test vector', () {
      final Uint8List key = _hexToBytes(
        '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f',
      );
      final Uint8List nonce = _hexToBytes('070000004041424344454647');
      final Uint8List aad = _hexToBytes('50515253c0c1c2c3c4c5c6c7');
      final Uint8List pt = Uint8List.fromList(
        utf8.encode(
          "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.",
        ),
      );
      final Uint8List expectedCt = _hexToBytes(
        'd31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6'
        '3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36'
        '92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc'
        '3ff4def08e4b7a9de576d26586cec64b6116',
      );
      final Uint8List expectedTag =
          _hexToBytes('1ae10b594f09e26a7e902ecbd0600691');

      final Uint8List ctAndTag =
          ChaCha20Poly1305.encrypt(key, nonce, pt, aad: aad);
      expect(ctAndTag.sublist(0, pt.length), orderedEquals(expectedCt));
      expect(ctAndTag.sublist(pt.length), orderedEquals(expectedTag));

      final Uint8List? dec =
          ChaCha20Poly1305.decrypt(key, nonce, ctAndTag, aad: aad);
      expect(dec, orderedEquals(pt));

      // Tamper rejection
      final Uint8List tampered = Uint8List.fromList(ctAndTag)..[0] ^= 0x01;
      expect(ChaCha20Poly1305.decrypt(key, nonce, tampered, aad: aad), isNull);
    });

    test('pluggable custom AeadBackend hook is invoked by CryptoVaultSession', () {
      final _SpyAeadBackend spy = _SpyAeadBackend();
      final CryptoVaultSession host = CryptoVaultSession(
        role: CryptoRole.host,
        preSharedKey: 'super-secret-psk-1234',
        aeadBackend: spy,
      );
      final CryptoVaultSession client = CryptoVaultSession(
        role: CryptoRole.client,
        preSharedKey: 'super-secret-psk-1234',
        aeadBackend: spy,
      );

      final Uint8List chal = host.createHostChallenge();
      final Uint8List? resp = client.processHostChallenge(chal);
      expect(resp, isNotNull);
      expect(host.completeHostHandshake(resp!), isTrue);

      final Uint8List wire = client.encryptWirePacket(
        BinaryOpcode.ping,
        Uint8List.fromList(<int>[1, 2, 3]),
      );
      expect(spy.encryptCalls, 1);

      final dec = host.decryptWirePacket(wire);
      expect(dec, isNotNull);
      expect(dec!.plaintext, orderedEquals(<int>[1, 2, 3]));
      expect(spy.decryptCalls, 1);

      host.close();
      client.close();
    });
  });

  group('RFC 6479 SlidingWindowReplayGuard & Epoch Validation', () {
    test('64-bit window handles out-of-order, duplicates, and window advance', () {
      final SlidingWindowReplayGuard guard =
          SlidingWindowReplayGuard(windowSize: 64);

      expect(guard.validateAndUpdate(0), isFalse);
      expect(guard.validateAndUpdate(-5), isFalse);

      expect(guard.validateAndUpdate(1), isTrue);
      expect(guard.validateAndUpdate(1), isFalse); // duplicate
      expect(guard.validateAndUpdate(10), isTrue);
      expect(guard.validateAndUpdate(5), isTrue); // out-of-order within window
      expect(guard.validateAndUpdate(5), isFalse); // duplicate out-of-order

      // Advance past 64-bit boundary
      expect(guard.validateAndUpdate(100), isTrue);
      expect(guard.canAccept(36), isFalse); // 100 - 36 == 64 >= windowSize
      expect(guard.validateAndUpdate(36), isFalse);
      expect(guard.canAccept(37), isTrue); // 100 - 37 == 63 < windowSize
      expect(guard.validateAndUpdate(37), isTrue);
    });

    test('epoch validation rejects non-zero epoch in nonce', () {
      final CryptoVaultSession host = CryptoVaultSession(
        role: CryptoRole.host,
        preSharedKey: 'test-psk-epoch-check',
      );
      final CryptoVaultSession client = CryptoVaultSession(
        role: CryptoRole.client,
        preSharedKey: 'test-psk-epoch-check',
      );
      final Uint8List chal = host.createHostChallenge();
      final Uint8List resp = client.processHostChallenge(chal)!;
      expect(host.completeHostHandshake(resp), isTrue);

      final ({Uint8List framedPayload, int seq}) enc =
          client.encryptFrame(Uint8List.fromList(utf8.encode('hello')));
      // Mutate epoch byte -> must fail epoch validation
      final Uint8List badEpoch = Uint8List.fromList(enc.framedPayload)..[3] = 1;
      expect(host.decryptFrame(badEpoch), isNull);
      // Original frame still succeeds because replay window wasn't polluted
      expect(host.decryptFrame(enc.framedPayload), isNotNull);

      host.close();
      client.close();
    });

    test('mutual auth handshake and memory zeroBytes', () {
      final CryptoVaultSession host = CryptoVaultSession(
        role: CryptoRole.host,
        preSharedKey: 'mutual-auth-psk-99',
      );
      final CryptoVaultSession client = CryptoVaultSession(
        role: CryptoRole.client,
        preSharedKey: 'mutual-auth-psk-99',
      );
      final Uint8List init = client.buildMutualInitPayload();
      expect(init.length, 34);
      final Uint8List chal91 = host.createMutualHostChallenge(
        Uint8List.sublistView(init, 18, 34),
      );
      expect(chal91.length, 91);

      // Tampering MAC fails closed
      final Uint8List badChal = Uint8List.fromList(chal91)..[90] ^= 0xFF;
      expect(client.processMutualHostChallenge(badChal), isNull);

      final Uint8List? resp = client.processMutualHostChallenge(chal91);
      expect(resp, isNotNull);
      expect(host.completeHostHandshake(resp!), isTrue);

      final Uint8List secret = Uint8List.fromList(<int>[1, 2, 3, 4, 5]);
      zeroBytes(secret);
      expect(secret, everyElement(0));

      // ScatterAeadBackend / encryptWirePacketParts zero-copy prefix+payload roundtrip
      final Uint8List prefix18 = Uint8List.fromList(List<int>.generate(18, (int i) => i + 10));
      final Uint8List body200 = Uint8List.fromList(List<int>.generate(200, (int i) => (i * 7) & 0xFF));
      final Uint8List wireParts = host.encryptWirePacketParts(
        0x01,
        prefix18,
        body200,
        extraFlags: 0x04,
        headerSeq: 77,
      );
      final ({
        Uint8List plaintext,
        int opcode,
        int flags,
        int seq,
        int headerSeq,
        int nonceSeq,
      })? decParts = client.decryptWirePacket(wireParts);
      expect(decParts, isNotNull);
      expect(decParts!.opcode, equals(0x01));
      expect(decParts.headerSeq, equals(77));
      expect(decParts.nonceSeq, equals(decParts.seq));
      expect(decParts.plaintext, equals(<int>[...prefix18, ...body200]));

      host.close();
      client.close();
    });
  });

  group('Ed25519 Signature Verification', () {
    test('RFC 8032 test vector 1 (empty message) verifies and rejects tamper', () {
      final Uint8List pk = _hexToBytes(
        'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
      );
      final Uint8List sig = _hexToBytes(
        'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
        '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
      );
      expect(
        Ed25519Verifier.verify(
          publicKey: pk,
          message: Uint8List(0),
          signature: sig,
        ),
        isTrue,
      );
      expect(
        verifyManifestSignature(
          Uint8List(0),
          base64Encode(sig),
          base64Encode(pk),
        ),
        isTrue,
      );
      expect(
        verifyManifestSignature(
          Uint8List.fromList(<int>[1]),
          base64Encode(sig),
          base64Encode(pk),
        ),
        isFalse,
      );
    });

    test('RFC 8032 vectors 2 & 3 + Shamir edge cases (tampered sig/pubkey/lengths)', () {
      // RFC 8032 Section 7.1 TEST 2 (1-byte message 0x72)
      final Uint8List pk2 = _hexToBytes(
        '3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c',
      );
      final Uint8List msg2 = _hexToBytes('72');
      final Uint8List sig2 = _hexToBytes(
        '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
        '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00',
      );
      expect(
        Ed25519Verifier.verify(publicKey: pk2, message: msg2, signature: sig2),
        isTrue,
      );

      // RFC 8032 Section 7.1 TEST 3 (2-byte message 0xaf82)
      final Uint8List pk3 = _hexToBytes(
        'fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025',
      );
      final Uint8List msg3 = _hexToBytes('af82');
      final Uint8List sig3 = _hexToBytes(
        '6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac'
        '18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a',
      );
      expect(
        Ed25519Verifier.verify(publicKey: pk3, message: msg3, signature: sig3),
        isTrue,
      );

      // Mutated signature R and S components fail
      final Uint8List badSigR = Uint8List.fromList(sig3)..[0] ^= 0x01;
      expect(
        Ed25519Verifier.verify(publicKey: pk3, message: msg3, signature: badSigR),
        isFalse,
      );
      final Uint8List badSigS = Uint8List.fromList(sig3)..[32] ^= 0x01;
      expect(
        Ed25519Verifier.verify(publicKey: pk3, message: msg3, signature: badSigS),
        isFalse,
      );
      // Malformed key/sig lengths fail cleanly
      expect(
        Ed25519Verifier.verify(
          publicKey: Uint8List(31),
          message: msg3,
          signature: sig3,
        ),
        isFalse,
      );
      expect(
        Ed25519Verifier.verify(
          publicKey: pk3,
          message: msg3,
          signature: Uint8List(63),
        ),
        isFalse,
      );
      // Off-curve y coordinate fails decode
      final Uint8List offCurvePk = Uint8List(32)..[0] = 2;
      expect(
        Ed25519Verifier.verify(
          publicKey: offCurvePk,
          message: msg3,
          signature: sig3,
        ),
        isFalse,
      );
    });

    test('PureDartChaCha20Poly1305 handles unaligned multi-block AAD + ciphertext', () {
      final Uint8List key = Uint8List.fromList(List<int>.generate(32, (int i) => i + 3));
      final Uint8List nonce = Uint8List.fromList(List<int>.generate(12, (int i) => i + 7));
      for (final int aadLen in <int>[0, 1, 15, 16, 17, 37]) {
        for (final int ptLen in <int>[0, 1, 15, 16, 19, 63, 64, 65, 259]) {
          final Uint8List aad =
              Uint8List.fromList(List<int>.generate(aadLen, (int i) => (i * 11) & 0xFF));
          final Uint8List pt =
              Uint8List.fromList(List<int>.generate(ptLen, (int i) => (i * 19 + 5) & 0xFF));
          final Uint8List sealed = ChaCha20Poly1305.encrypt(key, nonce, pt, aad: aad);
          final Uint8List? opened =
              ChaCha20Poly1305.decrypt(key, nonce, sealed, aad: aad);
          expect(opened, orderedEquals(pt), reason: 'aad=$aadLen pt=$ptLen');
        }
      }
    });
  });
}

class _SpyAeadBackend implements AeadBackend {
  final PureDartChaCha20Poly1305Backend _inner =
      PureDartChaCha20Poly1305Backend();
  int encryptCalls = 0;
  int decryptCalls = 0;

  @override
  String get backendName => 'spy-native-hook';

  @override
  Uint8List? decrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List ciphertextAndTag, {
    Uint8List? aad,
  }) {
    decryptCalls++;
    return _inner.decrypt(key, nonce, ciphertextAndTag, aad: aad);
  }

  @override
  Uint8List encrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext, {
    Uint8List? aad,
  }) {
    encryptCalls++;
    return _inner.encrypt(key, nonce, plaintext, aad: aad);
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
    encryptCalls++;
    _inner.encryptInto(key, nonce, plaintext, out, outOffset, aad: aad);
  }

  @override
  void dispose() => _inner.dispose();
}
