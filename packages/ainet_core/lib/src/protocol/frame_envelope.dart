import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'constants.dart';

/// Decoded 18-byte Protocol v2/v3 `OP_FRAME` metadata envelope (`!BBHHQHBB`).
///
/// Exact binary layout (big-endian):
/// - byte 0: `(version << 4) | codecId`
/// - byte 1: `frameFlags`
/// - bytes 2..3: `width` (uint16)
/// - bytes 4..5: `height` (uint16)
/// - bytes 6..13: `captureTsUs` (uint64)
/// - bytes 14..15: `rectCount` (uint16)
/// - byte 16: `quality` (uint8)
/// - byte 17: `reserved` (uint8)
@immutable
class FrameEnvelope {
  final int version;
  final int codecId;
  final int frameFlags;
  final int width;
  final int height;
  final int captureTsUs;
  final int rectCount;
  final int quality;
  final int reserved;

  const FrameEnvelope({
    this.version = kEnvelopeVersion,
    required this.codecId,
    required this.frameFlags,
    required this.width,
    required this.height,
    required this.captureTsUs,
    this.rectCount = 0,
    this.quality = 80,
    this.reserved = 0,
  });

  bool get isKeyframe => (frameFlags & FrameFlags.keyframe) != 0;
  bool get isDirtyRects => (frameFlags & FrameFlags.dirtyRects) != 0;
  bool get isChroma444 => (frameFlags & FrameFlags.chroma444) != 0;
  bool get isSettling => (frameFlags & FrameFlags.settling) != 0;
  String get codecName => FrameCodec.nameOf(codecId);

  /// Encodes the 18-byte header into a fresh [Uint8List].
  Uint8List encodeHeader() {
    _validateEnvelopeFields(
      version: version,
      codecId: codecId,
      frameFlags: frameFlags,
      width: width,
      height: height,
      captureTsUs: captureTsUs,
      rectCount: rectCount,
      quality: quality,
      reserved: reserved,
    );
    final Uint8List out = Uint8List(kFrameEnvelopeHeaderSize);
    writeHeaderTo(out, 0);
    return out;
  }

  /// Writes the 18-byte header into [dst] at [offset].
  void writeHeaderTo(Uint8List dst, int offset) {
    if (offset < 0 || dst.length - offset < kFrameEnvelopeHeaderSize) {
      throw RangeError.range(
        offset,
        0,
        dst.length - kFrameEnvelopeHeaderSize,
        'offset',
      );
    }
    final ByteData bd = ByteData.sublistView(dst);
    bd.setUint8(offset, ((version & 0x0F) << 4) | (codecId & 0x0F));
    bd.setUint8(offset + 1, frameFlags & 0xFF);
    bd.setUint16(offset + 2, width, Endian.big);
    bd.setUint16(offset + 4, height, Endian.big);
    bd.setUint32(offset + 6, (captureTsUs >>> 32) & 0xFFFFFFFF, Endian.big);
    bd.setUint32(offset + 10, captureTsUs & 0xFFFFFFFF, Endian.big);
    bd.setUint16(offset + 14, rectCount, Endian.big);
    bd.setUint8(offset + 16, quality);
    bd.setUint8(offset + 17, reserved);
  }

  @override
  bool operator ==(Object other) {
    return other is FrameEnvelope &&
        other.version == version &&
        other.codecId == codecId &&
        other.frameFlags == frameFlags &&
        other.width == width &&
        other.height == height &&
        other.captureTsUs == captureTsUs &&
        other.rectCount == rectCount &&
        other.quality == quality &&
        other.reserved == reserved;
  }

  @override
  int get hashCode => Object.hash(
        version,
        codecId,
        frameFlags,
        width,
        height,
        captureTsUs,
        rectCount,
        quality,
        reserved,
      );
}

/// Alias matching existing mobile code terminology.
typedef FrameEnvelopeHeader = FrameEnvelope;

/// Single dirty-rectangle encoded tile within a `DIRTY_RECTS` `OP_FRAME`.
@immutable
class DirtyRectTile {
  final int x;
  final int y;
  final int width;
  final int height;
  final Uint8List data;

  const DirtyRectTile({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.data,
  });
}

/// Decoded `OP_FRAME` payload with envelope, media bytes, and/or dirty-rect tiles.
@immutable
class ParsedFramePayload {
  final FrameEnvelope? envelope;
  final Uint8List? mediaBytes;
  final List<DirtyRectTile>? tiles;
  final int codec;

  const ParsedFramePayload({
    this.envelope,
    this.mediaBytes,
    this.tiles,
    required this.codec,
  });

  bool get isDirtyRects => tiles != null;
}

/// Parsed `OP_FRAME_ACK` (`0x0E`) feedback from client.
@immutable
class FrameAckV2 {
  final int ackSeq;
  final int decodeTimeUs;
  final int queueDepth;
  final int droppedDelta;
  final bool isV2;

  const FrameAckV2({
    required this.ackSeq,
    this.decodeTimeUs = 0,
    this.queueDepth = 0,
    this.droppedDelta = 0,
    this.isV2 = false,
  });

  @override
  bool operator ==(Object other) {
    return other is FrameAckV2 &&
        other.ackSeq == ackSeq &&
        other.decodeTimeUs == decodeTimeUs &&
        other.queueDepth == queueDepth &&
        other.droppedDelta == droppedDelta &&
        other.isV2 == isV2;
  }

  @override
  int get hashCode =>
      Object.hash(ackSeq, decodeTimeUs, queueDepth, droppedDelta, isV2);
}

/// Validated streaming preferences & v2 capabilities from `OP_VIEWPORT_RESIZE`.
@immutable
class NormalizedClientCaps {
  final int capV;
  final bool frameEnvelope;
  final bool dirtyRects;
  final List<String> codecs;
  final String chroma;
  final String qualityMode;
  final int? width;
  final int? height;
  final int? maxWidth;
  final int? maxHeight;
  final int? quality;
  final int? fps;
  final bool? streamEnabled;
  final bool? frameAck;
  final int? monitor;
  final bool snapshot;
  final String? codecPreference;
  final bool? cursorEnabled;

  const NormalizedClientCaps({
    required this.capV,
    required this.frameEnvelope,
    required this.dirtyRects,
    required this.codecs,
    required this.chroma,
    required this.qualityMode,
    this.width,
    this.height,
    this.maxWidth,
    this.maxHeight,
    this.quality,
    this.fps,
    this.streamEnabled,
    this.frameAck,
    this.monitor,
    this.snapshot = false,
    this.codecPreference,
    this.cursorEnabled,
  });
}

const Set<String> kValidCodecPreferences = <String>{
  'auto',
  'hevc',
  'h264',
  'jpeg',
};

void _validateEnvelopeFields({
  required int version,
  required int codecId,
  required int frameFlags,
  required int width,
  required int height,
  required int captureTsUs,
  required int rectCount,
  required int quality,
  required int reserved,
}) {
  if (version != kEnvelopeVersion) {
    throw ArgumentError.value(version, 'version', 'Unsupported envelope version');
  }
  if (!FrameCodec.isValid(codecId)) {
    throw ArgumentError.value(codecId, 'codecId', 'Unsupported codecId');
  }
  if (frameFlags < 0 || frameFlags > 0xFF) {
    throw ArgumentError.value(frameFlags, 'frameFlags', 'Invalid frameFlags');
  }
  if (width < 1 ||
      width > kMaxViewportWidth ||
      height < 1 ||
      height > kMaxViewportHeight) {
    throw ArgumentError(
      'Invalid frame dimensions: ${width}x$height (max ${kMaxViewportWidth}x$kMaxViewportHeight)',
    );
  }
  if (captureTsUs < 0) {
    throw ArgumentError.value(captureTsUs, 'captureTsUs', 'Must be non-negative');
  }
  if (rectCount < 0 || rectCount > 0xFFFF) {
    throw ArgumentError.value(rectCount, 'rectCount', 'Must be 0..65535');
  }
  if ((frameFlags & FrameFlags.dirtyRects) != 0) {
    if (rectCount < 1 || rectCount > kMaxDirtyRectCount) {
      throw ArgumentError(
        'DIRTY_RECTS frame requires 1..$kMaxDirtyRectCount rects, got $rectCount',
      );
    }
    if (codecId != FrameCodec.jpeg && codecId != FrameCodec.webp) {
      throw ArgumentError(
        'DIRTY_RECTS frames only support JPEG or WebP tile payloads',
      );
    }
  } else if (rectCount != 0) {
    throw ArgumentError(
      'Non-dirty-rect frame must have rectCount == 0, got $rectCount',
    );
  }
  if (quality < 0 || quality > 100) {
    throw ArgumentError.value(quality, 'quality', 'Must be 0..100');
  }
  if (reserved < 0 || reserved > 0xFF) {
    throw ArgumentError.value(reserved, 'reserved', 'Must be 0..255');
  }
}

/// Packs an 18-byte [FrameEnvelope] header followed by [payload] (or packed tiles).
Uint8List packFrameEnvelope({
  required int codecId,
  required int frameFlags,
  required int width,
  required int height,
  required int captureTsUs,
  required Uint8List payload,
  int rectCount = 0,
  int quality = 80,
  int version = kEnvelopeVersion,
  int reserved = 0,
}) {
  if (payload.isEmpty) {
    throw ArgumentError('FrameEnvelope payload must not be empty');
  }
  if (kFrameEnvelopeHeaderSize + payload.length > kMaxPayloadSize) {
    throw ArgumentError(
      'FrameEnvelope + payload exceeds kMaxPayloadSize ($kMaxPayloadSize bytes)',
    );
  }
  final FrameEnvelope env = FrameEnvelope(
    version: version,
    codecId: codecId,
    frameFlags: frameFlags,
    width: width,
    height: height,
    captureTsUs: captureTsUs,
    rectCount: rectCount,
    quality: quality,
    reserved: reserved,
  );
  _validateEnvelopeFields(
    version: version,
    codecId: codecId,
    frameFlags: frameFlags,
    width: width,
    height: height,
    captureTsUs: captureTsUs,
    rectCount: rectCount,
    quality: quality,
    reserved: reserved,
  );
  final Uint8List out = Uint8List(kFrameEnvelopeHeaderSize + payload.length);
  env.writeHeaderTo(out, 0);
  out.setRange(kFrameEnvelopeHeaderSize, out.length, payload);
  return out;
}

/// Unpacks and strictly validates an 18-byte [FrameEnvelope] and body view.
({FrameEnvelope envelope, Uint8List body}) unpackFrameEnvelope(Uint8List data) {
  if (data.length < kFrameEnvelopeHeaderSize) {
    throw FormatException(
      'Truncated FrameEnvelope: expected >= $kFrameEnvelopeHeaderSize bytes, got ${data.length}',
    );
  }
  if (data.length > kMaxPayloadSize) {
    throw FormatException(
      'FrameEnvelope exceeds kMaxPayloadSize (${data.length} > $kMaxPayloadSize)',
    );
  }

  final ByteData bd = ByteData.sublistView(data);
  final int verCodec = bd.getUint8(0);
  final int version = (verCodec >> 4) & 0x0F;
  final int codecId = verCodec & 0x0F;
  final int frameFlags = bd.getUint8(1);
  final int width = bd.getUint16(2, Endian.big);
  final int height = bd.getUint16(4, Endian.big);
  final int tsHi = bd.getUint32(6, Endian.big);
  final int tsLo = bd.getUint32(10, Endian.big);
  final int captureTsUs = (tsHi << 32) | tsLo;
  final int rectCount = bd.getUint16(14, Endian.big);
  final int quality = bd.getUint8(16);
  final int reserved = bd.getUint8(17);

  _validateEnvelopeFields(
    version: version,
    codecId: codecId,
    frameFlags: frameFlags,
    width: width,
    height: height,
    captureTsUs: captureTsUs,
    rectCount: rectCount,
    quality: quality,
    reserved: reserved,
  );

  final Uint8List body = Uint8List.sublistView(data, kFrameEnvelopeHeaderSize);
  if (body.isEmpty) {
    throw const FormatException('FrameEnvelope body is empty');
  }

  return (
    envelope: FrameEnvelope(
      version: version,
      codecId: codecId,
      frameFlags: frameFlags,
      width: width,
      height: height,
      captureTsUs: captureTsUs,
      rectCount: rectCount,
      quality: quality,
      reserved: reserved,
    ),
    body: body,
  );
}

/// Serializes 1..64 [DirtyRectTile] records (`!HHHHI` + tile data) with strict bounds validation.
Uint8List packDirtyRectTiles(
  List<DirtyRectTile> tiles, {
  required int frameWidth,
  required int frameHeight,
}) {
  if (tiles.isEmpty) {
    throw ArgumentError('At least 1 DirtyRectTile is required');
  }
  if (tiles.length > kMaxDirtyRectCount) {
    throw ArgumentError(
      'Too many dirty rect tiles: ${tiles.length} > $kMaxDirtyRectCount',
    );
  }
  if (frameWidth < 1 ||
      frameWidth > kMaxViewportWidth ||
      frameHeight < 1 ||
      frameHeight > kMaxViewportHeight) {
    throw ArgumentError('Invalid frame bounds: ${frameWidth}x$frameHeight');
  }

  int totalLen = 0;
  for (final DirtyRectTile tile in tiles) {
    if (tile.data.isEmpty) {
      throw ArgumentError('DirtyRectTile data must be non-empty');
    }
    if (tile.x < 0 || tile.y < 0 || tile.width <= 0 || tile.height <= 0) {
      throw ArgumentError(
        'Invalid tile geometry: (${tile.x}, ${tile.y}, ${tile.width}, ${tile.height})',
      );
    }
    if (tile.x + tile.width > frameWidth || tile.y + tile.height > frameHeight) {
      throw ArgumentError(
        'Tile (${tile.x}, ${tile.y}, ${tile.width}x${tile.height}) exceeds frame ${frameWidth}x$frameHeight',
      );
    }
    totalLen += kDirtyRectTileHeaderSize + tile.data.length;
    if (kFrameEnvelopeHeaderSize + totalLen > kMaxPayloadSize) {
      throw ArgumentError('Packed dirty-rect tiles exceed kMaxPayloadSize');
    }
  }

  final Uint8List out = Uint8List(totalLen);
  final ByteData bd = ByteData.sublistView(out);
  int offset = 0;
  for (final DirtyRectTile tile in tiles) {
    bd.setUint16(offset, tile.x, Endian.big);
    bd.setUint16(offset + 2, tile.y, Endian.big);
    bd.setUint16(offset + 4, tile.width, Endian.big);
    bd.setUint16(offset + 6, tile.height, Endian.big);
    bd.setUint32(offset + 8, tile.data.length, Endian.big);
    offset += kDirtyRectTileHeaderSize;
    out.setRange(offset, offset + tile.data.length, tile.data);
    offset += tile.data.length;
  }
  return out;
}

/// Unpacks and validates all dirty-rect tile records against [envelope].
List<DirtyRectTile> unpackDirtyRectTiles(Uint8List body, FrameEnvelope envelope) {
  if (!envelope.isDirtyRects) {
    throw ArgumentError('Envelope does not have FrameFlags.dirtyRects set');
  }
  if (envelope.rectCount < 1 || envelope.rectCount > kMaxDirtyRectCount) {
    throw ArgumentError('Invalid envelope rectCount: ${envelope.rectCount}');
  }

  final ByteData bd = ByteData.sublistView(body);
  final List<DirtyRectTile> tiles = <DirtyRectTile>[];
  int offset = 0;
  final int total = body.length;

  for (int idx = 0; idx < envelope.rectCount; idx++) {
    if (offset + kDirtyRectTileHeaderSize > total) {
      throw FormatException('Truncated tile header at tile index $idx');
    }
    final int x = bd.getUint16(offset, Endian.big);
    final int y = bd.getUint16(offset + 2, Endian.big);
    final int tw = bd.getUint16(offset + 4, Endian.big);
    final int th = bd.getUint16(offset + 6, Endian.big);
    final int tlen = bd.getUint32(offset + 8, Endian.big);
    offset += kDirtyRectTileHeaderSize;

    if (tw <= 0 || th <= 0) {
      throw FormatException('Zero-sized tile at index $idx: ${tw}x$th');
    }
    if (x + tw > envelope.width || y + th > envelope.height) {
      throw FormatException(
        'Tile $idx ($x,$y ${tw}x$th) out of frame bounds ${envelope.width}x${envelope.height}',
      );
    }
    if (tlen == 0 || tlen > total - offset) {
      throw FormatException(
        'Invalid or truncated tile payload length $tlen at index $idx',
      );
    }
    final Uint8List tileBytes = Uint8List.sublistView(body, offset, offset + tlen);
    offset += tlen;
    tiles.add(
      DirtyRectTile(x: x, y: y, width: tw, height: th, data: tileBytes),
    );
  }

  if (offset != total) {
    throw FormatException(
      'Trailing bytes after dirty-rect tiles: ${total - offset} unparsed bytes',
    );
  }
  return List<DirtyRectTile>.unmodifiable(tiles);
}

/// Non-throwing convenience decoder matching mobile's `parseFrameEnvelopePayload`.
ParsedFramePayload? parseFrameEnvelopePayload(Uint8List plaintext) {
  try {
    final (:envelope, :body) = unpackFrameEnvelope(plaintext);
    if (!envelope.isDirtyRects) {
      return ParsedFramePayload(
        envelope: envelope,
        mediaBytes: body,
        codec: envelope.codecId,
      );
    }
    final List<DirtyRectTile> tiles = unpackDirtyRectTiles(body, envelope);
    return ParsedFramePayload(
      envelope: envelope,
      tiles: tiles,
      codec: envelope.codecId,
    );
  } catch (_) {
    return null;
  }
}

/// Packs the 12-byte `OP_FRAME_ACK` (`0x0E`) v2 payload (`!IIHH`).
Uint8List packFrameAckV2(
  int ackSeq, {
  int decodeTimeUs = 0,
  int queueDepth = 0,
  int droppedDelta = 0,
}) {
  final Uint8List buf = Uint8List(kFrameAckV2Size);
  final ByteData bd = ByteData.sublistView(buf);
  bd.setUint32(0, ackSeq.clamp(0, 0xFFFFFFFF), Endian.big);
  bd.setUint32(4, decodeTimeUs.clamp(0, 0xFFFFFFFF), Endian.big);
  bd.setUint16(8, queueDepth.clamp(0, 0xFFFF), Endian.big);
  bd.setUint16(10, droppedDelta.clamp(0, 0xFFFF), Endian.big);
  return buf;
}

/// Parses `OP_FRAME_ACK` (`0x0E`) in 4-byte `!I`, 12-byte `!IIHH`, or JSON format.
FrameAckV2? parseFrameAck(Uint8List payload) {
  if (payload.isEmpty) return null;

  int firstNonWs = 0;
  while (firstNonWs < payload.length &&
      (payload[firstNonWs] == 0x20 ||
          payload[firstNonWs] == 0x09 ||
          payload[firstNonWs] == 0x0A ||
          payload[firstNonWs] == 0x0D)) {
    firstNonWs++;
  }
  final bool looksJson =
      firstNonWs < payload.length && payload[firstNonWs] == 0x7B; // '{'

  if (payload.length == kFrameAckV2Size && !looksJson) {
    final ByteData bd = ByteData.sublistView(payload);
    return FrameAckV2(
      ackSeq: bd.getUint32(0, Endian.big),
      decodeTimeUs: bd.getUint32(4, Endian.big),
      queueDepth: bd.getUint16(8, Endian.big),
      droppedDelta: bd.getUint16(10, Endian.big),
      isV2: true,
    );
  }

  if (payload.length == kFrameAckV1Size && !looksJson) {
    final ByteData bd = ByteData.sublistView(payload);
    return FrameAckV2(
      ackSeq: bd.getUint32(0, Endian.big),
      isV2: false,
    );
  }

  if (looksJson) {
    try {
      final Object? decoded = jsonDecode(utf8.decode(payload));
      if (decoded is! Map) return null;
      if (!decoded.containsKey('ack_seq')) return null;
      final int? ackSeq = _safeBoundedInt(decoded['ack_seq'], 0, 0xFFFFFFFF);
      if (ackSeq == null) return null;
      final int decUs =
          _safeBoundedInt(decoded['decode_time_us'], 0, 0xFFFFFFFF) ?? 0;
      final int qDepth =
          _safeBoundedInt(decoded['queue_depth'], 0, 0xFFFF) ?? 0;
      final int dropped =
          _safeBoundedInt(decoded['dropped_delta'], 0, 0xFFFF) ?? 0;
      final bool isV2 = decoded.containsKey('decode_time_us') ||
          decoded.containsKey('queue_depth') ||
          decoded.containsKey('dropped_delta');
      return FrameAckV2(
        ackSeq: ackSeq,
        decodeTimeUs: decUs,
        queueDepth: qDepth,
        droppedDelta: dropped,
        isV2: isV2,
      );
    } catch (_) {
      return null;
    }
  }

  return null;
}

int? _safeBoundedInt(Object? val, int lo, int hi) {
  if (val == null || val is bool) return null;
  if (val is num) {
    if (!val.isFinite) return null;
    return val.round().clamp(lo, hi);
  }
  if (val is String) {
    final double? parsed = double.tryParse(val.trim());
    if (parsed == null || !parsed.isFinite) return null;
    return parsed.round().clamp(lo, hi);
  }
  return null;
}

List<String> _normalizeCodecs(Object? rawCodecs) {
  if (rawCodecs is! List) return const <String>['jpeg'];
  final List<String> out = <String>[];
  final Set<String> seen = <String>{};
  for (final Object? item in rawCodecs) {
    if (item is! String) continue;
    final int? cid = FrameCodec.idOf(item);
    if (cid == null) continue;
    final String canonical = FrameCodec.nameOf(cid);
    if (seen.add(canonical)) {
      out.add(canonical);
    }
  }
  if (!seen.contains('jpeg')) {
    out.add('jpeg');
  }
  return List<String>.unmodifiable(out);
}

/// Validates and clamps `OP_VIEWPORT_RESIZE` (`0x0A`) JSON payloads, preserving
/// backward compatibility with v1 clients.
///
/// When [base] is provided, omitted fields inherit their previously negotiated
/// values so partial patches (e.g. `{"stream_enabled": true}`,
/// `{"width": 1920, "height": 1080}`, `{"monitor": 1}`) never wipe v2
/// streaming capabilities back to v1 legacy JPEG.
NormalizedClientCaps normalizeClientCaps(
  Map<String, dynamic> data, {
  NormalizedClientCaps? base,
}) {
  final bool hasCapV = data.containsKey('cap_v') && data['cap_v'] != null;
  final int capV =
      hasCapV ? (_safeBoundedInt(data['cap_v'], 1, 16) ?? 1) : (base?.capV ?? 1);

  final bool hasEnv =
      data.containsKey('frame_envelope') && data['frame_envelope'] != null;
  final Object? rawEnv = data['frame_envelope'];
  bool frameEnvelope;
  if (hasEnv) {
    frameEnvelope = rawEnv is bool ? rawEnv : rawEnv == true;
  } else if (hasCapV) {
    frameEnvelope = capV >= 2;
  } else {
    frameEnvelope = base?.frameEnvelope ?? (capV >= 2);
  }
  if (capV < 2 && rawEnv != true) {
    frameEnvelope = false;
  }

  final bool hasDirty =
      data.containsKey('dirty_rects') && data['dirty_rects'] != null;
  final Object? rawDirty = data['dirty_rects'];
  bool dirtyRects;
  if (hasDirty) {
    dirtyRects = rawDirty is bool ? rawDirty : rawDirty == true;
  } else if (hasCapV || hasEnv) {
    dirtyRects = capV >= 2 && frameEnvelope;
  } else {
    dirtyRects = base?.dirtyRects ?? (capV >= 2 && frameEnvelope);
  }
  if (!frameEnvelope) {
    dirtyRects = false;
  }

  final bool hasCodecs = data.containsKey('codecs') && data['codecs'] != null;
  final List<String> codecs;
  if (!frameEnvelope) {
    codecs = const <String>['jpeg'];
  } else if (hasCodecs) {
    codecs = _normalizeCodecs(data['codecs']);
  } else if (base != null && base.frameEnvelope) {
    codecs = base.codecs;
  } else {
    codecs = const <String>['jpeg'];
  }

  final bool hasChroma = data.containsKey('chroma') && data['chroma'] != null;
  final String chroma;
  if (hasChroma) {
    final String rawChroma = data['chroma'].toString().trim().toLowerCase();
    chroma = kValidChromaModes.contains(rawChroma) ? rawChroma : 'auto';
  } else {
    chroma = base?.chroma ?? 'auto';
  }

  final bool hasQMode =
      data.containsKey('quality_mode') && data['quality_mode'] != null;
  final String qualityMode;
  if (hasQMode) {
    final String rawQMode =
        data['quality_mode'].toString().trim().toLowerCase();
    qualityMode =
        kValidQualityModes.contains(rawQMode) ? rawQMode : 'balanced';
  } else {
    qualityMode = base?.qualityMode ?? 'balanced';
  }

  final bool hasMaxW =
      data.containsKey('max_width') && data['max_width'] != null;
  final bool hasMaxH =
      data.containsKey('max_height') && data['max_height'] != null;
  final int? maxWidth = hasMaxW
      ? _safeBoundedInt(
          data['max_width'],
          kMinViewportWidth,
          kMaxViewportWidth,
        )
      : base?.maxWidth;
  final int? maxHeight = hasMaxH
      ? _safeBoundedInt(
          data['max_height'],
          kMinViewportHeight,
          kMaxViewportHeight,
        )
      : base?.maxHeight;

  final bool hasW = data.containsKey('width') && data['width'] != null;
  final bool hasH = data.containsKey('height') && data['height'] != null;
  int? width = hasW
      ? _safeBoundedInt(
          data['width'],
          kMinViewportWidth,
          kMaxViewportWidth,
        )
      : base?.width;
  int? height = hasH
      ? _safeBoundedInt(
          data['height'],
          kMinViewportHeight,
          kMaxViewportHeight,
        )
      : base?.height;

  if (width != null && maxWidth != null && width > maxWidth) {
    width = maxWidth;
  }
  if (height != null && maxHeight != null && height > maxHeight) {
    height = maxHeight;
  }

  final bool hasQuality =
      data.containsKey('quality') && data['quality'] != null;
  final int? quality = hasQuality
      ? _safeBoundedInt(
          data['quality'],
          kMinStreamQuality,
          kMaxStreamQuality,
        )
      : base?.quality;

  final bool hasFps = data.containsKey('fps') && data['fps'] != null;
  final int? fps = hasFps
      ? _safeBoundedInt(data['fps'], kMinStreamFps, kMaxStreamFps)
      : base?.fps;

  final bool? streamEnabled =
      data.containsKey('stream_enabled') && data['stream_enabled'] != null
          ? data['stream_enabled'] == true
          : base?.streamEnabled;
  final bool? frameAck =
      data.containsKey('frame_ack') && data['frame_ack'] != null
          ? data['frame_ack'] == true
          : base?.frameAck;

  final bool hasMonitor =
      data.containsKey('monitor') && data['monitor'] != null;
  final int? monitor =
      hasMonitor ? _safeBoundedInt(data['monitor'], 1, 64) : base?.monitor;

  final bool snapshot = data['snapshot'] == true;

  final bool hasCodecPref =
      data.containsKey('codec_preference') && data['codec_preference'] != null;
  String? codecPreference = base?.codecPreference;
  if (hasCodecPref && data['codec_preference'] is String) {
    final String rawPref =
        (data['codec_preference'] as String).trim().toLowerCase();
    if (kValidCodecPreferences.contains(rawPref)) {
      codecPreference = rawPref;
    }
  }

  final bool hasCursor =
      data.containsKey('cursor_enabled') && data['cursor_enabled'] != null;
  final bool? cursorEnabled = hasCursor
      ? (data['cursor_enabled'] is bool
          ? data['cursor_enabled'] as bool
          : data['cursor_enabled'] == true)
      : base?.cursorEnabled;

  return NormalizedClientCaps(
    capV: capV,
    frameEnvelope: frameEnvelope,
    dirtyRects: dirtyRects,
    codecs: codecs,
    chroma: chroma,
    qualityMode: qualityMode,
    width: width,
    height: height,
    maxWidth: maxWidth,
    maxHeight: maxHeight,
    quality: quality,
    fps: fps,
    streamEnabled: streamEnabled,
    frameAck: frameAck,
    monitor: monitor,
    snapshot: snapshot,
    codecPreference: codecPreference,
    cursorEnabled: cursorEnabled,
  );
}
