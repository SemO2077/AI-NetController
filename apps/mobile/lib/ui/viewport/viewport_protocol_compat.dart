import 'dart:typed_data';

import '../../protocol/binary_protocol.dart';

const int magicByte0 = kMagicByte0;
const int magicByte1 = kMagicByte1;

enum StreamOpcode {
  ping(0x01), // 1 (0x01)
  telemetry(0x02), // 2 (0x02)
  frame(0x03), // 3 (0x03)
  shell(0x04), // 4 (0x04)
  hitl(0x05), // 5 (0x05)
  auth(0x06), // 6 (0x06)
  clip(0x07), // 7 (0x07)
  input(0x08), // 8 (0x08)
  audio(0x09), // 9 (0x09)
  viewportResize(0x0A), // 10 (0x0A) - Bidirectional Resolution Matching
  llmStream(0x0B), // 11 (0x0B)
  fileTransfer(0x0C), // 12 (0x0C)
  displayEnum(0x0D), // 13 (0x0D)
  frameAck(0x0E), // 14 (0x0E)
  frameSync(0xED), // 237 (0xED)
  error(0xEE); // 238 (0xEE)

  final int code;
  const StreamOpcode(this.code);

  static StreamOpcode? fromCode(int code) {
    for (final op in StreamOpcode.values) {
      if (op.code == code) return op;
    }
    return null;
  }
}

class StreamBinaryPacket {
  final StreamOpcode opcode;
  final int flags;
  final int seqId;
  final Uint8List payload;

  StreamBinaryPacket(this.opcode, this.flags, this.seqId, this.payload);

  static StreamBinaryPacket? parse(Uint8List bytes) {
    final ProtocolPacket? parsed = parsePacket(bytes);
    if (parsed == null) return null;
    final opcode = StreamOpcode.fromCode(parsed.opcode);
    if (opcode == null) return null;
    return StreamBinaryPacket(opcode, parsed.flags, parsed.seq, parsed.payload);
  }

  static Uint8List pack(
    StreamOpcode opcode,
    int seqId,
    Uint8List payload, {
    int flags = 0,
  }) {
    return packPacket(opcode.code, payload, flags: flags, seq: seqId);
  }

  /// Packs 0x0A VIEWPORT_RESIZE control payload containing target width and height
  static Uint8List packViewportResize(int width, int height, {int seqId = 1}) {
    final payload = Uint8List(8);
    final view = ByteData.sublistView(payload);
    view.setUint32(0, width, Endian.big);
    view.setUint32(4, height, Endian.big);
    return pack(StreamOpcode.viewportResize, seqId, payload);
  }
}
