import 'dart:async';
import 'dart:typed_data';
import 'binary_protocol.dart';

/// Network Edge-Case & Sub-MTU Application-Layer Fragmentation Engine
/// ---------------------------------------------------------------------
/// Eliminates TCP Head-of-Line Blocking and WebSocket Frame Buffer Overflow
/// when transmitting high-resolution 60 FPS JPEG desktop streams (up to 4MB)
/// across lossy or congested 802.11 Wi-Fi networks.

// Protocol Flag bit masks
const int kFlagCompressed = 0x01; // Bit 0: Gzip / Zlib Compressed
const int kFlagEncrypted = 0x02; // Bit 1: ChaCha20-Poly1305 AEAD
const int kFlagIsFragmented = 0x04; // Bit 2: Sub-MTU Chunked Packet
const int kFlagIsLastFragment = 0x08; // Bit 3: Terminal Chunk of Message

// Fragmentation sub-header size in bytes:
// [4 bytes Message ID] + [4 bytes Fragment Offset] + [4 bytes Total Message Length]
const int kFragmentHeaderSize = 12;

// Default chunk threshold: 64 KB (65,536 bytes)
const int kDefaultMaxChunkSize = 64 * 1024;

// Session TTL: incomplete chunks purged after 5 seconds
const Duration kFragmentSessionTtl = Duration(seconds: 5);

/// Shared interval-verified reassembly buffer used by [PacketReassembler] and `NetworkFramer`.
class FragmentAssemblySession {
  final int messageId;
  final int opcode;
  final int totalLength;
  final int baseFlags;
  final int baseSeq;
  final Uint8List buffer;

  // Sorted disjoint covered intervals `[start, end)` to prevent overlapping-chunk byte inflation.
  final List<({int start, int end})> _coveredIntervals = [];
  int bytesAccumulated = 0;
  DateTime lastActivity;

  FragmentAssemblySession({
    required this.messageId,
    required this.opcode,
    required this.totalLength,
    required this.baseFlags,
    required this.baseSeq,
  })  : buffer = Uint8List(totalLength),
        lastActivity = DateTime.now();

  /// Copies [chunk] at [offset] if within bounds and records newly covered bytes.
  ///
  /// Returns `true` when any previously uncovered byte range was filled.
  bool addChunk(int offset, Uint8List chunk) {
    final int end = offset + chunk.length;
    if (offset < 0 || chunk.isEmpty || end > totalLength) return false;
    buffer.setRange(offset, end, chunk);
    final int netNew = recordCoveredRange(offset, end);
    if (netNew > 0) {
      lastActivity = DateTime.now();
      return true;
    }
    return false;
  }

  /// Merges interval `[start, end)` and returns net newly covered bytes.
  int recordCoveredRange(int start, int end) {
    if (start >= end) return 0;
    final int prevCovered = bytesAccumulated;

    // Insert sorted by start, then coalesce overlapping/adjacent intervals in-place.
    int insertIdx = 0;
    while (insertIdx < _coveredIntervals.length &&
        _coveredIntervals[insertIdx].start < start) {
      insertIdx++;
    }
    _coveredIntervals.insert(insertIdx, (start: start, end: end));

    int writeIdx = 0;
    int total = 0;
    ({int start, int end}) current = _coveredIntervals[0];
    for (int i = 1; i < _coveredIntervals.length; i++) {
      final next = _coveredIntervals[i];
      if (next.start <= current.end) {
        if (next.end > current.end) {
          current = (start: current.start, end: next.end);
        }
      } else {
        _coveredIntervals[writeIdx++] = current;
        total += current.end - current.start;
        current = next;
      }
    }
    _coveredIntervals[writeIdx++] = current;
    total += current.end - current.start;
    _coveredIntervals.length = writeIdx;

    bytesAccumulated = total;
    return total - prevCovered;
  }

  bool get isComplete =>
      bytesAccumulated == totalLength &&
      _coveredIntervals.length == 1 &&
      _coveredIntervals[0].start == 0 &&
      _coveredIntervals[0].end == totalLength;
}

/// Slices oversized binary frames (e.g. 2MB JPEG frames) into sub-64KB chunks
class PacketFragmenter {
  static int _nextControlMessageId = 1000;
  static int _nextVideoMessageId = 1;

  /// Fragments an arbitrary payload into a list of framed packets
  static List<Uint8List> slice({
    required int opcode,
    required Uint8List payload,
    int maxChunkSize = kDefaultMaxChunkSize,
    int flags = 0,
    int seq = 0,
  }) {
    if (maxChunkSize <= 0) {
      throw ArgumentError.value(maxChunkSize, 'maxChunkSize', 'Must be positive');
    }
    // If payload is already under threshold, send as single unfragmented packet
    if (payload.length <= maxChunkSize) {
      return [packPacket(opcode, payload, flags: flags, seq: seq)];
    }

    final int messageId;
    if (opcode == BinaryOpcode.frame) {
      _nextVideoMessageId =
          (_nextVideoMessageId >= 0x7FFFFFFE) ? 1 : (_nextVideoMessageId + 1);
      messageId = _nextVideoMessageId;
    } else {
      _nextControlMessageId = (_nextControlMessageId >= 0x7FFFFFFE)
          ? 1000
          : (_nextControlMessageId + 1);
      messageId = _nextControlMessageId;
    }
    final int totalLength = payload.length;
    final List<Uint8List> packets = [];

    int offset = 0;
    while (offset < totalLength) {
      final int chunkSize = (offset + maxChunkSize > totalLength)
          ? totalLength - offset
          : maxChunkSize;
      final bool isLast = (offset + chunkSize >= totalLength);

      final int fragmentFlags =
          flags | kFlagIsFragmented | (isLast ? kFlagIsLastFragment : 0);
      final int packetPayloadLength = kFragmentHeaderSize + chunkSize;

      final Uint8List framedPacket =
          Uint8List(kHeaderSize + packetPayloadLength);
      writeHeader(
        framedPacket,
        opcode: opcode,
        payloadLength: packetPayloadLength,
        flags: fragmentFlags,
        seq: seq,
      );

      // 12-byte Fragmentation Sub-Header (zero-alloc big-endian write)
      framedPacket[kHeaderSize + 0] = (messageId >>> 24) & 0xFF;
      framedPacket[kHeaderSize + 1] = (messageId >>> 16) & 0xFF;
      framedPacket[kHeaderSize + 2] = (messageId >>> 8) & 0xFF;
      framedPacket[kHeaderSize + 3] = messageId & 0xFF;
      framedPacket[kHeaderSize + 4] = (offset >>> 24) & 0xFF;
      framedPacket[kHeaderSize + 5] = (offset >>> 16) & 0xFF;
      framedPacket[kHeaderSize + 6] = (offset >>> 8) & 0xFF;
      framedPacket[kHeaderSize + 7] = offset & 0xFF;
      framedPacket[kHeaderSize + 8] = (totalLength >>> 24) & 0xFF;
      framedPacket[kHeaderSize + 9] = (totalLength >>> 16) & 0xFF;
      framedPacket[kHeaderSize + 10] = (totalLength >>> 8) & 0xFF;
      framedPacket[kHeaderSize + 11] = totalLength & 0xFF;

      // Chunk Payload (Zero-allocation range copy)
      framedPacket.setRange(
        kHeaderSize + kFragmentHeaderSize,
        kHeaderSize + packetPayloadLength,
        payload,
        offset,
      );

      packets.add(framedPacket);
      offset += chunkSize;
    }

    return packets;
  }
}

/// Reassembles streaming fragmented chunks into complete ProtocolPackets
class PacketReassembler {
  static const int _maxActiveSessions = 32;
  static const int _maxTotalBufferedBytes = 32 * 1024 * 1024;

  final Map<(int, int), FragmentAssemblySession> _sessions = {};
  final StreamController<ProtocolPacket> _completePacketStream =
      StreamController<ProtocolPacket>.broadcast();
  final StreamController<int> _frameSyncRequestStream =
      StreamController<int>.broadcast();
  Timer? _cleanupTimer;
  int _lastVideoMessageId = 0;
  int _totalBufferedBytes = 0;
  bool _isDisposed = false;

  Stream<ProtocolPacket> get onPacketReassembled =>
      _completePacketStream.stream;
  Stream<int> get onFrameSyncRequested => _frameSyncRequestStream.stream;

  PacketReassembler();

  void _ensureCleanupTimer() {
    if (_isDisposed || _cleanupTimer != null || _sessions.isEmpty) return;
    // Periodic garbage collection for aborted transmissions (1s for fast keyframe recovery)
    _cleanupTimer = Timer.periodic(
        const Duration(seconds: 1), (_) => _purgeStaleSessions());
  }

  void _stopCleanupTimerIfIdle() {
    if (_sessions.isEmpty) {
      _cleanupTimer?.cancel();
      _cleanupTimer = null;
    }
  }

  /// Ingests a raw network buffer. Returns the reassembled [ProtocolPacket]
  /// if this chunk completed a message, or if it was an unfragmented packet.
  ProtocolPacket? ingestBytes(Uint8List rawBytes) {
    if (_isDisposed) return null;
    final ProtocolHeader? header = parseHeader(rawBytes);
    if (header == null ||
        rawBytes.length != kHeaderSize + header.payloadLength) {
      return null;
    }

    final Uint8List payload = Uint8List.sublistView(
      rawBytes,
      kHeaderSize,
      kHeaderSize + header.payloadLength,
    );
    return ingestPacket(
      header.opcode,
      header.flags,
      header.seq,
      payload,
      copyUnfragmented: true,
    );
  }

  /// Ingests an already-framed (or AEAD-decrypted) packet payload without re-packing
  /// a synthetic 12-byte header.
  ProtocolPacket? ingestPacket(
    int opcode,
    int flags,
    int seq,
    Uint8List payload, {
    bool copyUnfragmented = false,
  }) {
    if (_isDisposed) return null;
    final int payloadLength = payload.length;
    final bool isFragmented = (flags & kFlagIsFragmented) != 0;

    // Fast-path: Unfragmented packet
    if (!isFragmented) {
      return ProtocolPacket(
        opcode: opcode,
        flags: flags,
        seq: seq,
        payload: copyUnfragmented ? Uint8List.fromList(payload) : payload,
      );
    }

    // Fragmented packet: Extract fragmentation sub-header (zero-alloc BE read)
    if (payloadLength < kFragmentHeaderSize) return null;

    final int messageId = (payload[0] << 24) |
        (payload[1] << 16) |
        (payload[2] << 8) |
        payload[3];
    final int offset = (payload[4] << 24) |
        (payload[5] << 16) |
        (payload[6] << 8) |
        payload[7];
    final int totalLength = (payload[8] << 24) |
        (payload[9] << 16) |
        (payload[10] << 8) |
        payload[11];
    final int chunkBytesLength = payloadLength - kFragmentHeaderSize;

    // Guard against forged/corrupted fragment headers causing OOM
    if (totalLength <= 0 ||
        totalLength > kMaxPayloadSize ||
        offset < 0 ||
        chunkBytesLength <= 0 ||
        offset + chunkBytesLength > totalLength) {
      return null;
    }

    final (int, int) sessionKey = (opcode, messageId);
    if (!_sessions.containsKey(sessionKey)) {
      if (_sessions.length >= _maxActiveSessions ||
          _totalBufferedBytes + totalLength > _maxTotalBufferedBytes) {
        _purgeStaleSessions();
        while (_sessions.isNotEmpty &&
            (_sessions.length >= _maxActiveSessions ||
                _totalBufferedBytes + totalLength > _maxTotalBufferedBytes)) {
          final removed = _sessions.remove(_sessions.keys.first);
          if (removed != null) {
            _totalBufferedBytes -= removed.totalLength;
          }
        }
      }
    }

    // Detect skipped frame in video stream (Opcode 0x03), handling 31-bit wraparound cleanly
    if (opcode == BinaryOpcode.frame) {
      final bool isWraparound =
          _lastVideoMessageId >= 0x7FFFFF00 && messageId > 0 && messageId < 1024;
      if (isWraparound) {
        if (messageId > 1) {
          _requestKeyframeResync(BinaryOpcode.frameSync);
        }
        _lastVideoMessageId = messageId;
      } else {
        if (messageId > _lastVideoMessageId + 1 && _lastVideoMessageId != 0) {
          // Gap detected: chunks from intermediate frame dropped
          _requestKeyframeResync(BinaryOpcode.frameSync);
        }
        if (messageId > _lastVideoMessageId) {
          _lastVideoMessageId = messageId;
        }
      }
    }

    final Uint8List chunkData = Uint8List.sublistView(
      payload,
      kFragmentHeaderSize,
      payloadLength,
    );

    // Get or initialize assembly session scoped by (opcode, messageId)
    final FragmentAssemblySession session = _sessions.putIfAbsent(
      sessionKey,
      () {
        _totalBufferedBytes += totalLength;
        return FragmentAssemblySession(
          messageId: messageId,
          opcode: opcode,
          totalLength: totalLength,
          baseFlags: flags & ~kFlagIsFragmented & ~kFlagIsLastFragment,
          baseSeq: seq,
        );
      },
    );
    _ensureCleanupTimer();

    if (session.totalLength != totalLength || session.opcode != opcode) {
      return null;
    }

    session.addChunk(offset, chunkData);

    // Check completion
    if (session.isComplete) {
      final removed = _sessions.remove(sessionKey);
      if (removed != null) {
        _totalBufferedBytes -= removed.totalLength;
      }
      _stopCleanupTimerIfIdle();
      final ProtocolPacket reassembled = ProtocolPacket(
        opcode: session.opcode,
        flags: session.baseFlags,
        seq: session.baseSeq,
        payload: session.buffer,
      );
      if (!_completePacketStream.isClosed) {
        _completePacketStream.add(reassembled);
      }
      return reassembled;
    }

    return null;
  }

  void _requestKeyframeResync(int syncOpcode) {
    if (!_frameSyncRequestStream.isClosed) {
      _frameSyncRequestStream.add(syncOpcode);
    }
  }

  void _purgeStaleSessions() {
    final DateTime now = DateTime.now();
    _sessions.removeWhere((id, session) {
      final bool isExpired =
          now.difference(session.lastActivity) > kFragmentSessionTtl;
      if (isExpired) {
        _totalBufferedBytes -= session.totalLength;
        if (session.opcode == BinaryOpcode.frame) {
          // Incomplete video frame dropped - request keyframe resync
          _requestKeyframeResync(BinaryOpcode.frameSync);
        }
      }
      return isExpired;
    });
    if (_totalBufferedBytes < 0) _totalBufferedBytes = 0;
    _stopCleanupTimerIfIdle();
  }

  void dispose() {
    _isDisposed = true;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    unawaited(_completePacketStream.close());
    unawaited(_frameSyncRequestStream.close());
    _sessions.clear();
    _totalBufferedBytes = 0;
  }
}
