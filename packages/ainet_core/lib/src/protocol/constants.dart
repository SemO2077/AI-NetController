/// Wire Protocol v2/v3 constants shared across Host Daemon, Desktop GUI,
/// Android Mobile Companion, and Dart CLI.
library;

/// Canonical 2-byte wire magic signature (`0xC5, 0x71`).
const int kMagicByte0 = 0xC5;
const int kMagicByte1 = 0x71;
const List<int> kMagicBytes = <int>[kMagicByte0, kMagicByte1];

/// Fixed outer 12-byte header size (`!2sBBII`).
const int kHeaderSize = 12;

/// Maximum canonical binary payload size (10 MiB).
const int kMaxPayloadSize = 10 * 1024 * 1024;

/// Current Wire Protocol version & minimum backward-compatible version.
const int kProtocolVersion = 3;
const int kMinProtocolVersion = 2;

/// Default network ports & LAN UDP discovery constants.
const int kDefaultWsPort = 8765;
const int kDefaultDiscoveryUdpPort = 8766;
const String kDiscoveryProtocolToken = 'CST_DISCOVER_V1';

/// Protocol v2 frame envelope & dirty-rect constants.
const int kEnvelopeVersion = 1;
const int kFrameEnvelopeHeaderSize = 18;
const int kDirtyRectTileHeaderSize = 12;
const int kMaxDirtyRectCount = 64;
const int kFrameAckV1Size = 4;
const int kFrameAckV2Size = 12;

/// Fragmentation constants.
const int kFragmentHeaderSize = 12;
const int kDefaultMaxChunkSize = 64 * 1024;
const Duration kFragmentSessionTtl = Duration(seconds: 5);

/// Viewport negotiation bounds (`OP_VIEWPORT_RESIZE`).
const int kMinViewportWidth = 160;
const int kMaxViewportWidth = 7680;
const int kMinViewportHeight = 90;
const int kMaxViewportHeight = 4320;
const int kMinStreamQuality = 10;
const int kMaxStreamQuality = 100;
const int kMinStreamFps = 5;
const int kMaxStreamFps = 120;

const List<String> kValidChromaModes = <String>['auto', '444', '420'];
const List<String> kValidQualityModes = <String>['sharp', 'balanced', 'smooth'];

/// Canonical binary wire opcodes (`0x01`–`0xEE`).
abstract final class BinaryOpcode {
  static const int ping = 0x01;
  static const int telemetry = 0x02;
  static const int frame = 0x03;
  static const int shell = 0x04;
  static const int hitl = 0x05;
  static const int auth = 0x06;
  static const int clip = 0x07;
  static const int input = 0x08;
  static const int audio = 0x09;
  static const int viewportResize = 0x0A;
  static const int llmStream = 0x0B;
  static const int fileTransfer = 0x0C;
  static const int displayEnum = 0x0D;
  static const int frameAck = 0x0E;
  static const int aiControl = 0x0F;
  static const int hello = 0x10;
  static const int updateTrigger = 0x11;
  static const int frameSync = 0xED;
  static const int error = 0xEE;

  static const Set<int> knownOpcodes = <int>{
    ping,
    telemetry,
    frame,
    shell,
    hitl,
    auth,
    clip,
    input,
    audio,
    viewportResize,
    llmStream,
    fileTransfer,
    displayEnum,
    frameAck,
    aiControl,
    hello,
    updateTrigger,
    frameSync,
    error,
  };

  static bool isKnown(int opcode) => knownOpcodes.contains(opcode);
}

/// Outer 12-byte header flags bitmask.
abstract final class ProtocolFlags {
  static const int none = 0x00;
  static const int compressed = 0x01;
  static const int encrypted = 0x02;
  static const int isFragmented = 0x04;
  static const int isLastFragment = 0x08;
  static const int frameMeta = 0x10;
}

const int kFlagCompressed = ProtocolFlags.compressed;
const int kFlagEncrypted = ProtocolFlags.encrypted;
const int kFlagIsFragmented = ProtocolFlags.isFragmented;
const int kFlagIsLastFragment = ProtocolFlags.isLastFragment;
const int kFlagFrameMeta = ProtocolFlags.frameMeta;

/// Protocol v2/v3 media codec identifiers (lower 4 bits of `ver_codec`).
abstract final class FrameCodec {
  static const int jpeg = 0;
  static const int webp = 1;
  static const int h264AnnexB = 2;
  static const int hevcAnnexB = 3;

  static const Map<String, int> nameToId = <String, int>{
    'jpeg': jpeg,
    'jpg': jpeg,
    'webp': webp,
    'h264': h264AnnexB,
    'h264_annexb': h264AnnexB,
    'avc': h264AnnexB,
    'hevc': hevcAnnexB,
    'h265': hevcAnnexB,
    'hevc_annexb': hevcAnnexB,
  };

  static bool isValid(int codec) => codec >= jpeg && codec <= hevcAnnexB;

  static String nameOf(int codec) {
    return switch (codec) {
      jpeg => 'jpeg',
      webp => 'webp',
      h264AnnexB => 'h264',
      hevcAnnexB => 'hevc',
      _ => 'unknown($codec)',
    };
  }

  static int? idOf(String name) => nameToId[name.trim().toLowerCase()];
}

/// Protocol v2 frame envelope bitflags (`!BBHHQHBB` byte 1).
abstract final class FrameFlags {
  static const int none = 0x00;
  static const int keyframe = 0x01;
  static const int dirtyRects = 0x02;
  static const int chroma444 = 0x04;
  static const int settling = 0x08;
  static const int validMask = keyframe | dirtyRects | chroma444 | settling;
}
