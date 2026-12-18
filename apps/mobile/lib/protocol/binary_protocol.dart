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
  static const int needInput = 7;

  static bool isVideoOnlyStatus(int status) =>
      status == decodedOk || status == codecError || status == needInput;
}

/// Fixed 16-byte metadata struct returned from native `VideoCryptoBridge.decryptAndDecode`,
/// optionally followed by a 4-byte uint32 BE `mediaBytes` count for video-only statuses:
/// - byte 0: `status` ([FusedDecodeStatus])
/// - byte 1: `codecId` ([FrameCodec])
/// - byte 2: `packedFlags` (`frameFlags & 0x3F` | `(needKeyframe ? 0x40 : 0)` | `(rendered ? 0x80 : 0)`)
/// - byte 3: `outerFlags` ([ProtocolFlags])
/// - bytes 4..5: `width` (uint16 BE)
/// - bytes 6..7: `height` (uint16 BE)
/// - bytes 8..11: `textureId` (int32 BE, `-1` if none)
/// - bytes 12..15: `elapsedUs` (uint32 BE)
/// - bytes 16..19 (optional, video-only statuses): `mediaBytes` (uint32 BE)
class FusedDecodeMetadata {
  static const int byteSize = 16;
  static const int extendedByteSize = 20;
  static const int packedFlagNeedKeyframe = 0x40;
  static const int packedFlagRendered = 0x80;

  final int status;
  final int codecId;
  final int frameFlags;
  final bool rendered;
  final bool needKeyframe;
  final int outerFlags;
  final int width;
  final int height;
  final int textureId;
  final int elapsedUs;
  final int mediaBytes;

  const FusedDecodeMetadata({
    required this.status,
    required this.codecId,
    required this.frameFlags,
    required this.rendered,
    this.needKeyframe = false,
    required this.outerFlags,
    required this.width,
    required this.height,
    required this.textureId,
    required this.elapsedUs,
    this.mediaBytes = 0,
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
    final int mediaBytes = (FusedDecodeStatus.isVideoOnlyStatus(status) &&
            data.lengthInBytes >= extendedByteSize)
        ? data.getUint32(16, Endian.big)
        : 0;
    return FusedDecodeMetadata(
      status: status,
      codecId: codecId,
      frameFlags: packedFlags & 0x3F,
      needKeyframe: (packedFlags & packedFlagNeedKeyframe) != 0,
      rendered: (packedFlags & packedFlagRendered) != 0,
      outerFlags: outerFlags,
      width: width,
      height: height,
      textureId: textureId,
      elapsedUs: elapsedUs,
      mediaBytes: mediaBytes,
    );
  }

  Uint8List encode({bool includeMediaBytes = false}) {
    final bool writeMedia = includeMediaBytes || mediaBytes > 0;
    final ByteData bd = ByteData(writeMedia ? extendedByteSize : byteSize);
    bd.setUint8(0, status & 0xFF);
    bd.setUint8(1, codecId & 0xFF);
    int packed = frameFlags & 0x3F;
    if (needKeyframe) packed |= packedFlagNeedKeyframe;
    if (rendered) packed |= packedFlagRendered;
    bd.setUint8(2, packed);
    bd.setUint8(3, outerFlags & 0xFF);
    bd.setUint16(4, width.clamp(0, 65535), Endian.big);
    bd.setUint16(6, height.clamp(0, 65535), Endian.big);
    bd.setInt32(8, textureId, Endian.big);
    bd.setUint32(12, elapsedUs.clamp(0, 0xFFFFFFFF), Endian.big);
    if (writeMedia) {
      bd.setUint32(16, mediaBytes.clamp(0, 0xFFFFFFFF), Endian.big);
    }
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

  /// Actual decrypted media byte length (populated in fused mode so bitrate
  /// telemetry reports real Mbps even though [plaintext] is empty).
  final int mediaByteCount;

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
  final bool nativeNeedInput;
  final bool nativeNeedKeyframe;

  const DecryptedVideoFrame({
    required this.seq,
    required this.outerFlags,
    required this.plaintext,
    this.parsed,
    this.decryptTimeUs = 0,
    this.queueDepth = 0,
    this.droppedDelta = 0,
    this.receivedAtUs = 0,
    this.mediaByteCount = 0,
    this.isNativeDecoded = false,
    this.nativeTextureId,
    this.nativeWidth = 0,
    this.nativeHeight = 0,
    this.nativeRendered = false,
    this.nativeCodecId,
    this.nativeFrameFlags = 0,
    this.nativeCodecError = false,
    this.nativeNeedInput = false,
    this.nativeNeedKeyframe = false,
  });

  bool get isEnvelope => (outerFlags & ProtocolFlags.frameMeta) != 0;
  int get codec => nativeCodecId ?? parsed?.codec ?? FrameCodec.jpeg;
  bool get isDirtyRects =>
      parsed?.isDirtyRects ?? ((nativeFrameFlags & FrameFlags.dirtyRects) != 0);
  int get telemetryByteCount =>
      mediaByteCount > 0 ? mediaByteCount : plaintext.length;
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
