/// Per-client stream profile, closed-loop congestion control, and multi-client ABR.
/// Ported from `agent/stream_abr.py` using `ainet_core` protocol types.
library;

import 'package:ainet_core/protocol.dart';

const List<int> kQualityLadder = <int>[88, 74, 60, 45];
const List<double> kScaleLadder = <double>[1.0, 0.85, 0.70, 0.55];

class ClientStreamProfile {
  ClientStreamProfile({
    required this.clientId,
    this.targetWidth = 1920,
    this.targetHeight = 1080,
    this.targetQuality = 80,
    this.targetFps = 60,
    this.streamEnabled = false,
  });

  final String clientId;
  int targetWidth;
  int targetHeight;
  int targetQuality;
  int targetFps;
  bool streamEnabled;
  bool isSnapshotOnly = false;
  bool ackCapable = false;
  int capV = 1;
  bool frameEnvelope = false;
  bool dirtyRects = false;
  List<String> codecs = <String>['jpeg'];
  String chroma = 'auto';
  String qualityMode = 'balanced';
  String codecPreference = 'auto';
  bool cursorEnabled = true;
  int? preferredMonitor;

  /// Converts the current profile back into a [NormalizedClientCaps] base for
  /// partial `OP_VIEWPORT_RESIZE` patches so omitted keys are preserved.
  NormalizedClientCaps toCapsBase() => NormalizedClientCaps(
        capV: capV,
        frameEnvelope: frameEnvelope,
        dirtyRects: dirtyRects,
        codecs: List<String>.from(codecs),
        chroma: chroma,
        qualityMode: qualityMode,
        codecPreference: codecPreference,
        cursorEnabled: cursorEnabled,
        width: targetWidth,
        height: targetHeight,
        fps: targetFps,
        quality: targetQuality,
        streamEnabled: streamEnabled,
        frameAck: ackCapable,
        monitor: preferredMonitor,
      );

  void applyCaps(NormalizedClientCaps caps) {
    if (caps.frameAck != null) {
      ackCapable = caps.frameAck!;
    }
    if (caps.streamEnabled != null) {
      streamEnabled = caps.streamEnabled!;
      if (streamEnabled) {
        isSnapshotOnly = false;
      }
    }

    if (caps.snapshot && !streamEnabled) {
      isSnapshotOnly = true;
      return;
    }

    capV = caps.capV;
    frameEnvelope = caps.frameEnvelope;
    dirtyRects = caps.dirtyRects;
    codecs = List<String>.from(caps.codecs);
    chroma = caps.chroma;
    qualityMode = caps.qualityMode;
    if (caps.codecPreference != null) {
      codecPreference = caps.codecPreference!;
    }
    if (caps.cursorEnabled != null) {
      cursorEnabled = caps.cursorEnabled!;
    }

    if (caps.width != null && caps.height != null) {
      targetWidth = caps.width!.clamp(kMinViewportWidth, kMaxViewportWidth);
      targetHeight = caps.height!.clamp(kMinViewportHeight, kMaxViewportHeight);
    } else {
      if (caps.maxWidth != null) {
        final int clamped =
            caps.maxWidth!.clamp(kMinViewportWidth, kMaxViewportWidth);
        if (clamped < targetWidth) targetWidth = clamped;
      }
      if (caps.maxHeight != null) {
        final int clamped =
            caps.maxHeight!.clamp(kMinViewportHeight, kMaxViewportHeight);
        if (clamped < targetHeight) targetHeight = clamped;
      }
    }

    if (caps.quality != null) {
      targetQuality = caps.quality!.clamp(kMinStreamQuality, kMaxStreamQuality);
    }
    if (caps.fps != null) {
      targetFps = caps.fps!.clamp(kMinStreamFps, kMaxStreamFps);
    }
    if (caps.monitor != null) {
      preferredMonitor = caps.monitor;
    }
  }
}

class EffectiveStreamTarget {
  const EffectiveStreamTarget({
    required this.width,
    required this.height,
    required this.quality,
    required this.fps,
    required this.chroma444,
    required this.codecId,
    required this.useFrameEnvelope,
    required this.useDirtyRects,
    required this.activeClientCount,
    required this.h264BitrateBps,
  });

  final int width;
  final int height;
  final int quality;
  final int fps;
  final bool chroma444;
  final int codecId;
  final bool useFrameEnvelope;
  final bool useDirtyRects;
  final int activeClientCount;
  final int h264BitrateBps;
}

class ClientCongestionController {
  ClientCongestionController({
    int initialQuality = 80,
    int initialFps = 60,
  })  : _baseQuality = initialQuality.clamp(kMinStreamQuality, kMaxStreamQuality),
        _baseFps = initialFps.clamp(kMinStreamFps, kMaxStreamFps),
        _fpsCap = initialFps.clamp(kMinStreamFps, kMaxStreamFps);

  double ewmaSendMs = 4.0;
  double ewmaAckRttMs = 12.0;
  double ewmaDecodeMs = 4.0;
  int lastWriteBufferBytes = 0;
  int lastQueueDepth = 0;

  int lastSentSeq = 0;
  int ackedSeqHwm = 0;
  int unackedCount = 0;
  final Map<int, double> _sentTsBySeq = <int, double>{};
  double lastFrameSentTs = -10.0;

  int _baseQuality;
  int _baseFps;
  int _qualityTierIdx = 0;
  int _scaleIdx = 0;
  int _fpsCap;
  bool _allowChroma444 = true;

  int _congestionStreak = 0;
  int _healthyStreak = 0;
  int _dropStreak = 0;
  double _lastStepTs = -10.0;
  int totalDrops = 0;

  static final Stopwatch _monoClock = Stopwatch()..start();
  static double _nowSec() => _monoClock.elapsedMicroseconds / 1e6;

  static bool _isSeqNewer(int a, int b) =>
      a != b && (((a - b) & 0x7FFFFFFF) < 0x40000000);

  void setRequestedTargets(int quality, int fps) {
    _baseQuality = quality.clamp(kMinStreamQuality, kMaxStreamQuality);
    _baseFps = fps.clamp(kMinStreamFps, kMaxStreamFps);
    if (_congestionStreak == 0) {
      _fpsCap = _baseFps;
    }
  }

  int get effectiveQuality => _qualityTierIdx == 0
      ? _baseQuality
      : (_baseQuality < kQualityLadder[_qualityTierIdx]
          ? _baseQuality
          : kQualityLadder[_qualityTierIdx]);

  double get effectiveScale => kScaleLadder[_scaleIdx];

  int get effectiveFps =>
      (_baseFps < _fpsCap ? _baseFps : _fpsCap).clamp(kMinStreamFps, kMaxStreamFps);

  bool get allowChroma444 => _allowChroma444;

  int creditWindow([int? targetFps]) {
    final int fps = targetFps ?? effectiveFps;
    if (_congestionStreak >= 2 || ewmaAckRttMs > 55.0 || lastQueueDepth >= 3) {
      return 2;
    }
    if (fps >= 90 && ewmaAckRttMs <= 35.0 && ewmaDecodeMs <= 10.0) {
      return 6;
    }
    if (fps >= 45 && ewmaAckRttMs <= 28.0 && ewmaDecodeMs <= 16.0) {
      return 4;
    }
    if (fps >= 25 && ewmaAckRttMs <= 45.0) {
      return 3;
    }
    return 2;
  }

  bool canSendFrame({double? nowSec, double stallTimeoutSec = 0.35}) {
    final double now = nowSec ?? _nowSec();
    if (unackedCount < creditWindow()) return true;
    if ((now - lastFrameSentTs) >= stallTimeoutSec) {
      unackedCount = 0;
      return true;
    }
    return false;
  }

  void onFrameDispatched(
    int seq, {
    double sendDtMs = 0.0,
    int writeBufferBytes = 0,
    double? nowSec,
  }) {
    final double now = nowSec ?? _nowSec();
    if (_isSeqNewer(seq, lastSentSeq) || lastSentSeq == 0) {
      lastSentSeq = seq;
    }
    _sentTsBySeq[seq] = now;
    if (_sentTsBySeq.length > 32) {
      _sentTsBySeq.remove(_sentTsBySeq.keys.first);
    }
    lastFrameSentTs = now;
    unackedCount++;
    lastWriteBufferBytes = writeBufferBytes < 0 ? 0 : writeBufferBytes;
    if (sendDtMs > 0.0) {
      ewmaSendMs = 0.75 * ewmaSendMs + 0.25 * sendDtMs;
    }
    _evaluateHealth(now);
  }

  void onFrameDropped({String reason = 'backpressure', double? nowSec}) {
    final double now = nowSec ?? _nowSec();
    totalDrops++;
    _dropStreak++;
    _healthyStreak = 0;
    _congestionStreak++;
    if (reason == 'timeout' && unackedCount > 0) {
      unackedCount--;
    }
    _maybeStepDown(now, severe: reason == 'timeout' || _dropStreak >= 3);
  }

  bool onFrameAck(FrameAckV2 ack, {double? nowSec}) {
    final double now = nowSec ?? _nowSec();
    final int prevUnacked = unackedCount;
    if (_isSeqNewer(ack.ackSeq, ackedSeqHwm)) {
      ackedSeqHwm = ack.ackSeq;
      final int outstandingNewer = _sentTsBySeq.keys
          .where((int s) => _isSeqNewer(s, ack.ackSeq))
          .length;
      final double? sentTs = _sentTsBySeq[ack.ackSeq];
      _sentTsBySeq.removeWhere((int k, double _) => !_isSeqNewer(k, ack.ackSeq));
      if (sentTs != null) {
        final double rttMs = ((now - sentTs) * 1000.0).clamp(0.2, 5000.0);
        ewmaAckRttMs = 0.70 * ewmaAckRttMs + 0.30 * rttMs;
      }
      final int dec = prevUnacked > 0 ? prevUnacked - 1 : 0;
      unackedCount = dec < outstandingNewer ? dec : outstandingNewer;
    } else {
      unackedCount = prevUnacked > 0 ? prevUnacked - 1 : 0;
    }

    if (ack.isV2) {
      if (ack.decodeTimeUs > 0) {
        ewmaDecodeMs = 0.75 * ewmaDecodeMs + 0.25 * (ack.decodeTimeUs / 1000.0);
      }
      lastQueueDepth = ack.queueDepth;
      if (ack.droppedDelta > 0) {
        _dropStreak += ack.droppedDelta;
        _healthyStreak = 0;
        _congestionStreak++;
      } else {
        _dropStreak = 0;
      }
    }

    _evaluateHealth(now);
    return prevUnacked >= creditWindow() || unackedCount == 0;
  }

  void _evaluateHealth(double now) {
    final double frameBudgetMs =
        1000.0 / (effectiveFps < kMinStreamFps ? kMinStreamFps : effectiveFps);
    final bool congested =
        ewmaAckRttMs > (frameBudgetMs * 2.5 > 65.0 ? frameBudgetMs * 2.5 : 65.0) ||
            ewmaSendMs > (frameBudgetMs * 1.1 > 25.0 ? frameBudgetMs * 1.1 : 25.0) ||
            lastWriteBufferBytes > 524288 ||
            lastQueueDepth >= 3;
    final bool healthy = ewmaAckRttMs < 35.0 &&
        ewmaSendMs < (frameBudgetMs * 0.65 > 12.0 ? frameBudgetMs * 0.65 : 12.0) &&
        lastWriteBufferBytes < 131072 &&
        lastQueueDepth <= 1 &&
        _dropStreak == 0;

    if (congested) {
      _congestionStreak++;
      _healthyStreak = 0;
      if (_congestionStreak >= 3) {
        _maybeStepDown(now, severe: false);
      }
    } else if (healthy) {
      _healthyStreak++;
      if (_congestionStreak > 0) _congestionStreak--;
      if (_healthyStreak >= 12) {
        _maybeStepUp(now);
      }
    }
  }

  void _maybeStepDown(double now, {required bool severe}) {
    final double minInterval = severe ? 0.25 : 0.60;
    if ((now - _lastStepTs) < minInterval) return;
    _lastStepTs = now;
    _congestionStreak = 0;

    if (_allowChroma444) {
      _allowChroma444 = false;
      return;
    }
    if (_qualityTierIdx < kQualityLadder.length - 1) {
      _qualityTierIdx++;
      return;
    }
    if (_fpsCap > 30) {
      _fpsCap = (_fpsCap ~/ 2) < 30 ? 30 : (_fpsCap ~/ 2);
      return;
    }
    if (_fpsCap > 15) {
      _fpsCap = 15;
      return;
    }
    if (_scaleIdx < kScaleLadder.length - 1) {
      _scaleIdx++;
    }
  }

  void _maybeStepUp(double now) {
    if ((now - _lastStepTs) < 2.0) return;
    _lastStepTs = now;
    _healthyStreak = 0;

    if (_scaleIdx > 0) {
      _scaleIdx--;
      return;
    }
    if (_fpsCap < _baseFps) {
      final int next = _fpsCap + 15;
      _fpsCap = next > _baseFps ? _baseFps : next;
      return;
    }
    if (_qualityTierIdx > 0) {
      _qualityTierIdx--;
      return;
    }
    if (!_allowChroma444) {
      _allowChroma444 = true;
    }
  }
}

class StreamAbrManager {
  StreamAbrManager({
    int defaultWidth = 1920,
    int defaultHeight = 1080,
    int defaultQuality = 80,
    int defaultFps = 60,
  })  : defaultWidth = defaultWidth.clamp(kMinViewportWidth, kMaxViewportWidth),
        defaultHeight =
            defaultHeight.clamp(kMinViewportHeight, kMaxViewportHeight),
        defaultQuality =
            defaultQuality.clamp(kMinStreamQuality, kMaxStreamQuality),
        defaultFps = defaultFps.clamp(kMinStreamFps, kMaxStreamFps);

  int defaultWidth;
  int defaultHeight;
  int defaultQuality;
  int defaultFps;
  String codecPolicy = 'auto';
  bool cursorEnabled = true;

  void setTargetFps(int fps) {
    final int clamped = fps.clamp(kMinStreamFps, kMaxStreamFps);
    defaultFps = clamped;
    for (final ClientStreamProfile p in _profiles.values) {
      p.targetFps = clamped;
      _controllers[p.clientId]?.setRequestedTargets(p.targetQuality, clamped);
    }
  }

  void setCodecPolicy(String policy) {
    final String norm = policy.trim().toLowerCase();
    if (const <String>{'auto', 'hevc', 'h264', 'jpeg'}.contains(norm)) {
      codecPolicy = norm;
    }
  }

  void setCursorEnabled(bool enabled) {
    cursorEnabled = enabled;
  }

  final Map<String, ClientStreamProfile> _profiles =
      <String, ClientStreamProfile>{};
  final Map<String, ClientCongestionController> _controllers =
      <String, ClientCongestionController>{};
  final List<ClientStreamProfile> _liveScratch = <ClientStreamProfile>[];

  ClientStreamProfile registerClient(String clientId) {
    return _profiles.putIfAbsent(clientId, () {
      _controllers[clientId] = ClientCongestionController(
        initialQuality: defaultQuality,
        initialFps: defaultFps,
      );
      return ClientStreamProfile(
        clientId: clientId,
        targetWidth: defaultWidth,
        targetHeight: defaultHeight,
        targetQuality: defaultQuality,
        targetFps: defaultFps,
      );
    });
  }

  void removeClient(String clientId) {
    _profiles.remove(clientId);
    _controllers.remove(clientId);
  }

  ClientStreamProfile getProfile(String clientId) => registerClient(clientId);

  ClientCongestionController getController(String clientId) {
    registerClient(clientId);
    return _controllers[clientId]!;
  }

  ClientStreamProfile applyViewportCaps(
    String clientId,
    NormalizedClientCaps caps,
  ) {
    final ClientStreamProfile profile = registerClient(clientId);
    profile.applyCaps(caps);
    if (!(caps.snapshot && !profile.streamEnabled)) {
      _controllers[clientId]!
          .setRequestedTargets(profile.targetQuality, profile.targetFps);
    }
    return profile;
  }

  EffectiveStreamTarget computeEffectiveTarget(
    Iterable<String> readyClientIds, {
    bool h264Available = false,
    bool hevcAvailable = false,
    bool isSettling = false,
  }) {
    _liveScratch.clear();
    for (final String cid in readyClientIds) {
      final ClientStreamProfile p = registerClient(cid);
      if (p.streamEnabled && !p.isSnapshotOnly) {
        _liveScratch.add(p);
      }
    }
    if (_liveScratch.isEmpty) {
      return EffectiveStreamTarget(
        width: defaultWidth,
        height: defaultHeight,
        quality: defaultQuality,
        fps: defaultFps,
        chroma444: true,
        codecId: FrameCodec.jpeg,
        useFrameEnvelope: false,
        useDirtyRects: false,
        activeClientCount: 0,
        h264BitrateBps: 8000000,
      );
    }

    final ClientStreamProfile first = _liveScratch.first;
    final ClientCongestionController firstCtrl = _controllers[first.clientId]!;
    int reqW = first.targetWidth;
    int reqH = first.targetHeight;
    int reqFps = first.targetFps;
    double effScale = firstCtrl.effectiveScale;
    int effQ = firstCtrl.effectiveQuality;
    int maxCtrlFps = firstCtrl.effectiveFps;
    bool useEnvelope = first.frameEnvelope;
    bool useDirtyRects = first.dirtyRects;
    bool abrAllows444 = firstCtrl.allowChroma444;
    bool anyForced420 = first.chroma == '420';
    bool anySharp = first.chroma == '444' || first.qualityMode == 'sharp';
    bool blockVideoForSharp = first.qualityMode == 'sharp' && first.chroma == '444';

    for (int i = 1; i < _liveScratch.length; i++) {
      final ClientStreamProfile p = _liveScratch[i];
      final ClientCongestionController c = _controllers[p.clientId]!;
      if (p.targetWidth > reqW) reqW = p.targetWidth;
      if (p.targetHeight > reqH) reqH = p.targetHeight;
      if (p.targetFps > reqFps) reqFps = p.targetFps;
      if (c.effectiveScale > effScale) effScale = c.effectiveScale;
      if (c.effectiveQuality > effQ) effQ = c.effectiveQuality;
      if (c.effectiveFps > maxCtrlFps) maxCtrlFps = c.effectiveFps;
      if (!p.frameEnvelope) useEnvelope = false;
      if (!p.dirtyRects) useDirtyRects = false;
      if (!c.allowChroma444) abrAllows444 = false;
      if (p.chroma == '420') anyForced420 = true;
      if (p.chroma == '444' || p.qualityMode == 'sharp') anySharp = true;
      if (p.qualityMode == 'sharp' && p.chroma == '444') blockVideoForSharp = true;
    }
    useDirtyRects = useEnvelope && useDirtyRects;

    final int effWInitial = ((reqW * effScale).round() & ~1)
        .clamp(kMinViewportWidth, kMaxViewportWidth);
    final int effHInitial = ((reqH * effScale).round() & ~1)
        .clamp(kMinViewportHeight, kMaxViewportHeight);
    final int rawEffFps = reqFps < maxCtrlFps ? reqFps : maxCtrlFps;
    final int effFps = rawEffFps < defaultFps ? rawEffFps : defaultFps;

    final bool chroma444 = anyForced420
        ? false
        : anySharp
            ? (abrAllows444 || isSettling)
            : (abrAllows444 && (isSettling || effQ >= 78));

    bool allowHevc = hevcAvailable;
    bool allowH264 = h264Available;
    if (codecPolicy == 'jpeg') {
      allowHevc = false;
      allowH264 = false;
    } else if (codecPolicy == 'h264') {
      allowHevc = false;
    }
    for (final ClientStreamProfile p in _liveScratch) {
      if (p.codecPreference == 'jpeg') {
        allowHevc = false;
        allowH264 = false;
      } else if (p.codecPreference == 'h264') {
        allowHevc = false;
      }
    }

    int codecId = FrameCodec.jpeg;
    if (useEnvelope) {
      final bool allowVideo = !blockVideoForSharp;
      if (_liveScratch.length == 1) {
        final List<String> cList = first.codecs;
        if (allowHevc && allowVideo && !isSettling && cList.contains('hevc')) {
          codecId = FrameCodec.hevcAnnexB;
        } else if (allowH264 && allowVideo && !isSettling && cList.contains('h264')) {
          codecId = FrameCodec.h264AnnexB;
        } else if (cList.contains('jpeg')) {
          codecId = FrameCodec.jpeg;
        } else if (cList.isNotEmpty) {
          codecId = FrameCodec.idOf(cList.first) ?? FrameCodec.jpeg;
        }
      } else {
        Set<String> common = first.codecs.toSet();
        for (int i = 1; i < _liveScratch.length; i++) {
          common = common.intersection(_liveScratch[i].codecs.toSet());
        }
        if (allowHevc && common.contains('hevc') && allowVideo && !isSettling) {
          codecId = FrameCodec.hevcAnnexB;
        } else if (allowH264 &&
            common.contains('h264') &&
            allowVideo &&
            !isSettling) {
          codecId = FrameCodec.h264AnnexB;
        } else if (common.contains('jpeg')) {
          codecId = FrameCodec.jpeg;
        } else if (common.isNotEmpty) {
          codecId = FrameCodec.idOf(common.first) ?? FrameCodec.jpeg;
        }
      }
    }

    final bool isVideoCodec = codecId == FrameCodec.h264AnnexB ||
        codecId == FrameCodec.hevcAnnexB;
    final int effW = isVideoCodec
        ? (effWInitial < 320 ? 320 : effWInitial) & ~1
        : effWInitial;
    final int effH = isVideoCodec
        ? (effHInitial < 180 ? 180 : effHInitial) & ~1
        : effHInitial;

    final int pixels = effW * effH;
    final int dynamicFloor = (pixels * 0.6).round().clamp(500000, 2500000);
    final int baseBps =
        ((pixels * effFps * 0.12) * (effQ / 80.0)).round().clamp(dynamicFloor, 35000000);

    return EffectiveStreamTarget(
      width: effW,
      height: effH,
      quality: effQ,
      fps: effFps,
      chroma444: chroma444,
      codecId: codecId,
      useFrameEnvelope: useEnvelope,
      useDirtyRects: useDirtyRects,
      activeClientCount: _liveScratch.length,
      h264BitrateBps: baseBps,
    );
  }
}
