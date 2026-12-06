import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_netcontroller/ai_netcontroller.dart';

void main() {
  group('CST Mobile Cryptographic Vault & AEAD Unit Tests', () {
    test('Curve25519 Ephemeral Key Agreement Parity (Diffie-Hellman)', () {
      final alicePriv = X25519.generatePrivateKey();
      final alicePub = X25519.publicFromPrivate(alicePriv);

      final bobPriv = X25519.generatePrivateKey();
      final bobPub = X25519.publicFromPrivate(bobPriv);

      final aliceSecret = X25519.scalarMult(alicePriv, bobPub);
      final bobSecret = X25519.scalarMult(bobPriv, alicePub);

      expect(aliceSecret.length, equals(32));
      expect(bobSecret.length, equals(32));
      expect(aliceSecret, equals(bobSecret));
    });

    test('ChaCha20-Poly1305 Roundtrip Encryption and Decryption', () {
      final key = Uint8List.fromList(List.generate(32, (i) => i * 7 % 256));
      final nonce =
          Uint8List.fromList(List.generate(12, (i) => (i * 13 + 1) % 256));
      final plaintext =
          Uint8List.fromList(utf8.encode('Top Secret Command Payload'));
      final aad = Uint8List.fromList(
          utf8.encode('Associated Authenticated Header Data'));

      final ciphertextAndTag =
          ChaCha20Poly1305.encrypt(key, nonce, plaintext, aad: aad);
      expect(ciphertextAndTag.length, equals(plaintext.length + 16));

      final decrypted =
          ChaCha20Poly1305.decrypt(key, nonce, ciphertextAndTag, aad: aad);
      expect(decrypted, equals(plaintext));
    });

    test('ChaCha20-Poly1305 Rejects Tampered Ciphertext or AAD', () {
      final key = Uint8List.fromList(List.generate(32, (i) => i + 10));
      final nonce = Uint8List.fromList(List.generate(12, (i) => i + 20));
      final plaintext = Uint8List.fromList(utf8.encode('Integrity Protected'));
      final aad = Uint8List.fromList(utf8.encode('AAD'));

      final ciphertextAndTag =
          ChaCha20Poly1305.encrypt(key, nonce, plaintext, aad: aad);

      // Tamper 1 bit in ciphertext
      final tamperedCiphertext = Uint8List.fromList(ciphertextAndTag);
      tamperedCiphertext[0] ^= 0x01;

      expect(
        ChaCha20Poly1305.decrypt(key, nonce, tamperedCiphertext, aad: aad),
        isNull,
      );

      // Tamper 1 bit in AAD
      final tamperedAad = Uint8List.fromList(utf8.encode('BAD'));
      expect(
        ChaCha20Poly1305.decrypt(key, nonce, ciphertextAndTag,
            aad: tamperedAad),
        isNull,
      );
    });

    test('ProcessHandshakeChallenge and Replay Prevention', () {
      const secret = 'cst_test_secret_key';
      final client = CryptoEngine(preSharedKey: secret);
      final host = CryptoVaultSession(
        role: CryptoRole.host,
        preSharedKey: secret,
      );
      expect(client.isEstablished, isFalse);
      expect(host.isEstablished, isFalse);

      // Mutual-auth handshake: client init -> host 91B challenge -> client 80B proof
      final initPayload = client.buildMutualInitPayload();
      final clientChal16 = Uint8List.sublistView(initPayload, initPayload.length - 16);
      final hostChallenge = host.createMutualHostChallenge(clientChal16);
      expect(hostChallenge.length, equals(91));

      final clientReply = client.processMutualHostChallenge(hostChallenge);
      expect(clientReply, isNotNull);
      expect(clientReply!.length, equals(80));
      expect(client.isEstablished, isTrue);

      expect(host.completeHostHandshake(clientReply), isTrue);
      expect(host.isEstablished, isTrue);

      // Client TX packet cannot be reflected back into client RX
      final outgoing = client.encryptWirePacket(
        BinaryOpcode.shell,
        Uint8List.fromList(utf8.encode('whoami')),
      );
      expect(outgoing.length, greaterThan(kHeaderSize + kNonceSize + kTagSize));
      expect(client.decryptWirePacket(outgoing), isNull);

      // Host decrypts Client TX packet
      final hostDec = host.decryptWirePacket(outgoing);
      expect(hostDec, isNotNull);
      expect(hostDec!.opcode, equals(BinaryOpcode.shell));
      expect(utf8.decode(hostDec.plaintext), equals('whoami'));

      // Host sends directional frame to client
      final hostPacket = host.encryptWirePacket(
        BinaryOpcode.telemetry,
        Uint8List.fromList(utf8.encode('telemetry_ok')),
      );
      final decryptedPayload = client.decryptWirePacket(hostPacket);
      expect(decryptedPayload, isNotNull);
      expect(utf8.decode(decryptedPayload!), equals('telemetry_ok'));

      // Replaying the exact same Host packet must be rejected
      expect(client.decryptWirePacket(hostPacket), isNull);

      client.dispose();
      host.dispose();
    });
  });
}
