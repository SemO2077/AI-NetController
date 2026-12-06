/// Mobile adapter over the shared [ainet_core] wire protocol.
///
/// All canonical constants, opcodes, header framing, packet/envelope types,
/// and Protocol v2 `OP_FRAME` envelope parsing live in
/// `package:ainet_core/protocol.dart`. Only the positional `encodeFrameAckV2`
/// shim and mobile's [DecryptedVideoFrame] video-pipeline carrier live here.
library;

import 'dart:typed_data';

import 'package:ainet_core/protocol.dart';

export 'package:ainet_core/protocol.dart'
    show
        BinaryOpcode,
        DirtyRectTile,
        FrameCodec,
        FrameEnvelopeHeader,
        FrameFlags,
        HitlApprovalEvent,
        ParsedFramePayload,
        ProtocolFlags,
        ProtocolHeader,
        ProtocolPacket,
        ShellResult,
        TelemetryData,
        kDirtyRectTileHeaderSize,
        kFlagFrameMeta,
        kFrameEnvelopeHeaderSize,
        kHeaderSize,
        kMagicByte0,
        kMagicByte1,
        kMaxDirtyRectCount,
        kMaxPayloadSize,
        packPacket,
        parseFrameEnvelopePayload,
        parseHeader,
        parsePacket,
        writeHeader;

/// Encodes an extended 12-byte big-endian `OP_FRAME_ACK` (`0x0E`) payload (`!IIHH`).
Uint8List encodeFrameAckV2(
  int seq,
  int decodeTimeUs,
  int queueDepth,
  int droppedDelta,
) {
  return packFrameAckV2(
    seq & 0xFFFFFFFF,
    decodeTimeUs: decodeTimeUs,
    queueDepth: queueDepth,
    droppedDelta: droppedDelta,
  );
}

/// Decrypted `OP_FRAME` payload paired with wire metadata & decrypt telemetry.
class DecryptedVideoFrame {
  final int seq;
  final int outerFlags;
  final Uint8List plaintext;
  final ParsedFramePayload? parsed;
  final int decryptTimeUs;
  final int queueDepth;
  final int droppedDelta;
  final int receivedAtUs;

  const DecryptedVideoFrame({
    required this.seq,
    required this.outerFlags,
    required this.plaintext,
    this.parsed,
    this.decryptTimeUs = 0,
    this.queueDepth = 0,
    this.droppedDelta = 0,
    this.receivedAtUs = 0,
  });

  bool get isEnvelope => (outerFlags & ProtocolFlags.frameMeta) != 0;
  int get codec => parsed?.codec ?? FrameCodec.jpeg;

  /// Returns contiguous still-image bytes (`JPEG` or `WebP`) when this frame
  /// represents a full non-dirty-rect image, or `null` for video/dirty-rect frames.
  Uint8List? get fullStillImageBytes {
    final p = parsed;
    if (p == null) {
      return plaintext.isNotEmpty ? plaintext : null;
    }
    if (p.isDirtyRects) return null;
    if (p.codec == FrameCodec.jpeg || p.codec == FrameCodec.webp) {
      return p.mediaBytes;
    }
    return null;
  }
}
