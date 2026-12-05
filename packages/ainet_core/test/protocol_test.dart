import 'dart:convert';
import 'dart:typed_data';

import 'package:ainet_core/protocol.dart';
import 'package:test/test.dart';

void main() {
  group('Wire Protocol Constants & 12B Header', () {
    test('magic, opcodes, and flags match canonical contract', () {
      expect(kMagicByte0, 0xC5);
      expect(kMagicByte1, 0x71);
      expect(kHeaderSize, 12);
      expect(BinaryOpcode.ping, 0x01);
      expect(BinaryOpcode.auth, 0x06);
      expect(BinaryOpcode.aiControl, 0x0F);
      expect(BinaryOpcode.hello, 0x10);
      expect(BinaryOpcode.updateTrigger, 0x11);
      expect(BinaryOpcode.frameSync, 0xED);
      expect(BinaryOpcode.error, 0xEE);
      expect(ProtocolFlags.frameMeta, 0x10);
    });

    test('packPacket and parsePacket round-trip cleanly', () {
      final Uint8List payload = Uint8List.fromList(utf8.encode('{"ok":true}'));
      final Uint8List raw = packPacket(
        BinaryOpcode.aiControl,
        payload,
        flags: ProtocolFlags.compressed,
        seq: 0x01020304,
      );
      expect(raw.length, kHeaderSize + payload.length);
      final ProtocolPacket? parsed = parsePacket(raw);
      expect(parsed, isNotNull);
      expect(parsed!.opcode, BinaryOpcode.aiControl);
      expect(parsed.flags, ProtocolFlags.compressed);
      expect(parsed.seq, 0x01020304);
      expect(parsed.payload, orderedEquals(payload));
    });

    test('parseHeader rejects wrong magic and oversized payload', () {
      final Uint8List badMagic = Uint8List(12)..[0] = 0xAA;
      expect(parseHeader(badMagic), isNull);

      final Uint8List oversized = Uint8List(12);
      oversized[0] = kMagicByte0;
      oversized[1] = kMagicByte1;
      ByteData.sublistView(oversized).setUint32(8, kMaxPayloadSize + 1, Endian.big);
      expect(parseHeader(oversized), isNull);
    });
  });

  group('FrameEnvelope & DirtyRectTiles', () {
    test('18-byte FrameEnvelope pack/unpack round-trips for all codecs', () {
      for (final int codec in <int>[
        FrameCodec.jpeg,
        FrameCodec.webp,
        FrameCodec.h264AnnexB,
        FrameCodec.hevcAnnexB,
      ]) {
        final Uint8List body = Uint8List.fromList(<int>[0, 0, 0, 1, 0x67, 0x42]);
        final Uint8List packed = packFrameEnvelope(
          codecId: codec,
          frameFlags: FrameFlags.keyframe | FrameFlags.chroma444 | FrameFlags.settling,
          width: 2560,
          height: 1440,
          captureTsUs: 1234567890123456,
          payload: body,
          quality: 91,
          reserved: 7,
        );
        final ({FrameEnvelope envelope, Uint8List body}) unpacked =
            unpackFrameEnvelope(packed);
        expect(unpacked.envelope.version, kEnvelopeVersion);
        expect(unpacked.envelope.codecId, codec);
        expect(unpacked.envelope.isKeyframe, isTrue);
        expect(unpacked.envelope.isChroma444, isTrue);
        expect(unpacked.envelope.isSettling, isTrue);
        expect(unpacked.envelope.isDirtyRects, isFalse);
        expect(unpacked.envelope.width, 2560);
        expect(unpacked.envelope.height, 1440);
        expect(unpacked.envelope.captureTsUs, 1234567890123456);
        expect(unpacked.envelope.quality, 91);
        expect(unpacked.envelope.reserved, 7);
        expect(unpacked.body, orderedEquals(body));
      }
    });

    test('DirtyRectTiles pack/unpack validates bounds and trailing bytes', () {
      final List<DirtyRectTile> tiles = <DirtyRectTile>[
        DirtyRectTile(
          x: 0,
          y: 0,
          width: 64,
          height: 64,
          data: Uint8List.fromList(<int>[0xFF, 0xD8, 1, 0xFF, 0xD9]),
        ),
        DirtyRectTile(
          x: 1856,
          y: 1016,
          width: 64,
          height: 64,
          data: Uint8List.fromList(<int>[0xFF, 0xD8, 2, 0xFF, 0xD9]),
        ),
      ];
      final Uint8List packedTiles =
          packDirtyRectTiles(tiles, frameWidth: 1920, frameHeight: 1080);
      final Uint8List wire = packFrameEnvelope(
        codecId: FrameCodec.jpeg,
        frameFlags: FrameFlags.dirtyRects | FrameFlags.chroma444,
        width: 1920,
        height: 1080,
        captureTsUs: 987654321,
        payload: packedTiles,
        rectCount: tiles.length,
        quality: 82,
      );

      final ParsedFramePayload? parsed = parseFrameEnvelopePayload(wire);
      expect(parsed, isNotNull);
      expect(parsed!.isDirtyRects, isTrue);
      expect(parsed.tiles!.length, 2);
      expect(parsed.tiles![1].x, 1856);
      expect(parsed.tiles![1].data, orderedEquals(tiles[1].data));

      // Reject out-of-bounds tile on pack
      expect(
        () => packDirtyRectTiles(
          <DirtyRectTile>[
            DirtyRectTile(
              x: 1900,
              y: 0,
              width: 64,
              height: 64,
              data: Uint8List.fromList(<int>[1]),
            ),
          ],
          frameWidth: 1920,
          frameHeight: 1080,
        ),
        throwsArgumentError,
      );

      // Reject trailing bytes on unpack
      final Uint8List withTrailing = Uint8List(packedTiles.length + 1)
        ..setRange(0, packedTiles.length, packedTiles);
      final (:envelope, body: _) = unpackFrameEnvelope(wire);
      expect(
        () => unpackDirtyRectTiles(withTrailing, envelope),
        throwsFormatException,
      );
    });

    test('OP_FRAME_ACK parses 4B v1, 12B v2, and JSON payloads', () {
      final Uint8List v1Bytes = Uint8List(4);
      ByteData.sublistView(v1Bytes).setUint32(0, 42, Endian.big);
      final FrameAckV2? ack1 = parseFrameAck(v1Bytes);
      expect(ack1, isNotNull);
      expect(ack1!.ackSeq, 42);
      expect(ack1.isV2, isFalse);

      final Uint8List v2Bytes = packFrameAckV2(
        99,
        decodeTimeUs: 4150,
        queueDepth: 2,
        droppedDelta: 1,
      );
      final FrameAckV2? ack2 = parseFrameAck(v2Bytes);
      expect(ack2, isNotNull);
      expect(ack2!.isV2, isTrue);
      expect(ack2.ackSeq, 99);
      expect(ack2.decodeTimeUs, 4150);
      expect(ack2.queueDepth, 2);
      expect(ack2.droppedDelta, 1);

      final FrameAckV2? ackJson = parseFrameAck(
        Uint8List.fromList(utf8.encode('{"ack_seq":77,"decode_time_us":2500}')),
      );
      expect(ackJson, isNotNull);
      expect(ackJson!.ackSeq, 77);
      expect(ackJson.decodeTimeUs, 2500);
      expect(ackJson.isV2, isTrue);
    });

    test('normalizeClientCaps clamps extremes and deduplicates codecs', () {
      final NormalizedClientCaps caps = normalizeClientCaps(<String, dynamic>{
        'cap_v': 2,
        'frame_envelope': true,
        'dirty_rects': true,
        'codecs': <String>['H264', 'webp', 'h264', 'unknown_codec'],
        'width': 5000,
        'height': 3000,
        'max_width': 3840,
        'max_height': 2160,
        'fps': 240,
        'quality': 120,
        'chroma': '444',
        'quality_mode': 'sharp',
      });
      expect(caps.width, 3840);
      expect(caps.height, 2160);
      expect(caps.fps, 120);
      expect(caps.quality, 100);
      expect(caps.codecs, orderedEquals(<String>['h264', 'webp', 'jpeg']));
    });
  });

  group('Fragmentation & Bounded PacketReassembler', () {
    test('fragments and reassembles out-of-order chunks via NetworkFramer', () async {
      final Uint8List bigPayload =
          Uint8List.fromList(List<int>.generate(200000, (int i) => i & 0xFF));
      final List<Uint8List> chunks = PacketFragmenter.slice(
        opcode: BinaryOpcode.frame,
        payload: bigPayload,
        maxChunkSize: 32768,
        flags: ProtocolFlags.frameMeta,
        seq: 77,
      );
      expect(chunks.length, greaterThan(5));

      final NetworkFramer framer = NetworkFramer();
      final List<ProtocolPacket> received = <ProtocolPacket>[];
      final sub = framer.onPacket.listen(received.add);

      // Push chunks out of order and split across arbitrary TCP boundaries
      final List<Uint8List> reordered = <Uint8List>[
        chunks[2],
        chunks[0],
        chunks[4],
        chunks[1],
        chunks[3],
        ...chunks.sublist(5),
      ];
      for (final Uint8List pkt in reordered) {
        final int mid = pkt.length ~/ 2;
        framer.pushChunk(Uint8List.sublistView(pkt, 0, mid));
        framer.pushChunk(Uint8List.sublistView(pkt, mid));
      }

      expect(received.length, 1);
      expect(received.first.opcode, BinaryOpcode.frame);
      expect(received.first.seq, 77);
      expect(received.first.payload, orderedEquals(bigPayload));

      await sub.cancel();
      framer.dispose();
    });

    test('PacketReassembler enforces session bounds and TTL eviction', () {
      DateTime fakeNow = DateTime.utc(2026, 12, 5, 12, 0, 0);
      final PacketReassembler reassembler = PacketReassembler(
        maxActiveSessions: 2,
        maxTotalBufferedBytes: 2048,
        sessionTtl: const Duration(seconds: 5),
        clock: () => fakeNow,
      );

      // Helper to create a fragment packet header
      Uint8List makeFrag(int msgId, int offset, int totalLen, int chunkLen) {
        final Uint8List p = Uint8List(kFragmentHeaderSize + chunkLen);
        final ByteData bd = ByteData.sublistView(p);
        bd.setUint32(0, msgId, Endian.big);
        bd.setUint32(4, offset, Endian.big);
        bd.setUint32(8, totalLen, Endian.big);
        return p;
      }

      reassembler.ingestPacket(
        BinaryOpcode.shell,
        ProtocolFlags.isFragmented,
        1,
        makeFrag(10, 0, 1000, 10),
      );
      reassembler.ingestPacket(
        BinaryOpcode.shell,
        ProtocolFlags.isFragmented,
        2,
        makeFrag(11, 0, 1000, 10),
      );
      expect(reassembler.activeSessionCount, 2);
      expect(reassembler.totalBufferedBytes, 2000);

      // Adding a 3rd session evicts oldest to stay within bounds
      reassembler.ingestPacket(
        BinaryOpcode.shell,
        ProtocolFlags.isFragmented,
        3,
        makeFrag(12, 0, 1000, 10),
      );
      expect(reassembler.activeSessionCount, 2);
      expect(reassembler.totalBufferedBytes, 2000);

      // Advance clock past TTL and purge
      fakeNow = fakeNow.add(const Duration(seconds: 6));
      reassembler.purgeStaleSessions();
      expect(reassembler.activeSessionCount, 0);
      expect(reassembler.totalBufferedBytes, 0);
      reassembler.dispose();
    });
  });

  group('HelloNegotiation', () {
    test('negotiates compatible protocol v2/v3 and flags incompatible clients', () {
      const HelloRequest v3Client = HelloRequest(
        appVersion: '0.130.0',
        protocolVersion: 3,
        minProtocolVersion: 2,
        capabilities: <String>['frame_envelope', 'dirty_rects', 'x25519_aead'],
      );
      final HelloResponse ok = HelloNegotiation.negotiate(
        request: v3Client,
        hostAppVersion: '0.130.0',
        hostname: 'DEV-PC',
        os: 'Windows',
      );
      expect(ok.compatible, isTrue);
      expect(ok.upgradeRequired, isFalse);
      expect(ok.protocolVersion, 3);
      expect(ok.capabilities, contains('x25519_aead'));

      const HelloRequest legacyV1Client = HelloRequest(
        appVersion: '0.90.0',
        protocolVersion: 1,
        minProtocolVersion: 1,
      );
      final HelloResponse bad = HelloNegotiation.negotiate(
        request: legacyV1Client,
        hostAppVersion: '0.130.0',
      );
      expect(bad.compatible, isFalse);
      expect(bad.upgradeRequired, isTrue);
    });
  });
}
