import 'dart:convert';
import 'dart:typed_data';

import 'package:ainet_core/ainet_core.dart';
import 'package:test/test.dart';

Uint8List _hex(String hex) {
  final Uint8List out = Uint8List(hex.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Byte-exact cross-interop test vectors verified against Phase 1 Python
/// modules (`agent/crypto_vault.py`, `agent/protocol_v2.py`,
/// `agent/command_ast_firewall.py`, and `scripts/update_release_manifest.py`).
void main() {
  group('Cross-Interop: agent/crypto_vault.py', () {
    test('X25519 + HKDF-SHA256 + ChaCha20-Poly1305 matches Python byte-for-byte', () {
      final Uint8List privA =
          Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));
      final Uint8List privB =
          Uint8List.fromList(List<int>.generate(32, (int i) => i + 33));

      final Uint8List pubA = X25519.publicFromPrivate(privA);
      final Uint8List pubB = X25519.publicFromPrivate(privB);
      expect(
        pubA,
        orderedEquals(
          _hex('07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c'),
        ),
      );
      expect(
        pubB,
        orderedEquals(
          _hex('5869aff450549732cbaaed5e5df9b30a6da31cb0e5742bad5ad4a1a768f1a67b'),
        ),
      );

      final Uint8List ss = X25519.scalarMult(privA, pubB);
      expect(
        ss,
        orderedEquals(
          _hex('a84dc7c3c8f058b1b2dc4cd1e9b5dc0a7987f88b6a9564cde3391fc421159e77'),
        ),
      );

      final Uint8List salt =
          Uint8List.fromList(List<int>.generate(32, (int i) => i + 0x10));
      final Uint8List kHostTx = hkdfExtractAndExpand(
        salt,
        ss,
        utf8.encode('cst-host-tx'),
        32,
      );
      final Uint8List kClientTx = hkdfExtractAndExpand(
        salt,
        ss,
        utf8.encode('cst-client-tx'),
        32,
      );
      expect(
        kHostTx,
        orderedEquals(
          _hex('b87468f48b0bac2b21f8f1416ccf0e13eb5c3e468033c46f621b90e84ce058ba'),
        ),
      );
      expect(
        kClientTx,
        orderedEquals(
          _hex('fa469155df4a25333cf30b0efc6d7efaccfa63b45896be1736eca722e3d1a230'),
        ),
      );

      final Uint8List nonce = _hex('00000000000000000000002a');
      final Uint8List aad = _hex('c57103020000002a0000002f');
      final Uint8List pt =
          Uint8List.fromList(utf8.encode('AI_NETCONTROLLER_INTEROP_V3'));
      final Uint8List ctTag = ChaCha20Poly1305.encrypt(
        kHostTx,
        nonce,
        pt,
        aad: aad,
      );
      expect(
        ctTag,
        orderedEquals(
          _hex(
            '09fba414c8adce4f4e1fd6fea50758c19375c07ea81218afac190c990bebe467'
            '7c1c41a0955e0295950e57',
          ),
        ),
      );

      final Uint8List? dec = ChaCha20Poly1305.decrypt(
        kHostTx,
        nonce,
        ctTag,
        aad: aad,
      );
      expect(dec, orderedEquals(pt));
    });
  });

  group('Cross-Interop: agent/protocol_v2.py', () {
    test('FrameEnvelope + DirtyRectTiles + FrameAckV2 match Python bytes', () {
      final List<DirtyRectTile> tiles = <DirtyRectTile>[
        DirtyRectTile(
          x: 0,
          y: 0,
          width: 64,
          height: 64,
          data: Uint8List.fromList(<int>[0xFF, 0xD8, 0x54, 0x31, 0xFF, 0xD9]),
        ),
        DirtyRectTile(
          x: 128,
          y: 256,
          width: 32,
          height: 48,
          data: Uint8List.fromList(<int>[0xFF, 0xD8, 0x54, 0x32, 0xFF, 0xD9]),
        ),
      ];
      final Uint8List packedTiles = packDirtyRectTiles(
        tiles,
        frameWidth: 1920,
        frameHeight: 1080,
      );
      final Uint8List envBytes = packFrameEnvelope(
        codecId: FrameCodec.jpeg,
        frameFlags:
            FrameFlags.dirtyRects | FrameFlags.keyframe | FrameFlags.chroma444,
        width: 1920,
        height: 1080,
        captureTsUs: 1234567890123456,
        payload: packedTiles,
        rectCount: 2,
        quality: 85,
      );

      expect(
        envBytes,
        orderedEquals(
          _hex(
            '100707800438000462d53c8abac000025500000000000040004000000006ffd854'
            '31ffd9008001000020003000000006ffd85432ffd9',
          ),
        ),
      );

      final Uint8List ackV2 = packFrameAckV2(
        99,
        decodeTimeUs: 4150,
        queueDepth: 2,
        droppedDelta: 1,
      );
      expect(ackV2, orderedEquals(_hex('000000630000103600020001')));
    });
  });

  group('Cross-Interop: agent/command_ast_firewall.py', () {
    test('all 16 Windows CommandASTFirewall parity vectors match Python', () {
      const List<({String cmd, bool allowed, String risk})> vectors =
          <({String cmd, bool allowed, String risk})>[
        (cmd: 'echo hello world', allowed: true, risk: 'SAFE'),
        (cmd: 'git log --format=oneline', allowed: true, risk: 'SAFE'),
        (cmd: 'python --version', allowed: true, risk: 'SAFE'),
        (
          cmd: r"echo pwn '>' C:\Windows\System32\evil.txt",
          allowed: false,
          risk: 'BLOCKED',
        ),
        (
          cmd: r"echo 'pwn' > C:\Windows\System32\evil.txt",
          allowed: false,
          risk: 'BLOCKED',
        ),
        (
          cmd: 'echo hello > out.txt',
          allowed: true,
          risk: 'REQUIRES_BIOMETRIC',
        ),
        (
          cmd: 'copy /y a.txt b.txt',
          allowed: true,
          risk: 'REQUIRES_BIOMETRIC',
        ),
        (
          cmd: 'robocopy src dst',
          allowed: true,
          risk: 'REQUIRES_BIOMETRIC',
        ),
        (
          cmd: 'certreq -submit req.inf',
          allowed: true,
          risk: 'REQUIRES_BIOMETRIC',
        ),
        (
          cmd: 'powershell -EncodedCommand ZQBjAGgAbwAgADEA',
          allowed: false,
          risk: 'BLOCKED',
        ),
        (
          cmd: 'cmd /v:on /c echo !PATH!',
          allowed: false,
          risk: 'BLOCKED',
        ),
        (
          cmd: 'w^i^n^g^e^t list',
          allowed: true,
          risk: 'REQUIRES_BIOMETRIC',
        ),
        (
          cmd: 'echo %TEMP:~0,2%',
          allowed: false,
          risk: 'BLOCKED',
        ),
        (
          cmd: r'cat $IFS/etc/passwd',
          allowed: false,
          risk: 'BLOCKED',
        ),
        (
          cmd: 'python -c "print(1)"',
          allowed: true,
          risk: 'REQUIRES_BIOMETRIC',
        ),
        (
          cmd: 'powershell -co "Get-Process"',
          allowed: true,
          risk: 'REQUIRES_BIOMETRIC',
        ),
      ];

      for (final ({String cmd, bool allowed, String risk}) v in vectors) {
        final FirewallInspectionResult res =
            CommandAstFirewall.inspectAndSanitize(v.cmd, isWindows: true);
        expect(res.isAllowed, v.allowed, reason: v.cmd);
        expect(res.riskLevel.wireName, v.risk, reason: v.cmd);
      }
    });
  });

  group('Cross-Interop: RELEASE_MANIFEST.json.sig Ed25519', () {
    test('canonical JSON + Ed25519 signature matches Python cryptography', () {
      final Map<String, dynamic> manifestObj = <String, dynamic>{
        'schemaVersion': 2,
        'version': '0.130.0',
        'channel': 'beta',
        'artifacts': <Map<String, dynamic>>[
          <String, dynamic>{'filename': 'app.apk', 'sizeBytes': 123},
        ],
      };
      const String expectedCanon =
          '{"artifacts":[{"filename":"app.apk","sizeBytes":123}],"channel":"beta","schemaVersion":2,"version":"0.130.0"}';
      const String pubKeyB64 = 'P3cI1fXMK8YztZ0rOi7ZLnR5IgxvCK3iCL682FgKuTs=';
      const String sigB64 =
          'SdCIlsHQ2i4z4CV089noE1FrIfuGhIvOqmzPyMSwROGRZB0L+0oij8QA/pBT6ZFOz5pcdfWw/gIn1b8G1Jv3Dw==';

      expect(canonicalJsonEncode(manifestObj), expectedCanon);
      expect(
        verifyManifestSignature(
          canonicalManifestBytes(manifestObj),
          sigB64,
          pubKeyB64,
        ),
        isTrue,
      );

      final ReleaseManifest parsed = verifyAndParseManifest(
        rawManifestBytes: Uint8List.fromList(utf8.encode(jsonEncode(manifestObj))),
        signatureB64: sigB64,
        publicKeyB64: pubKeyB64,
        sourceMirror: 'github',
      );
      expect(parsed.schemaVersion, 2);
      expect(parsed.version, '0.130.0');
      expect(parsed.artifacts.first.filename, 'app.apk');
    });
  });
}
