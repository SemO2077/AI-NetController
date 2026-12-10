/// Mobile adapter over the shared [ainet_core] wire protocol.
///
/// All canonical constants, opcodes, header framing, packet/envelope types,
/// and Protocol v2 `OP_FRAME` envelope parsing live in
/// `package:ainet_core/protocol.dart`. Only the positional `encodeFrameAckV2`
/// shim, fused native decode metadata struct, and mobile's
/// [DecryptedVideoFrame] video-pipeline carrier live here.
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

/// Status codes returned by the native fused `VideoCryptoBridge.decryptAndDecode`.
abstract final class FusedDecodeStatus {
  static const int decodedOk = 0;
  static const int aeadFail = 1;
  static const int fallback = 2;
  static const int fragmentedPlaintext = 3;
  static const int plaintextFrame = 4;
  static const int headerError = 5;
  static const int codecError = 6;
}

/// Fixed 16-byte metadata struct returned from native `VideoCryptoBridge.decryptAndDecode`:
/// - byte 0: `status` ([FusedDecodeStatus])
/// - byte 1: `codecId` ([FrameCodec])
/// - byte 2: `packedFlags` (`frameFlags & 0x7F` | `(rendered ? 0x80 : 0)`)
/// - byte 3: `outerFlags` ([ProtocolFlags])
/// - bytes 4..5: `width` (uint16 BE)
/// - bytes 6..7: `height` (uint16 BE)
/// - bytes 8..11: `textureId` (int32 BE, `-1` if none)
/// - bytes 12..15: `elapsedUs` (uint32 BE)
class FusedDecodeMetadata {
  static const int byteSize = 16;

  final int status;
  final int codecId;
  final int frameFlags;
  final bool rendered;
  final int outerFlags;
  final int width;
  final int height;
  final int textureId;
  final int elapsedUs;

  const FusedDecodeMetadata({
    required this.status,
    required this.codecId,
    required this.frameFlags,
    required this.rendered,
    required this.outerFlags,
    required this.width,
    required this.height,
    required this.textureId,
    required this.elapsedUs,
  });

  bool get isKeyframe => (frameFlags & FrameFlags.keyframe) != 0;

  static FusedDecodeMetadata? fromBytes(ByteData data) {
    if (data.lengthInBytes < byteSize) return null;
    final int status = data.getUint8(0);
    final int codecId = data.getUint8(1);
    final int packedFlags = data.getUint8(2);
    final int outerFlags = data.getUint8(3);
    final int width = data.getUint16(4, Endian.big);
    final int height = data.getUint16(6, Endian.big);
    final int textureId = data.getInt32(8, Endian.big);
    final int elapsedUs = data.getUint32(12, Endian.big);
    return FusedDecodeMetadata(
      status: status,
      codecId: codecId,
      frameFlags: packedFlags & 0x7F,
      rendered: (packedFlags & 0x80) != 0,
      outerFlags: outerFlags,
      width: width,
      height: height,
      textureId: textureId,
      elapsedUs: elapsedUs,
    );
  }

  Uint8List encode() {
    final ByteData bd = ByteData(byteSize);
    bd.setUint8(0, status & 0xFF);
    bd.setUint8(1, codecId & 0xFF);
    bd.setUint8(2, (frameFlags & 0x7F) | (rendered ? 0x80 : 0));
    bd.setUint8(3, outerFlags & 0xFF);
    bd.setUint16(4, width.clamp(0, 65535), Endian.big);
    bd.setUint16(6, height.clamp(0, 65535), Endian.big);
    bd.setInt32(8, textureId, Endian.big);
    bd.setUint32(12, elapsedUs.clamp(0, 0xFFFFFFFF), Endian.big);
    return bd.buffer.asUint8List();
  }
}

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

  /// True when the native fused `VideoCryptoBridge.decryptAndDecode` pipeline
  /// decrypted and enqueued the video frame directly onto a `SurfaceProducer`.
  final bool isNativeDecoded;
  final int? nativeTextureId;
  final int nativeWidth;
  final int nativeHeight;
  final bool nativeRendered;
  final int? nativeCodecId;
  final int nativeFrameFlags;
  final bool nativeCodecError;

  const DecryptedVideoFrame({
    required this.seq,
    required this.outerFlags,
    required this.plaintext,
    this.parsed,
    this.decryptTimeUs = 0,
    this.queueDepth = 0,
    this.droppedDelta = 0,
    this.receivedAtUs = 0,
    this.isNativeDecoded = false,
    this.nativeTextureId,
    this.nativeWidth = 0,
    this.nativeHeight = 0,
    this.nativeRendered = false,
    this.nativeCodecId,
    this.nativeFrameFlags = 0,
    this.nativeCodecError = false,
  });

  bool get isEnvelope => (outerFlags & ProtocolFlags.frameMeta) != 0;
  int get codec => nativeCodecId ?? parsed?.codec ?? FrameCodec.jpeg;
  bool get isKeyframe =>
      isNativeDecoded
          ? (nativeFrameFlags & FrameFlags.keyframe) != 0
          : (parsed?.envelope?.isKeyframe ?? false);

  /// Returns contiguous still-image bytes (`JPEG` or `WebP`) when this frame
  /// represents a full non-dirty-rect image, or `null` for video/dirty-rect frames.
  Uint8List? get fullStillImageBytes {
    if (isNativeDecoded) return null;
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
