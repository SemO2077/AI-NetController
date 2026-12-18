import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart';
import 'package:test/test.dart';

({CryptoVaultSession host, CryptoVaultSession client}) _makeEstablishedPair() {
  final CryptoVaultSession host = CryptoVaultSession(
    role: CryptoRole.host,
    preSharedKey: 'protocol-streaming-contract-psk-42',
  );
  final CryptoVaultSession client = CryptoVaultSession(
    role: CryptoRole.client,
    preSharedKey: 'protocol-streaming-contract-psk-42',
  );
  final Uint8List chal = host.createHostChallenge();
  final Uint8List resp = client.processHostChallenge(chal)!;
  expect(host.completeHostHandshake(resp), isTrue);
  return (host: host, client: client);
}

void main() {
  group('normalizeClientCaps partial OP_VIEWPORT_RESIZE preservation', () {
    test('partial patches preserve negotiated v2 capabilities and preferences', () {
      final NormalizedClientCaps initial = normalizeClientCaps(<String, dynamic>{
        'cap_v': 2,
        'frame_envelope': true,
        'dirty_rects': true,
        'codecs': <String>['hevc', 'h264'],
        'chroma': '444',
        'quality_mode': 'sharp',
        'codec_preference': 'hevc',
        'cursor_enabled': false,
        'width': 1920,
        'height': 1080,
        'max_width': 2560,
        'max_height': 1440,
        'fps': 60,
        'quality': 88,
        'frame_ack': true,
        'monitor': 1,
        'stream_enabled': false,
        'snapshot': true,
      });

      expect(initial.capV, 2);
      expect(initial.frameEnvelope, isTrue);
      expect(initial.dirtyRects, isTrue);
      expect(initial.codecs, orderedEquals(<String>['hevc', 'h264', 'jpeg']));
      expect(initial.chroma, '444');
      expect(initial.qualityMode, 'sharp');
      expect(initial.codecPreference, 'hevc');
      expect(initial.cursorEnabled, isFalse);
      expect(initial.snapshot, isTrue);

      // Patch 1: stream_enabled only must keep v2 caps and clear one-shot snapshot
      final NormalizedClientCaps afterEnable = normalizeClientCaps(
        <String, dynamic>{'stream_enabled': true},
        base: initial,
      );
      expect(afterEnable.capV, 2);
      expect(afterEnable.frameEnvelope, isTrue);
      expect(afterEnable.dirtyRects, isTrue);
      expect(afterEnable.codecs, orderedEquals(<String>['hevc', 'h264', 'jpeg']));
      expect(afterEnable.chroma, '444');
      expect(afterEnable.qualityMode, 'sharp');
      expect(afterEnable.codecPreference, 'hevc');
      expect(afterEnable.cursorEnabled, isFalse);
      expect(afterEnable.streamEnabled, isTrue);
      expect(afterEnable.snapshot, isFalse);
      expect(afterEnable.width, 1920);
      expect(afterEnable.height, 1080);
      expect(afterEnable.monitor, 1);

      // Patch 2: resize only (clamped against preserved maxWidth/maxHeight)
      final NormalizedClientCaps afterResize = normalizeClientCaps(
        <String, dynamic>{'width': 3840, 'height': 2160},
        base: afterEnable,
      );
      expect(afterResize.width, 2560);
      expect(afterResize.height, 1440);
      expect(afterResize.capV, 2);
      expect(afterResize.frameEnvelope, isTrue);
      expect(afterResize.codecs, orderedEquals(<String>['hevc', 'h264', 'jpeg']));

      // Patch 3: monitor switch + codec_preference + cursor_enabled
      final NormalizedClientCaps afterMonitor = normalizeClientCaps(
        <String, dynamic>{
          'monitor': 2,
          'codec_preference': 'H264',
          'cursor_enabled': true,
        },
        base: afterResize,
      );
      expect(afterMonitor.monitor, 2);
      expect(afterMonitor.codecPreference, 'h264');
      expect(afterMonitor.cursorEnabled, isTrue);
      expect(afterMonitor.dirtyRects, isTrue);
      expect(afterMonitor.chroma, '444');
      expect(afterMonitor.qualityMode, 'sharp');

      // Invalid codec_preference preserves previous valid preference
      final NormalizedClientCaps afterBadPref = normalizeClientCaps(
        <String, dynamic>{'codec_preference': 'vp9_unsupported'},
        base: afterMonitor,
      );
      expect(afterBadPref.codecPreference, 'h264');
    });

    test('explicit downgrade to v1 or frame_envelope=false resets envelope caps', () {
      final NormalizedClientCaps v2 = normalizeClientCaps(<String, dynamic>{
        'cap_v': 2,
        'frame_envelope': true,
        'dirty_rects': true,
        'codecs': <String>['h264'],
      });
      final NormalizedClientCaps downgraded = normalizeClientCaps(
        <String, dynamic>{'cap_v': 1},
        base: v2,
      );
      expect(downgraded.capV, 1);
      expect(downgraded.frameEnvelope, isFalse);
      expect(downgraded.dirtyRects, isFalse);
      expect(downgraded.codecs, orderedEquals(<String>['jpeg']));

      final NormalizedClientCaps noEnv = normalizeClientCaps(
        <String, dynamic>{'frame_envelope': false},
        base: v2,
      );
      expect(noEnv.frameEnvelope, isFalse);
      expect(noEnv.dirtyRects, isFalse);
      expect(noEnv.codecs, orderedEquals(<String>['jpeg']));
    });

    test('explicit dirty_rects=false survives subsequent unrelated patches', () {
      final NormalizedClientCaps initial = normalizeClientCaps(<String, dynamic>{
        'cap_v': 2,
        'frame_envelope': true,
        'dirty_rects': false,
        'codecs': <String>['h264'],
      });
      final NormalizedClientCaps updated = normalizeClientCaps(
        <String, dynamic>{'fps': 30},
        base: initial,
      );
      expect(updated.dirtyRects, isFalse);
      expect(updated.frameEnvelope, isTrue);
      expect(updated.fps, 30);
    });
  });

  group('CryptoVaultSession oversized AEAD rejection & seq separation', () {
    test('rejects plaintext + kAeadOverhead > kMaxPayloadSize without advancing txSeq', () {
      final (:host, :client) = _makeEstablishedPair();
      addTearDown(() {
        host.close();
        client.close();
      });

      final Uint8List tooLarge = Uint8List(kMaxPayloadSize - kAeadOverhead + 1);
      final int seqBefore = host.txSeq;

      expect(
        () => host.encryptWirePacket(BinaryOpcode.frame, tooLarge),
        throwsRangeError,
      );
      expect(host.txSeq, seqBefore);

      expect(
        () => host.encryptWirePacketWithHeaderSeq(
          BinaryOpcode.frame,
          tooLarge,
          headerSeq: 99,
        ),
        throwsRangeError,
      );
      expect(host.txSeq, seqBefore);

      expect(
        () => host.encryptWirePacketParts(
          BinaryOpcode.frame,
          Uint8List(kFrameEnvelopeHeaderSize),
          Uint8List(kMaxPayloadSize - kAeadOverhead - kFrameEnvelopeHeaderSize + 1),
        ),
        throwsRangeError,
      );
      expect(host.txSeq, seqBefore);

      expect(
        () => host.encryptFrame(tooLarge),
        throwsRangeError,
      );
      expect(host.txSeq, seqBefore);
    });

    test('decryptWirePacket exposes distinct headerSeq and nonceSeq', () {
      final (:host, :client) = _makeEstablishedPair();
      addTearDown(() {
        host.close();
        client.close();
      });

      final Uint8List wire = host.encryptWirePacketWithHeaderSeq(
        BinaryOpcode.frame,
        Uint8List.fromList(<int>[1, 2, 3, 4]),
        headerSeq: 420,
      );
      final dec = client.decryptWirePacket(wire);
      expect(dec, isNotNull);
      expect(dec!.headerSeq, 420);
      expect(dec.nonceSeq, 1);
      expect(dec.seq, dec.nonceSeq);
      expect(dec.plaintext, orderedEquals(<int>[1, 2, 3, 4]));

      // encryptWirePacketParts also preserves outer headerSeq vs AEAD nonceSeq
      final Uint8List wire2 = host.encryptWirePacketParts(
        BinaryOpcode.frame,
        Uint8List.fromList(<int>[10, 20]),
        Uint8List.fromList(<int>[30, 40]),
        headerSeq: 777,
      );
      final dec2 = client.decryptWirePacket(wire2);
      expect(dec2, isNotNull);
      expect(dec2!.headerSeq, 777);
      expect(dec2.nonceSeq, 2);
      expect(dec2.seq, 2);
      expect(dec2.plaintext, orderedEquals(<int>[10, 20, 30, 40]));
    });

    test('decryptWirePacket rejects forged wireLen exceeding kMaxPayloadSize', () {
      final (:host, :client) = _makeEstablishedPair();
      addTearDown(() {
        host.close();
        client.close();
      });

      final Uint8List wire = host.encryptWirePacket(
        BinaryOpcode.ping,
        Uint8List.fromList(<int>[0xAA]),
      );
      ByteData.sublistView(wire).setUint32(8, kMaxPayloadSize + 1, Endian.big);
      expect(client.decryptWirePacket(wire), isNull);
    });
  });
}
