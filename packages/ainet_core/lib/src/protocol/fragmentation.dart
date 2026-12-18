import 'dart:async';
import 'dart:typed_data';

import 'binary_packet.dart';
import 'constants.dart';

/// Interval-verified reassembly buffer shared by [PacketReassembler] and [NetworkFramer].
class FragmentAssemblySession {
  final int messageId;
  final int opcode;
  final int totalLength;
  final int baseFlags;
  final int baseSeq;
  final Uint8List buffer;

  final List<({int start, int end})> _coveredIntervals =
      <({int start, int end})>[];
  int bytesAccumulated = 0;
  DateTime lastActivity;

  FragmentAssemblySession({
    required this.messageId,
    required this.opcode,
    required this.totalLength,
    required this.baseFlags,
    required this.baseSeq,
    DateTime? now,
  })  : buffer = Uint8List(totalLength),
        lastActivity = now ?? DateTime.now();

  /// Copies [chunk] at [offset] if within bounds and records newly covered bytes.
  ///
  /// Returns `true` when any previously uncovered byte range was filled.
  bool addChunk(int offset, Uint8List chunk, {DateTime? now}) {
    final int end = offset + chunk.length;
    if (offset < 0 || chunk.isEmpty || end > totalLength) return false;
    buffer.setRange(offset, end, chunk);
    final int netNew = recordCoveredRange(offset, end);
    if (netNew > 0) {
      lastActivity = now ?? DateTime.now();
      return true;
    }
    return false;
  }

  /// Merges interval `[start, end)` and returns net newly covered bytes.
  int recordCoveredRange(int start, int end) {
    if (start >= end) return 0;
    final int prevCovered = bytesAccumulated;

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
      final ({int start, int end}) next = _coveredIntervals[i];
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

/// Slices oversized binary payloads into bounded sub-64 KiB framed chunks.
class PacketFragmenter {
  int _nextControlMessageId = 1000;
  int _nextVideoMessageId = 1;

  static final PacketFragmenter _defaultInstance = PacketFragmenter();

  /// Convenience static slicer delegating to a shared fragmenter instance.
  static List<Uint8List> slice({
    required int opcode,
    required Uint8List payload,
    int maxChunkSize = kDefaultMaxChunkSize,
    int flags = 0,
    int seq = 0,
  }) =>
      _defaultInstance.slicePayload(
        opcode: opcode,
        payload: payload,
        maxChunkSize: maxChunkSize,
        flags: flags,
        seq: seq,
      );

  /// Fragments [payload] into one or more framed canonical wire packets.
  List<Uint8List> slicePayload({
    required int opcode,
    required Uint8List payload,
    int maxChunkSize = kDefaultMaxChunkSize,
    int flags = 0,
    int seq = 0,
  }) {
    if (maxChunkSize <= 0) {
      throw ArgumentError.value(maxChunkSize, 'maxChunkSize', 'Must be positive');
    }
    if (payload.length > kMaxPayloadSize) {
      throw RangeError.range(payload.length, 0, kMaxPayloadSize, 'payload.length');
    }
    if (payload.length <= maxChunkSize) {
      return <Uint8List>[packPacket(opcode, payload, flags: flags, seq: seq)];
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
    final List<Uint8List> packets = <Uint8List>[];

    int offset = 0;
    while (offset < totalLength) {
      final int chunkSize = (offset + maxChunkSize > totalLength)
          ? totalLength - offset
          : maxChunkSize;
      final bool isLast = offset + chunkSize >= totalLength;

      final int fragmentFlags = flags |
          ProtocolFlags.isFragmented |
          (isLast ? ProtocolFlags.isLastFragment : 0);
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

/// Bounded streaming fragment reassembler with OOM guards and TTL eviction.
class PacketReassembler {
  final int maxActiveSessions;
  final int maxTotalBufferedBytes;
  final Duration sessionTtl;
  final DateTime Function() _clock;

  final Map<(int, int), FragmentAssemblySession> _sessions =
      <(int, int), FragmentAssemblySession>{};
  final StreamController<ProtocolPacket> _completePacketStream =
      StreamController<ProtocolPacket>.broadcast();
  final StreamController<int> _frameSyncRequestStream =
      StreamController<int>.broadcast();
  Timer? _cleanupTimer;
  int _lastVideoMessageId = 0;
  int _totalBufferedBytes = 0;
  bool _isDisposed = false;

  PacketReassembler({
    this.maxActiveSessions = 32,
    this.maxTotalBufferedBytes = 32 * 1024 * 1024,
    this.sessionTtl = kFragmentSessionTtl,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  Stream<ProtocolPacket> get onPacketReassembled =>
      _completePacketStream.stream;
  Stream<int> get onFrameSyncRequested => _frameSyncRequestStream.stream;

  int get activeSessionCount => _sessions.length;
  int get totalBufferedBytes => _totalBufferedBytes;

  void _ensureCleanupTimer() {
    if (_isDisposed || _cleanupTimer != null || _sessions.isEmpty) return;
    _cleanupTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => purgeStaleSessions(),
    );
  }

  void _stopCleanupTimerIfIdle() {
    if (_sessions.isEmpty) {
      _cleanupTimer?.cancel();
      _cleanupTimer = null;
    }
  }

  /// Ingests a raw canonical wire packet (`12B header + payload`).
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

  /// Ingests an already-parsed (or decrypted) packet payload.
  ProtocolPacket? ingestPacket(
    int opcode,
    int flags,
    int seq,
    Uint8List payload, {
    bool copyUnfragmented = false,
  }) {
    if (_isDisposed) return null;
    final int payloadLength = payload.length;
    final bool isFragmented = (flags & ProtocolFlags.isFragmented) != 0;

    if (!isFragmented) {
      return ProtocolPacket(
        opcode: opcode,
        flags: flags,
        seq: seq,
        payload: copyUnfragmented ? Uint8List.fromList(payload) : payload,
      );
    }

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

    if (totalLength <= 0 ||
        totalLength > kMaxPayloadSize ||
        offset < 0 ||
        chunkBytesLength <= 0 ||
        offset + chunkBytesLength > totalLength) {
      return null;
    }

    final (int, int) sessionKey = (opcode, messageId);
    if (!_sessions.containsKey(sessionKey)) {
      if (_sessions.length >= maxActiveSessions ||
          _totalBufferedBytes + totalLength > maxTotalBufferedBytes) {
        purgeStaleSessions();
        while (_sessions.isNotEmpty &&
            (_sessions.length >= maxActiveSessions ||
                _totalBufferedBytes + totalLength > maxTotalBufferedBytes)) {
          final FragmentAssemblySession? removed =
              _sessions.remove(_sessions.keys.first);
          if (removed != null) {
            _totalBufferedBytes -= removed.totalLength;
          }
        }
      }
      if (totalLength > maxTotalBufferedBytes) {
        return null;
      }
    }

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
    final DateTime now = _clock();

    final FragmentAssemblySession session = _sessions.putIfAbsent(
      sessionKey,
      () {
        _totalBufferedBytes += totalLength;
        return FragmentAssemblySession(
          messageId: messageId,
          opcode: opcode,
          totalLength: totalLength,
          baseFlags: flags &
              ~ProtocolFlags.isFragmented &
              ~ProtocolFlags.isLastFragment,
          baseSeq: seq,
          now: now,
        );
      },
    );
    _ensureCleanupTimer();

    if (session.totalLength != totalLength || session.opcode != opcode) {
      return null;
    }

    session.addChunk(offset, chunkData, now: now);

    if (session.isComplete) {
      final FragmentAssemblySession? removed = _sessions.remove(sessionKey);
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

  /// Evicts incomplete fragment sessions whose [sessionTtl] has expired.
  void purgeStaleSessions() {
    final DateTime now = _clock();
    _sessions.removeWhere(((int, int) id, FragmentAssemblySession session) {
      final bool isExpired = now.difference(session.lastActivity) > sessionTtl;
      if (isExpired) {
        _totalBufferedBytes -= session.totalLength;
        if (session.opcode == BinaryOpcode.frame) {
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

/// Stream-oriented binary wire framer & reassembler for TCP / WebSocket chunks.
class NetworkFramer {
  static const int kInitialAccumulatorCapacity = 512 * 1024;
  static const int _maxAccumulatorCapacity =
      kMaxPayloadSize + kHeaderSize + (64 * 1024);

  Uint8List _accumulator = Uint8List(kInitialAccumulatorCapacity);
  int _writeIndex = 0;
  int _readIndex = 0;
  bool _disposed = false;

  late final PacketReassembler _reassembler;
  final StreamController<ProtocolPacket> _packetStreamController =
      StreamController<ProtocolPacket>.broadcast(sync: true);

  Stream<ProtocolPacket> get onPacket => _packetStreamController.stream;
  Stream<int> get onFrameSyncRequested => _reassembler.onFrameSyncRequested;

  NetworkFramer({
    Duration fragmentTimeout = const Duration(seconds: 4),
    int maxActiveSessions = 32,
    int maxTotalBufferedBytes = 32 * 1024 * 1024,
  }) {
    _reassembler = PacketReassembler(
      sessionTtl: fragmentTimeout,
      maxActiveSessions: maxActiveSessions,
      maxTotalBufferedBytes: maxTotalBufferedBytes,
    );
  }

  /// Pushes a raw byte chunk from a TCP/WebSocket transport into the accumulator.
  void pushChunk(Uint8List chunk) {
    if (_disposed || chunk.isEmpty) return;
    if (chunk.length > _maxAccumulatorCapacity) {
      _readIndex = 0;
      _writeIndex = 0;
      return;
    }
    if (!_ensureAccumulatorCapacity(chunk.length)) {
      _readIndex = 0;
      _writeIndex = 0;
      if (_accumulator.length > kInitialAccumulatorCapacity * 4) {
        _accumulator = Uint8List(kInitialAccumulatorCapacity);
      }
      if (!_ensureAccumulatorCapacity(chunk.length)) return;
    }

    _accumulator.setRange(_writeIndex, _writeIndex + chunk.length, chunk);
    _writeIndex += chunk.length;
    _processAccumulator();
  }

  bool _ensureAccumulatorCapacity(int incomingBytes) {
    final int available = _accumulator.length - _writeIndex;
    if (available >= incomingBytes) return true;

    final int unreadBytes = _writeIndex - _readIndex;
    if (unreadBytes + incomingBytes > _maxAccumulatorCapacity) {
      return false;
    }
    if (unreadBytes + incomingBytes <= _accumulator.length) {
      if (unreadBytes > 0) {
        _accumulator.setRange(0, unreadBytes, _accumulator, _readIndex);
      }
      _readIndex = 0;
      _writeIndex = unreadBytes;
    } else {
      final int needed = unreadBytes + incomingBytes;
      int newCapacity = _accumulator.length * 2;
      if (newCapacity < needed) newCapacity = needed;
      if (newCapacity > _maxAccumulatorCapacity) {
        newCapacity = _maxAccumulatorCapacity;
      }
      final Uint8List newBuf = Uint8List(newCapacity);
      if (unreadBytes > 0) {
        newBuf.setRange(0, unreadBytes, _accumulator, _readIndex);
      }
      _accumulator = newBuf;
      _readIndex = 0;
      _writeIndex = unreadBytes;
    }
    return true;
  }

  void _processAccumulator() {
    while ((_writeIndex - _readIndex) >= kHeaderSize) {
      if (_accumulator[_readIndex] != kMagicByte0) {
        final int nextSync = _accumulator.indexOf(kMagicByte0, _readIndex + 1);
        if (nextSync == -1 || nextSync >= _writeIndex) {
          _readIndex = _writeIndex;
          break;
        }
        _readIndex = nextSync;
        if ((_writeIndex - _readIndex) < kHeaderSize) {
          break;
        }
      }

      final ProtocolHeader? header =
          parseHeader(_accumulator, offset: _readIndex);
      if (header == null) {
        _readIndex++;
        continue;
      }

      final int totalFrameSize = kHeaderSize + header.payloadLength;
      if ((_writeIndex - _readIndex) < totalFrameSize) {
        break;
      }

      final int payloadStart = _readIndex + kHeaderSize;
      final int payloadEnd = payloadStart + header.payloadLength;
      final Uint8List rawView =
          Uint8List.sublistView(_accumulator, payloadStart, payloadEnd);
      _readIndex += totalFrameSize;

      final ProtocolPacket? pkt = _reassembler.ingestPacket(
        header.opcode,
        header.flags,
        header.seq,
        rawView,
        copyUnfragmented: true,
      );
      if (pkt != null && !_packetStreamController.isClosed) {
        _packetStreamController.add(pkt);
      }
    }

    if (_readIndex == _writeIndex) {
      _readIndex = 0;
      _writeIndex = 0;
      if (_accumulator.length > kInitialAccumulatorCapacity * 4) {
        _accumulator = Uint8List(kInitialAccumulatorCapacity);
      }
    }
  }

  void dispose() {
    _disposed = true;
    _reassembler.dispose();
    unawaited(_packetStreamController.close());
  }
}
