import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../protocol/binary_protocol.dart';
import 'frame_decrypt_isolate.dart';

/// Maximum retained still-frame size (8MB per slot for 4K JPEG/WebP).
const int _maxFrameBytes = 8 * 1024 * 1024;

typedef FrameDecodedAckCallback = void Function(
  int seq,
  int decodeTimeUs,
  int queueDepth,
  int droppedDelta,
);

/// Native display bridge for dynamic 120Hz refresh rate & `FLAG_KEEP_SCREEN_ON`.
///
/// Replaces `wakelock_plus` with 5 lines of native `WindowManager.LayoutParams`
/// flags in `ThermalDisplayBridge.kt` and keeps 120Hz active only while
/// streaming or scrolling.
class NativeDisplayBridge {
  static const MethodChannel _channel = MethodChannel(
    'com.cst.autonomouslan/display',
  );

  static int _screenAwakeRefs = 0;
  static int _highRefreshRefs = 0;

  static Future<void> acquireScreenAwake() async {
    _screenAwakeRefs++;
    if (_screenAwakeRefs == 1 && Platform.isAndroid) {
      try {
        await _channel.invokeMethod<bool>('setScreenAwake', {'enabled': true});
      } catch (_) {}
    }
  }

  static Future<void> releaseScreenAwake() async {
    if (_screenAwakeRefs <= 0) return;
    _screenAwakeRefs--;
    if (_screenAwakeRefs == 0 && Platform.isAndroid) {
      try {
        await _channel.invokeMethod<bool>('setScreenAwake', {'enabled': false});
      } catch (_) {}
    }
  }

  static Future<void> acquireHighRefreshRate() async {
    _highRefreshRefs++;
    if (_highRefreshRefs == 1 && Platform.isAndroid) {
      try {
        await _channel.invokeMethod<bool>(
          'setHighRefreshRate',
          {'enabled': true},
        );
      } catch (_) {}
    }
  }

  static Future<void> releaseHighRefreshRate() async {
    if (_highRefreshRefs <= 0) return;
    _highRefreshRefs--;
    if (_highRefreshRefs == 0 && Platform.isAndroid) {
      try {
        await _channel.invokeMethod<bool>(
          'setHighRefreshRate',
          {'enabled': false},
        );
      } catch (_) {}
    }
  }
}

/// ============================================================================
/// ZERO-GC 120HZ VSYNC-PACED VIDEO & DIRTY-RECT TILE RENDERER WIDGET
/// ============================================================================
/// Features:
/// - Vsync Presentation Latch (`SchedulerBinding.scheduleFrameCallback`)
/// - Zero-copy `ui.ImmutableBuffer.fromUint8List` directly over `sublistView`
/// - Parallel dirty-rect tile decoding via `Future.wait` + GPU Tile Compositor
/// - Sharp Text Rendering (`FilterQuality.medium` default, `high` when zoomed)
/// - Exact `seq` & `decodeTimeUs` callback before vsync paint for `OP_FRAME_ACK`
class ZeroGcVideoRenderer extends StatefulWidget {
  final Stream<Uint8List>? frameStream;
  final Stream<DecryptedVideoFrame>? videoFrameStream;
  final Uint8List? initialFrame;
  final void Function(int opcode)? onRequestKeyframe;
  final void Function(Size frameSize)? onFrameSizeChanged;
  final VoidCallback? onFramePresented;
  final VoidCallback? onFrameDropped;
  final FrameDecodedAckCallback? onFrameDecoded;
  final void Function(int decodeTimeUs, int droppedDelta)? onFrameStats;
  final BoxFit fit;
  final Alignment alignment;
  final FilterQuality filterQuality;
  final bool showLoadingSpinner;

  const ZeroGcVideoRenderer({
    super.key,
    this.frameStream,
    this.videoFrameStream,
    this.initialFrame,
    this.onRequestKeyframe,
    this.onFrameSizeChanged,
    this.onFramePresented,
    this.onFrameDropped,
    this.onFrameDecoded,
    this.onFrameStats,
    this.fit = BoxFit.contain,
    this.alignment = Alignment.center,
    this.filterQuality = FilterQuality.medium,
    this.showLoadingSpinner = true,
  }) : assert(
          frameStream != null || videoFrameStream != null,
          'Either frameStream or videoFrameStream must be provided.',
        );

  @override
  State<ZeroGcVideoRenderer> createState() => ZeroGcVideoRendererState();
}

class ZeroGcVideoRendererState extends State<ZeroGcVideoRenderer> {
  static const int _maxPendingDirtyFrames = 4;
  static const Duration _resyncCooldown = Duration(milliseconds: 1500);

  final ValueNotifier<ui.Image?> _activeImageNotifier =
      ValueNotifier<ui.Image?>(null);
  final ListQueue<DecryptedVideoFrame> _pendingQueue =
      ListQueue<DecryptedVideoFrame>();

  StreamSubscription<Uint8List>? _legacyStreamSub;
  StreamSubscription<DecryptedVideoFrame>? _videoStreamSub;

  bool _isDecoding = false;
  bool _isDisposed = false;
  bool _vsyncScheduled = false;
  ui.Image? _pendingVsyncImage;
  ui.Image? _compositorBaseImage;
  int _compositorWidth = 0;
  int _compositorHeight = 0;
  bool _hasSeenDirtyRects = false;
  Size? _lastFrameSize;
  DateTime? _lastKeyframeResyncAt;
  int _droppedSinceLastAck = 0;

  /// The last decoded video frame dimensions reported by this renderer.
  Size? get lastFrameSize => _lastFrameSize;

  @override
  void initState() {
    super.initState();
    _subscribeToFrames();
    final seed = widget.initialFrame;
    if (seed != null && seed.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_isDisposed && mounted && _activeImageNotifier.value == null) {
          _onLegacyFrameArrival(seed);
        }
      });
    }
  }

  @override
  void didUpdateWidget(ZeroGcVideoRenderer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.frameStream != widget.frameStream ||
        oldWidget.videoFrameStream != widget.videoFrameStream) {
      _pendingQueue.clear();
      _lastFrameSize = null;
      _hasSeenDirtyRects = false;
      unawaited(_legacyStreamSub?.cancel());
      unawaited(_videoStreamSub?.cancel());
      _legacyStreamSub = null;
      _videoStreamSub = null;
      _subscribeToFrames();
      final seed = widget.initialFrame;
      if (seed != null && seed.isNotEmpty && _activeImageNotifier.value == null) {
        _onLegacyFrameArrival(seed);
      }
    } else if (oldWidget.initialFrame != widget.initialFrame &&
        _activeImageNotifier.value == null) {
      final seed = widget.initialFrame;
      if (seed != null && seed.isNotEmpty) {
        _onLegacyFrameArrival(seed);
      }
    }
  }

  void _subscribeToFrames() {
    if (widget.videoFrameStream != null) {
      _videoStreamSub = widget.videoFrameStream!.listen(
        _onVideoFrameArrival,
        onError: (err) {
          debugPrint('[ZeroGC-Pipeline] Video frame stream error: $err');
          _requestKeyframeResync();
        },
      );
      return;
    }
    if (widget.frameStream != null) {
      _legacyStreamSub = widget.frameStream!.listen(
        _onLegacyFrameArrival,
        onError: (err) {
          debugPrint('[ZeroGC-Pipeline] Frame stream error: $err');
          _requestKeyframeResync();
        },
      );
    }
  }

  void _onLegacyFrameArrival(Uint8List rawBytes) {
    _onVideoFrameArrival(
      DecryptedVideoFrame(
        seq: 0,
        outerFlags: ProtocolFlags.none,
        plaintext: rawBytes,
      ),
    );
  }

  /// Vsync-friendly arrival latch:
  /// - Full still frames supersede older queued frames (latest-frame-wins).
  /// - Dirty-rect deltas are preserved in order up to [_maxPendingDirtyFrames].
  void _onVideoFrameArrival(DecryptedVideoFrame frame) {
    if (_isDisposed || !mounted) return;
    if (_isDecoding) {
      final bool isDirty = frame.parsed?.isDirtyRects ?? false;
      if (!isDirty) {
        while (_pendingQueue.isNotEmpty) {
          final dropped = _pendingQueue.removeFirst();
          _droppedSinceLastAck++;
          _emitDropped(dropped);
        }
        _pendingQueue.add(frame);
        return;
      }

      if (_pendingQueue.length >= _maxPendingDirtyFrames) {
        while (_pendingQueue.isNotEmpty) {
          final dropped = _pendingQueue.removeFirst();
          _droppedSinceLastAck++;
          _emitDropped(dropped);
        }
        _requestKeyframeResync();
      }
      _pendingQueue.add(frame);
      return;
    }

    _decodeAndPresent(frame);
  }

  void _emitDropped(DecryptedVideoFrame dropped) {
    try {
      widget.onFrameDropped?.call();
      widget.onFrameDecoded?.call(
        dropped.seq,
        0,
        _pendingQueue.length,
        1,
      );
    } catch (e) {
      debugPrint('[ZeroGC-Pipeline] onFrameDropped error: $e');
    }
  }

  /// Decodes a still JPEG/WebP frame directly from [bytes] (including Protocol
  /// v2 `Uint8List.sublistView` slices) without an intermediate ring-buffer copy,
  /// because `ui.ImmutableBuffer.fromUint8List` copies exact slice bounds natively.
  Future<ui.Image?> _decodeStillImage(Uint8List bytes, int codecId) async {
    if (bytes.length < 4 || bytes.length > _maxFrameBytes) {
      return null;
    }
    if (codecId == FrameCodec.jpeg && !isValidJpegBytes(bytes)) {
      return null;
    }
    if (codecId == FrameCodec.webp && !isValidWebpBytes(bytes)) {
      return null;
    }

    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      codec = await descriptor.instantiateCodec();
      final ui.FrameInfo frameInfo = await codec.getNextFrame();
      return frameInfo.image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  Future<ui.Image?> _composeDirtyRects(
    FrameEnvelopeHeader env,
    List<DirtyRectTile> tiles,
  ) async {
    _hasSeenDirtyRects = true;
    final ui.Image? active = _activeImageNotifier.value;
    final ui.Image? base = (_compositorBaseImage != null &&
            _compositorWidth == env.width &&
            _compositorHeight == env.height)
        ? _compositorBaseImage
        : (active != null &&
                active.width == env.width &&
                active.height == env.height
            ? active
            : null);
    if (base == null) {
      _requestKeyframeResync();
      return null;
    }

    final List<ui.Image?> decodedImages = await Future.wait<ui.Image?>(
      tiles.map((tile) => _decodeStillImage(tile.data, env.codecId)),
    );
    ui.Picture? picture;
    try {
      if (_isDisposed || !mounted) {
        return null;
      }
      for (final img in decodedImages) {
        if (img == null) {
          _requestKeyframeResync();
          return null;
        }
      }

      final ui.PictureRecorder recorder = ui.PictureRecorder();
      final ui.Canvas canvas = ui.Canvas(
        recorder,
        Rect.fromLTWH(0, 0, env.width.toDouble(), env.height.toDouble()),
      );
      final Paint copyPaint = Paint()..filterQuality = FilterQuality.none;
      canvas.drawImage(base, Offset.zero, copyPaint);
      for (int i = 0; i < tiles.length; i++) {
        final tile = tiles[i];
        final img = decodedImages[i]!;
        if (img.width == tile.width && img.height == tile.height) {
          canvas.drawImage(
            img,
            Offset(tile.x.toDouble(), tile.y.toDouble()),
            copyPaint,
          );
        } else {
          canvas.drawImageRect(
            img,
            Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
            Rect.fromLTWH(
              tile.x.toDouble(),
              tile.y.toDouble(),
              tile.width.toDouble(),
              tile.height.toDouble(),
            ),
            copyPaint,
          );
        }
      }
      picture = recorder.endRecording();
      return await picture.toImage(env.width, env.height);
    } finally {
      picture?.dispose();
      for (final img in decodedImages) {
        img?.dispose();
      }
    }
  }

  void _scheduleVsyncPresentation(ui.Image image) {
    _pendingVsyncImage?.dispose();
    _pendingVsyncImage = image;
    if (_vsyncScheduled) return;
    _vsyncScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _vsyncScheduled = false;
      if (_isDisposed || !mounted) {
        _pendingVsyncImage?.dispose();
        _pendingVsyncImage = null;
        return;
      }
      final ui.Image? nextImage = _pendingVsyncImage;
      _pendingVsyncImage = null;
      if (nextImage == null) return;

      final Size decodedSize = Size(
        nextImage.width.toDouble(),
        nextImage.height.toDouble(),
      );
      final ui.Image? oldImage = _activeImageNotifier.value;
      _activeImageNotifier.value = nextImage;
      try {
        widget.onFramePresented?.call();
      } catch (e) {
        debugPrint('[ZeroGC-Pipeline] onFramePresented error: $e');
      }
      if (oldImage != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          oldImage.dispose();
        });
      }
      _reportFrameSizeIfChanged(decodedSize);
    });
  }

  /// Decodes frames iteratively so queued frames never recurse.
  Future<void> _decodeAndPresent(DecryptedVideoFrame initialFrame) async {
    if (!mounted) return;
    _isDecoding = true;
    DecryptedVideoFrame? current = initialFrame;

    try {
      while (current != null && mounted) {
        ui.Image? decodedImage;
        final Stopwatch decodeSw = Stopwatch()..start();
        try {
          final ParsedFramePayload? parsed = current.parsed ??
              ((current.outerFlags & ProtocolFlags.frameMeta) != 0
                  ? parseFrameEnvelopePayload(current.plaintext)
                  : null);

          if (parsed == null) {
            if ((current.outerFlags & ProtocolFlags.frameMeta) != 0) {
              _requestKeyframeResync();
              _emitDropped(current);
            } else {
              decodedImage = await _decodeStillImage(
                current.plaintext,
                FrameCodec.jpeg,
              );
              if (decodedImage == null) {
                _requestKeyframeResync();
                _emitDropped(current);
              }
            }
          } else if (parsed.isDirtyRects) {
            decodedImage = await _composeDirtyRects(
              parsed.envelope!,
              parsed.tiles!,
            );
            if (decodedImage == null) {
              _emitDropped(current);
            }
          } else if (parsed.codec == FrameCodec.jpeg ||
              parsed.codec == FrameCodec.webp) {
            decodedImage = await _decodeStillImage(
              parsed.mediaBytes!,
              parsed.codec,
            );
            if (decodedImage == null) {
              _requestKeyframeResync();
              _emitDropped(current);
            }
          }

          decodeSw.stop();

          if (decodedImage != null && !_isDisposed && mounted) {
            final int decodeUs = decodeSw.elapsedMicroseconds;
            final int droppedDelta = _droppedSinceLastAck + current.droppedDelta;
            _droppedSinceLastAck = 0;

            try {
              widget.onFrameStats?.call(decodeUs, droppedDelta);
              widget.onFrameDecoded?.call(
                current.seq,
                decodeUs,
                _pendingQueue.length + current.queueDepth,
                droppedDelta,
              );
            } catch (e) {
              debugPrint('[ZeroGC-Pipeline] onFrameDecoded error: $e');
            }

            // Lazily clone persistent GPU compositor base only once dirty-rect
            // frames have actually been observed (zero extra GPU clone on full stills).
            if (_hasSeenDirtyRects) {
              _compositorBaseImage?.dispose();
              _compositorBaseImage = decodedImage.clone();
              _compositorWidth = decodedImage.width;
              _compositorHeight = decodedImage.height;
            } else {
              _compositorBaseImage?.dispose();
              _compositorBaseImage = null;
              _compositorWidth = decodedImage.width;
              _compositorHeight = decodedImage.height;
            }

            _scheduleVsyncPresentation(decodedImage);
            decodedImage = null; // Ownership transferred to vsync latch
          }
        } catch (e) {
          debugPrint('[ZeroGC-Pipeline] Hardware decode exception: $e');
          _requestKeyframeResync();
          _emitDropped(current);
        } finally {
          decodedImage?.dispose();
        }

        current =
            _pendingQueue.isNotEmpty ? _pendingQueue.removeFirst() : null;
      }
    } finally {
      _pendingQueue.clear();
      _isDecoding = false;
    }
  }

  /// Safely notifies [ZeroGcVideoRenderer.onFrameSizeChanged] whenever decoded
  /// image dimensions change.
  void _reportFrameSizeIfChanged(Size decodedSize) {
    if (decodedSize.width <= 0 || decodedSize.height <= 0) return;
    if (_lastFrameSize == decodedSize) return;
    _lastFrameSize = decodedSize;
    final callback = widget.onFrameSizeChanged;
    if (callback == null) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_isDisposed && mounted) {
          try {
            widget.onFrameSizeChanged?.call(decodedSize);
          } catch (e) {
            debugPrint('[ZeroGC-Pipeline] onFrameSizeChanged error: $e');
          }
        }
      });
    } else {
      try {
        callback(decodedSize);
      } catch (e) {
        debugPrint('[ZeroGC-Pipeline] onFrameSizeChanged error: $e');
      }
    }
  }

  /// Dispatches Opcode 0xED (OP_FRAME_SYNC) with a 1500ms cooldown throttle.
  void _requestKeyframeResync() {
    final DateTime now = DateTime.now();
    if (_lastKeyframeResyncAt != null &&
        now.difference(_lastKeyframeResyncAt!) < _resyncCooldown) {
      return;
    }
    _lastKeyframeResyncAt = now;
    debugPrint('[ZeroGC-Pipeline] Requesting Keyframe Sync (Opcode 0xED)...');
    widget.onRequestKeyframe?.call(BinaryOpcode.frameSync);
  }

  @override
  void dispose() {
    _isDisposed = true;
    unawaited(_legacyStreamSub?.cancel());
    unawaited(_videoStreamSub?.cancel());
    _pendingQueue.clear();
    _pendingVsyncImage?.dispose();
    _pendingVsyncImage = null;
    _compositorBaseImage?.dispose();
    _compositorBaseImage = null;
    final ui.Image? currentImage = _activeImageNotifier.value;
    _activeImageNotifier.value = null;
    currentImage?.dispose();
    _activeImageNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: ValueListenableBuilder<ui.Image?>(
        valueListenable: _activeImageNotifier,
        builder: (context, imageToRender, _) {
          if (imageToRender == null) {
            if (!widget.showLoadingSpinner) {
              return const SizedBox.expand();
            }
            return Center(
              child: SizedBox(
                width: 32,
                height: 32,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
            );
          }
          return RawImage(
            image: imageToRender,
            fit: widget.fit,
            alignment: widget.alignment,
            filterQuality: widget.filterQuality,
          );
        },
      ),
    );
  }
}

/// Result of feeding a single H.264/HEVC Annex-B access unit into [HardwareH264Decoder].
class H264FeedResult {
  final bool ok;
  final bool rendered;
  final bool needInput;
  final bool needKeyframe;

  const H264FeedResult({
    required this.ok,
    required this.rendered,
    this.needInput = false,
    this.needKeyframe = false,
  });

  factory H264FeedResult.fromPlatformResponse(dynamic resp) {
    if (resp is Map) {
      return H264FeedResult(
        ok: resp['ok'] == true,
        rendered: resp['rendered'] == true,
        needInput: resp['needInput'] == true,
        needKeyframe: resp['needKeyframe'] == true,
      );
    }
    if (resp is bool) {
      return H264FeedResult(ok: resp, rendered: resp);
    }
    return const H264FeedResult(ok: false, rendered: false);
  }
}

/// Hardware Android `MediaCodec` H.264/HEVC Annex-B decoder bound to a Flutter
/// `TextureRegistry.SurfaceProducer` (`Texture(textureId: ...)`).
///
/// Gracefully reports `isSupported() == false` on non-Android platforms or
/// headless widget tests where the platform channel is not registered.
class HardwareH264Decoder {
  static const MethodChannel _channel = MethodChannel(
    'com.cst.autonomouslan/video_decoder',
  );

  static bool? _supportedCache;
  static Future<bool>? _probeFuture;
  static bool? _hevcSupportedCache;
  static Future<bool>? _hevcProbeFuture;
  static bool _methodCallHandlerInstalled = false;
  static final Map<int, HardwareH264Decoder> _activeInstances =
      <int, HardwareH264Decoder>{};

  static int _nextDecoderId = 1;

  @visibleForTesting
  static bool? debugAssumeAndroid;

  @visibleForTesting
  static void resetCachesForTesting() {
    _supportedCache = null;
    _probeFuture = null;
    _hevcSupportedCache = null;
    _hevcProbeFuture = null;
  }

  static bool get _isAndroid => debugAssumeAndroid ?? Platform.isAndroid;

  static void _ensureMethodCallHandler() {
    if (_methodCallHandlerInstalled || !_isAndroid) return;
    _methodCallHandlerInstalled = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'onFirstFrameRendered' && call.arguments is Map) {
        final Map args = call.arguments as Map;
        final int? decoderId = (args['decoderId'] as num?)?.toInt();
        final int? textureId = (args['textureId'] as num?)?.toInt();
        final int width = (args['width'] as num?)?.toInt() ?? 0;
        final int height = (args['height'] as num?)?.toInt() ?? 0;
        if (decoderId != null && textureId != null) {
          final HardwareH264Decoder? inst = _activeInstances[decoderId];
          if (inst != null && !inst._disposed) {
            inst._textureId = textureId;
            if (width > 0 && height > 0) {
              inst._width = width;
              inst._height = height;
            }
            inst.onFirstFrameRendered?.call(textureId, width, height);
          }
        }
      }
      return null;
    });
  }

  /// Optional callback invoked when Android `MediaCodec` renders Frame #1
  /// asynchronously after `feedAnnexB` returned `rendered = false`.
  void Function(int textureId, int width, int height)? onFirstFrameRendered;

  int _decoderId = _nextDecoderId++;
  int? _textureId;
  bool _fusedDecoderActive = false;
  int _width = 0;
  int _height = 0;
  String _mime = 'video/avc';
  bool _disposed = false;

  HardwareH264Decoder() {
    _ensureMethodCallHandler();
    _activeInstances[_decoderId] = this;
  }

  int get decoderId => _decoderId;
  int? get textureId => _textureId;
  bool get isFusedActive => _fusedDecoderActive;
  int get width => _width;
  int get height => _height;
  String get mime => _mime;

  /// Marks that the native fused decrypt+decode pipeline may have allocated a
  /// `MediaCodec` + `HandlerThread` + `SurfaceProducer` under [decoderId], so
  /// [setFrameRate] and [release] always invoke Kotlin cleanup.
  void markFusedActive({bool active = true}) {
    if (_disposed) return;
    _ensureMethodCallHandler();
    _activeInstances[_decoderId] = this;
    _fusedDecoderActive = active;
  }

  /// Probes once whether Android hardware/platform H.264 decoding is available.
  static Future<bool> isSupported() {
    if (_supportedCache != null) {
      return Future<bool>.value(_supportedCache!);
    }
    if (!_isAndroid) {
      _supportedCache = false;
      return Future<bool>.value(false);
    }
    return _probeFuture ??= _probeInternal('isSupported');
  }

  /// Probes once whether Android hardware HEVC (`video/hevc`) decoding is available.
  static Future<bool> isHevcSupported() {
    if (_hevcSupportedCache != null) {
      return Future<bool>.value(_hevcSupportedCache!);
    }
    if (!_isAndroid) {
      _hevcSupportedCache = false;
      return Future<bool>.value(false);
    }
    return _hevcProbeFuture ??= _probeInternal('isHevcSupported', isHevc: true);
  }

  static Future<bool> _probeInternal(String method, {bool isHevc = false}) async {
    bool result = false;
    try {
      final bool? res = await _channel.invokeMethod<bool>(method);
      result = res == true;
    } on MissingPluginException {
      result = false;
    } catch (_) {
      result = false;
    }
    if (isHevc) {
      _hevcSupportedCache = result;
    } else {
      _supportedCache = result;
    }
    return result;
  }

  Future<int?> createOrResize(
    int width,
    int height, {
    double fps = 60.0,
    String mime = 'video/avc',
  }) async {
    if (_disposed || !_isAndroid || width <= 0 || height <= 0) {
      return null;
    }
    if (_textureId != null &&
        _width == width &&
        _height == height &&
        _mime == mime) {
      return _textureId;
    }
    try {
      final int? id = await _channel.invokeMethod<int>(
        'createDecoder',
        <String, Object>{
          'decoderId': _decoderId,
          'width': width,
          'height': height,
          'fps': fps,
          'mime': mime,
        },
      );
      if (_disposed) {
        await release();
        return null;
      }
      _textureId = id;
      if (id != null) {
        _width = width;
        _height = height;
        _mime = mime;
      }
      return id;
    } catch (_) {
      return null;
    }
  }

  Future<H264FeedResult> feedAnnexB(
    Uint8List bytes, {
    required int ptsUs,
    required bool isKeyframe,
    int? width,
    int? height,
    String mime = 'video/avc',
  }) async {
    if (_disposed || !_isAndroid || bytes.isEmpty) {
      return const H264FeedResult(ok: false, rendered: false);
    }
    try {
      final dynamic resp = await _channel.invokeMethod<dynamic>(
        'feedAnnexB',
        <String, Object?>{
          'decoderId': _decoderId,
          'bytes': bytes,
          'ptsUs': ptsUs,
          'isKeyframe': isKeyframe,
          'mime': mime,
          if (width != null) 'width': width,
          if (height != null) 'height': height,
        },
      );
      final H264FeedResult res = H264FeedResult.fromPlatformResponse(resp);
      if (resp is Map && resp['textureId'] is int) {
        _textureId = resp['textureId'] as int;
      }
      if (res.ok && width != null && height != null) {
        _width = width;
        _height = height;
        _mime = mime;
      }
      return res;
    } catch (_) {
      return const H264FeedResult(ok: false, rendered: false);
    }
  }

  Future<void> setFrameRate(double fps) async {
    if (_disposed || (_textureId == null && !_fusedDecoderActive) || !_isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<bool>(
        'setFrameRate',
        <String, Object>{'decoderId': _decoderId, 'fps': fps},
      );
    } catch (_) {}
  }

  Future<void> release() async {
    final bool hadActiveNative = _textureId != null || _fusedDecoderActive;
    final int oldDecoderId = _decoderId;
    _activeInstances.remove(oldDecoderId);
    if (!_disposed) {
      // Rotate decoderId BEFORE invoking native releaseDecoder so a queued
      // release on decoderTaskQueue can never destroy a new fused session.
      _decoderId = _nextDecoderId++;
      _activeInstances[_decoderId] = this;
    }
    _textureId = null;
    _fusedDecoderActive = false;
    _width = 0;
    _height = 0;
    if (!hadActiveNative || !_isAndroid) return;
    try {
      await _channel.invokeMethod<bool>(
        'releaseDecoder',
        <String, Object>{'decoderId': oldDecoderId},
      );
    } catch (_) {}
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _activeInstances.remove(_decoderId);
    unawaited(release());
  }
}
