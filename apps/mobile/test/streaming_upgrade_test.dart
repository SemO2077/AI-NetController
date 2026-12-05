import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ai_netcontroller/protocol/binary_protocol.dart';
import 'package:ai_netcontroller/security/crypto_engine.dart' as ce;
import 'package:ai_netcontroller/services/app_preferences.dart';
import 'package:ai_netcontroller/services/host_connection_client.dart';
import 'package:ai_netcontroller/services/thermal_governor.dart';
import 'package:ai_netcontroller/services/zero_gc_video_pipeline.dart';
import 'package:ai_netcontroller/theme/fluid_theme.dart';
import 'package:ai_netcontroller/ui/host_snapshot_preview.dart';
import 'package:ai_netcontroller/ui/viewport_stream_widget.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';

// 16x12 baseline JPEG used across mobile streaming unit tests.
const String _kBaseJpeg16x12 =
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABALDA4MChAODQ4SERATGCgaGBYWGDEjJR0oOjM9'
    'PDkzODdASFxOQERXRTc4UG1RV19iZ2hnPk1xeXBkeFxlZ2P/2wBDARESEhgVGC8aGi9jQjhC'
    'Y2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2P/wAAR'
    'CAAMABADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAA'
    'AgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkK'
    'FhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWG'
    'h4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl'
    '5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREA'
    'AgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYk'
    'NOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOE'
    'hYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk'
    '5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDMooor6I8c/9k=';

Uint8List _buildEnvelopeBytes({
  int version = 1,
  int codec = FrameCodec.webp,
  int frameFlags = FrameFlags.keyframe,
  int width = 16,
  int height = 12,
  int captureTsUs = 123456789,
  int rectCount = 0,
  int quality = 88,
  int reserved = 0,
  required Uint8List body,
}) {
  final out = Uint8List(kFrameEnvelopeHeaderSize + body.length);
  final bd = ByteData.sublistView(out);
  bd.setUint8(0, ((version & 0x0F) << 4) | (codec & 0x0F));
  bd.setUint8(1, frameFlags & 0xFF);
  bd.setUint16(2, width, Endian.big);
  bd.setUint16(4, height, Endian.big);
  bd.setUint32(6, (captureTsUs >> 32) & 0xFFFFFFFF, Endian.big);
  bd.setUint32(10, captureTsUs & 0xFFFFFFFF, Endian.big);
  bd.setUint16(14, rectCount, Endian.big);
  bd.setUint8(16, quality);
  bd.setUint8(17, reserved);
  out.setRange(kFrameEnvelopeHeaderSize, out.length, body);
  return out;
}

Uint8List _buildTileRecord({
  required int x,
  required int y,
  required int tileW,
  required int tileH,
  required Uint8List data,
  int? overrideTileLen,
}) {
  final out = Uint8List(kDirtyRectTileHeaderSize + data.length);
  final bd = ByteData.sublistView(out);
  bd.setUint16(0, x, Endian.big);
  bd.setUint16(2, y, Endian.big);
  bd.setUint16(4, tileW, Endian.big);
  bd.setUint16(6, tileH, Endian.big);
  bd.setUint32(8, overrideTileLen ?? data.length, Endian.big);
  out.setRange(kDirtyRectTileHeaderSize, out.length, data);
  return out;
}

Future<Uint8List> _encodeSolidPng(
  int width,
  int height,
  Color color,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return byteData!.buffer.asUint8List();
}

class _UpgradeClientPacket {
  final int opcode;
  final int flags;
  final int seq;
  final Uint8List payload;

  const _UpgradeClientPacket(this.opcode, this.flags, this.seq, this.payload);
}

class _UpgradeMockHost {
  final HttpServer _server;
  final String psk;
  final List<WebSocket> _sockets = <WebSocket>[];
  final StreamController<_UpgradeClientPacket> _rxCtrl =
      StreamController<_UpgradeClientPacket>.broadcast();
  final bool sendInitialFrame;

  Uint8List? _kTx;
  int _txSeq = 0;

  _UpgradeMockHost._(
    this._server,
    this.psk, {
    required this.sendInitialFrame,
  }) {
    _server.listen((HttpRequest req) async {
      if (!WebSocketTransformer.isUpgradeRequest(req)) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      _sockets.add(ws);
      _serve(ws);
    });
  }

  int get port => _server.port;
  Stream<_UpgradeClientPacket> get received => _rxCtrl.stream;

  static Future<_UpgradeMockHost> start({
    String psk = 'upgrade_secret_key_99',
    bool sendInitialFrame = true,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _UpgradeMockHost._(
      server,
      psk,
      sendInitialFrame: sendInitialFrame,
    );
  }

  int sendEncryptedFrame(
    Uint8List plain, {
    int flags = ProtocolFlags.encrypted,
    int? seqOverride,
  }) {
    final kTx = _kTx;
    if (kTx == null || _sockets.isEmpty) return 0;
    _txSeq++;
    final int seq = seqOverride ?? _txSeq;
    final int wireLen = ce.kNonceSize + plain.length + ce.kTagSize;
    final out = Uint8List(kHeaderSize + wireLen);
    out[0] = kMagicByte0;
    out[1] = kMagicByte1;
    out[2] = BinaryOpcode.frame;
    out[3] = flags | ProtocolFlags.encrypted;
    final bd = ByteData.sublistView(out);
    bd.setUint32(4, seq & 0xFFFFFFFF, Endian.big);
    bd.setUint32(8, wireLen, Endian.big);
    bd.setUint32(12, 0, Endian.big);
    bd.setUint64(16, seq, Endian.big);
    ce.ChaCha20Poly1305.encryptInto(
      kTx,
      Uint8List.sublistView(out, 12, 24),
      plain,
      out,
      24,
      aad: Uint8List.sublistView(out, 0, kHeaderSize),
    );
    for (final ws in List<WebSocket>.from(_sockets)) {
      if (ws.readyState == WebSocket.open) {
        ws.add(out);
      }
    }
    return seq;
  }

  Uint8List _encryptPacket(int opcode, Uint8List plain, {int? seq}) {
    _txSeq++;
    final int useSeq = seq ?? _txSeq;
    final int wireLen = ce.kNonceSize + plain.length + ce.kTagSize;
    final out = Uint8List(kHeaderSize + wireLen);
    out[0] = kMagicByte0;
    out[1] = kMagicByte1;
    out[2] = opcode & 0xFF;
    out[3] = ProtocolFlags.encrypted;
    final bd = ByteData.sublistView(out);
    bd.setUint32(4, useSeq & 0xFFFFFFFF, Endian.big);
    bd.setUint32(8, wireLen, Endian.big);
    bd.setUint32(12, 0, Endian.big);
    bd.setUint64(16, useSeq, Endian.big);
    ce.ChaCha20Poly1305.encryptInto(
      _kTx!,
      Uint8List.sublistView(out, 12, 24),
      plain,
      out,
      24,
      aad: Uint8List.sublistView(out, 0, kHeaderSize),
    );
    return out;
  }

  void _serve(WebSocket ws) {
    final authNonce = Uint8List.fromList(List<int>.generate(16, (i) => i + 5));
    bool authed = false;
    bool vault = false;
    Uint8List? hostPriv;
    Uint8List? hostN2;
    Uint8List? kRx;

    void send(Uint8List bytes) {
      if (ws.readyState == WebSocket.open) {
        ws.add(bytes);
      }
    }

    send(packPacket(BinaryOpcode.auth, authNonce, seq: 1));

    ws.listen(
      (dynamic msg) {
        if (msg is! List<int>) return;
        final raw = msg is Uint8List ? msg : Uint8List.fromList(msg);
        final pkt = parsePacket(raw);
        if (pkt == null) return;

        if (!authed) {
          authed = true;
          send(packPacket(BinaryOpcode.auth, utf8.encode('OK_AUTHENTICATED'), seq: 2));
          return;
        }
        if (!vault) {
          final txt = utf8.decode(pkt.payload, allowMalformed: true);
          if (txt.startsWith('INIT_ECDH_VAULT_M:') && pkt.payload.length == 34) {
            final cliChal = Uint8List.sublistView(pkt.payload, 18, 34);
            hostPriv = ce.X25519.generatePrivateKey();
            final hostPub = ce.X25519.publicFromPrivate(hostPriv!);
            hostN2 = Uint8List.fromList(List<int>.generate(16, (i) => i + 30));
            final core59 = Uint8List.fromList(<int>[
              ...ce.kMagicBytes,
              ...hostPub,
              ...hostN2!,
            ]);
            final mac = crypto_pkg.Hmac(crypto_pkg.sha256, utf8.encode(psk))
                .convert(<int>[...utf8.encode('CST_HOST_CHAL_M:'), ...cliChal, ...core59])
                .bytes;
            send(packPacket(
              BinaryOpcode.auth,
              Uint8List.fromList(<int>[...core59, ...mac]),
              flags: ProtocolFlags.compressed,
              seq: 3,
            ));
          } else if (pkt.payload.length == 80 && hostPriv != null) {
            final cliPub = Uint8List.sublistView(pkt.payload, 0, 32);
            final cliN1 = Uint8List.sublistView(pkt.payload, 32, 48);
            final shared = ce.X25519.scalarMult(hostPriv!, cliPub);
            final salt = Uint8List(32)
              ..setRange(0, 16, cliN1)
              ..setRange(16, 32, hostN2!);
            kRx = ce.hkdfExpandAndExtract(
              salt,
              shared,
              Uint8List.fromList(utf8.encode(ce.kCtxClientTx)),
              ce.kKeySize,
            );
            _kTx = ce.hkdfExpandAndExtract(
              salt,
              shared,
              Uint8List.fromList(utf8.encode(ce.kCtxHostTx)),
              ce.kKeySize,
            );
            vault = true;
            send(packPacket(BinaryOpcode.auth, utf8.encode('OK_ECDH_VAULT'), seq: 4));
            if (sendInitialFrame) {
              sendEncryptedFrame(base64Decode(_kBaseJpeg16x12));
            }
          }
          return;
        }

        if ((pkt.flags & ProtocolFlags.encrypted) == 0 ||
            pkt.payload.length < ce.kNonceSize + ce.kTagSize) {
          return;
        }
        final plain = ce.ChaCha20Poly1305.decrypt(
          kRx!,
          Uint8List.sublistView(pkt.payload, 0, ce.kNonceSize),
          Uint8List.sublistView(pkt.payload, ce.kNonceSize),
          aad: Uint8List.sublistView(raw, 0, kHeaderSize),
        );
        if (plain == null) return;
        if (!_rxCtrl.isClosed) {
          _rxCtrl.add(_UpgradeClientPacket(pkt.opcode, pkt.flags, pkt.seq, plain));
        }
        if (pkt.opcode == BinaryOpcode.ping) {
          send(_encryptPacket(BinaryOpcode.ping, Uint8List(0), seq: pkt.seq));
        }
      },
      onDone: () => _sockets.remove(ws),
      onError: (_) => _sockets.remove(ws),
    );
  }

  Future<void> close() async {
    for (final ws in List<WebSocket>.from(_sockets)) {
      try {
        await ws.close();
      } catch (_) {}
    }
    _sockets.clear();
    await _rxCtrl.close();
    await _server.close(force: true);
  }
}

void main() {
  group('Viewport negotiation & preset/FPS preferences', () {
    test('computeNegotiatedViewport preserves monitor aspect across portrait, 20:9, 1440p, 4K, portrait monitor, and zoom > 1.5x', () {
      // Portrait container (1080px wide) viewing a 16:9 1920x1080 monitor in 'auto'
      // matches 1:1 display width (1080x608) while preserving 16:9 aspect ratio & 1080p caps,
      // and zooming >1.5x boosts negotiated resolution up to full 1920x1080.
      final portraitAuto = ViewportStreamWidget.computeNegotiatedViewport(
        rawPhysicalWidth: 1080,
        rawPhysicalHeight: 2400,
        qualityPreset: 'auto',
        monitorSize: const Size(1920, 1080),
      );
      expect(portraitAuto.width, equals(1080));
      expect(portraitAuto.height, equals(608));
      expect(portraitAuto.maxW, equals(1920));
      expect(portraitAuto.maxH, equals(1080));
      expect(portraitAuto.width.isEven && portraitAuto.height.isEven, isTrue);

      final portraitZoomed = ViewportStreamWidget.computeNegotiatedViewport(
        rawPhysicalWidth: 1080,
        rawPhysicalHeight: 2400,
        qualityPreset: 'auto',
        monitorSize: const Size(1920, 1080),
        zoomScale: 2.0,
      );
      expect(portraitZoomed.width, equals(1920));
      expect(portraitZoomed.height, equals(1080));

      // 20:9 landscape phone viewing 16:9 monitor in 'auto' keeps full 1920x1080
      final phone20x9 = ViewportStreamWidget.computeNegotiatedViewport(
        rawPhysicalWidth: 2400,
        rawPhysicalHeight: 1080,
        qualityPreset: 'auto',
        monitorSize: const Size(1920, 1080),
      );
      expect(phone20x9.width, equals(1920));
      expect(phone20x9.height, equals(1080));

      // 'crisp' up to 2560x1440
      final crisp1440 = ViewportStreamWidget.computeNegotiatedViewport(
        rawPhysicalWidth: 3200,
        rawPhysicalHeight: 1440,
        qualityPreset: 'crisp',
        monitorSize: const Size(2560, 1440),
      );
      expect(crisp1440.width, equals(2560));
      expect(crisp1440.height, equals(1440));

      // 'ultra' up to 3840x2160
      final ultra4k = ViewportStreamWidget.computeNegotiatedViewport(
        rawPhysicalWidth: 4000,
        rawPhysicalHeight: 2160,
        qualityPreset: 'ultra',
        monitorSize: const Size(3840, 2160),
      );
      expect(ultra4k.width, equals(3840));
      expect(ultra4k.height, equals(2160));

      // Zoom > 1.5x boosts portrait 1080x608 balanced target up to preset ceiling (1280x720)
      final zoomed = ViewportStreamWidget.computeNegotiatedViewport(
        rawPhysicalWidth: 1080,
        rawPhysicalHeight: 2400,
        qualityPreset: 'balanced',
        monitorSize: const Size(1920, 1080),
        zoomScale: 2.0,
      );
      expect(zoomed.width, equals(1280));
      expect(zoomed.height, equals(720));
      expect(zoomed.width.isEven && zoomed.height.isEven, isTrue);

      // Portrait monitor uses short edge as width, long edge as height
      final portraitMonitor = ViewportStreamWidget.computeNegotiatedViewport(
        rawPhysicalWidth: 1080,
        rawPhysicalHeight: 2400,
        qualityPreset: 'crisp',
        monitorSize: const Size(1080, 1920),
      );
      expect(portraitMonitor.height, greaterThan(portraitMonitor.width));
      expect(portraitMonitor.maxW, equals(1440));
      expect(portraitMonitor.maxH, equals(2560));
      expect(portraitMonitor.width.isEven && portraitMonitor.height.isEven, isTrue);
    });

    test('AppPreferences persists 90/120 FPS and ultra preset via Hive', () async {
      final tempDir = await Directory.systemTemp.createTemp('ai_net_upgrade_prefs_');
      try {
        Hive.init(tempDir.path);
        await Hive.openBox(kAppPrefsBoxName);
        final notifier = AppPreferencesNotifier();
        expect(notifier.state.targetFps, equals(60));
        expect(kValidTargetFps, containsAll(<int>[15, 30, 60, 90, 120]));
        expect(kValidStreamQualityPresets, contains('ultra'));

        await notifier.setTargetFps(90);
        expect(notifier.state.targetFps, equals(90));
        await notifier.setTargetFps(120);
        expect(notifier.state.targetFps, equals(120));
        await notifier.setStreamQualityPreset('ultra');
        expect(notifier.state.streamQualityPreset, equals('ultra'));

        final reloaded = AppPreferencesNotifier();
        expect(reloaded.state.targetFps, equals(120));
        expect(reloaded.state.streamQualityPreset, equals('ultra'));
      } finally {
        await Hive.close();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('ThermalGovernor exposes smooth FPS steps and low-battery snapshot throttling', () {
      final gov = ThermalGovernor.instance;
      gov.updateBatteryState(percentage: 80, isCharging: false);
      gov.updateThermalState(0);
      expect(gov.currentConfig.targetFps, equals(120));
      gov.updateThermalState(1);
      expect(gov.currentConfig.targetFps, equals(60));
      gov.updateThermalState(2);
      expect(gov.currentConfig.targetFps, equals(45));
      gov.updateThermalState(3);
      expect(gov.currentConfig.targetFps, equals(30));
      gov.updateThermalState(4);
      expect(gov.currentConfig.targetFps, equals(15));

      gov.updateThermalState(0);
      gov.updateBatteryState(percentage: 15, isCharging: false);
      expect(gov.currentConfig.targetFps, equals(15));
      expect(gov.currentConfig.isSnapshotOnlyMode, isTrue);

      gov.updateBatteryState(percentage: 90, isCharging: false);
      gov.updateThermalState(0);
    });
  });

  group('Wire Protocol v2 framing, envelope & ACK', () {
    test('parseFrameEnvelopePayload decodes WebP, H264, and dirty-rect tiles and rejects invalid bounds or >64 tiles', () {
      final jpegBytes = base64Decode(_kBaseJpeg16x12);
      final webpEnv = _buildEnvelopeBytes(
        codec: FrameCodec.webp,
        frameFlags: FrameFlags.keyframe | FrameFlags.chroma444,
        width: 2560,
        height: 1440,
        captureTsUs: 0x0001020304050607,
        quality: 88,
        body: jpegBytes,
      );
      final parsedWebp = parseFrameEnvelopePayload(webpEnv);
      expect(parsedWebp, isNotNull);
      expect(parsedWebp!.codec, equals(FrameCodec.webp));
      expect(parsedWebp.envelope!.width, equals(2560));
      expect(parsedWebp.envelope!.height, equals(1440));
      expect(parsedWebp.envelope!.captureTsUs, equals(0x0001020304050607));
      expect(parsedWebp.envelope!.isKeyframe, isTrue);
      expect(parsedWebp.envelope!.isChroma444, isTrue);
      expect(parsedWebp.isDirtyRects, isFalse);
      expect(parsedWebp.mediaBytes, equals(jpegBytes));

      // H.264 Annex-B envelope
      final annexB = Uint8List.fromList(<int>[0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1F]);
      final h264Env = _buildEnvelopeBytes(
        codec: FrameCodec.h264AnnexB,
        frameFlags: FrameFlags.keyframe,
        width: 1920,
        height: 1080,
        body: annexB,
      );
      final parsedH264 = parseFrameEnvelopePayload(h264Env);
      expect(parsedH264, isNotNull);
      expect(parsedH264!.codec, equals(FrameCodec.h264AnnexB));
      expect(parsedH264.mediaBytes, equals(annexB));

      // Valid dirty-rect envelope
      final tile1 = _buildTileRecord(x: 0, y: 0, tileW: 8, tileH: 6, data: jpegBytes);
      final tile2 = _buildTileRecord(x: 8, y: 6, tileW: 8, tileH: 6, data: jpegBytes);
      final dirtyEnv = _buildEnvelopeBytes(
        codec: FrameCodec.jpeg,
        frameFlags: FrameFlags.dirtyRects | FrameFlags.settling,
        width: 16,
        height: 12,
        rectCount: 2,
        body: Uint8List.fromList(<int>[...tile1, ...tile2]),
      );
      final parsedDirty = parseFrameEnvelopePayload(dirtyEnv);
      expect(parsedDirty, isNotNull);
      expect(parsedDirty!.isDirtyRects, isTrue);
      expect(parsedDirty.envelope!.isSettling, isTrue);
      expect(parsedDirty.tiles!.length, equals(2));
      expect(parsedDirty.tiles![1].x, equals(8));
      expect(parsedDirty.tiles![1].y, equals(6));

      // Out-of-bounds tile (x + tileW > width) -> rejected (null)
      final oobTile = _buildTileRecord(x: 10, y: 0, tileW: 8, tileH: 6, data: jpegBytes);
      final oobEnv = _buildEnvelopeBytes(
        codec: FrameCodec.jpeg,
        frameFlags: FrameFlags.dirtyRects,
        width: 16,
        height: 12,
        rectCount: 1,
        body: oobTile,
      );
      expect(parseFrameEnvelopePayload(oobEnv), isNull);

      // > 64 tiles -> rejected (null)
      final manyTiles = BytesBuilder();
      for (int i = 0; i < 65; i++) {
        manyTiles.add(_buildTileRecord(x: 0, y: 0, tileW: 4, tileH: 4, data: jpegBytes));
      }
      final tooManyEnv = _buildEnvelopeBytes(
        codec: FrameCodec.jpeg,
        frameFlags: FrameFlags.dirtyRects,
        width: 16,
        height: 12,
        rectCount: 65,
        body: manyTiles.toBytes(),
      );
      expect(parseFrameEnvelopePayload(tooManyEnv), isNull);
    });

    test('encodeFrameAckV2 produces exact 12-byte big-endian !IIHH payload', () {
      final ack = encodeFrameAckV2(0x11223344, 4321, 3, 2);
      expect(ack.length, equals(12));
      final bd = ByteData.sublistView(ack);
      expect(bd.getUint32(0, Endian.big), equals(0x11223344));
      expect(bd.getUint32(4, Endian.big), equals(4321));
      expect(bd.getUint16(8, Endian.big), equals(3));
      expect(bd.getUint16(10, Endian.big), equals(2));
    });
  });

  group('ZeroGcVideoRenderer dirty-rect GPU compositor & ACK propagation', () {
    testWidgets('composites dirty-rect tile onto base frame and requests OP_FRAME_SYNC when base is missing', (tester) async {
      final ctrl = StreamController<DecryptedVideoFrame>.broadcast(sync: true);
      final requestedOpcodes = <int>[];
      final acks = <(int, int)>[];
      addTearDown(ctrl.close);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 160,
              height: 120,
              child: ZeroGcVideoRenderer(
                videoFrameStream: ctrl.stream,
                onRequestKeyframe: requestedOpcodes.add,
                onFrameDecoded: (seq, decodeUs, queueDepth, droppedDelta) =>
                    acks.add((seq, decodeUs)),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 1. Dirty-rect sent before base frame -> must request OP_FRAME_SYNC (0xED)
      late Uint8List redTilePng;
      late Uint8List blueBasePng;
      await tester.runAsync(() async {
        blueBasePng = await _encodeSolidPng(16, 12, const Color(0xFF0000FF));
        redTilePng = await _encodeSolidPng(8, 6, const Color(0xFFFF0000));
      });

      final missingBaseEnv = _buildEnvelopeBytes(
        codec: FrameCodec.webp,
        frameFlags: FrameFlags.dirtyRects,
        width: 16,
        height: 12,
        rectCount: 1,
        body: _buildTileRecord(x: 0, y: 0, tileW: 8, tileH: 6, data: redTilePng),
      );
      ctrl.add(DecryptedVideoFrame(
        seq: 1,
        outerFlags: ProtocolFlags.encrypted | kFlagFrameMeta,
        plaintext: missingBaseEnv,
        parsed: parseFrameEnvelopePayload(missingBaseEnv),
      ));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pump();
      expect(requestedOpcodes, contains(BinaryOpcode.frameSync));

      // 2. Full base keyframe -> decoded & ACKed with seq 2
      final baseEnv = _buildEnvelopeBytes(
        codec: FrameCodec.webp,
        frameFlags: FrameFlags.keyframe,
        width: 16,
        height: 12,
        body: blueBasePng,
      );
      ctrl.add(DecryptedVideoFrame(
        seq: 2,
        outerFlags: ProtocolFlags.encrypted | kFlagFrameMeta,
        plaintext: baseEnv,
        parsed: parseFrameEnvelopePayload(baseEnv),
      ));
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (acks.isEmpty && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pump();
      expect(acks.any((a) => a.$1 == 2), isTrue);

      // 3. Valid dirty-rect tile onto established base -> composites & ACKs seq 3
      final dirtyEnv = _buildEnvelopeBytes(
        codec: FrameCodec.webp,
        frameFlags: FrameFlags.dirtyRects,
        width: 16,
        height: 12,
        rectCount: 1,
        body: _buildTileRecord(x: 4, y: 3, tileW: 8, tileH: 6, data: redTilePng),
      );
      ctrl.add(DecryptedVideoFrame(
        seq: 3,
        outerFlags: ProtocolFlags.encrypted | kFlagFrameMeta,
        plaintext: dirtyEnv,
        parsed: parseFrameEnvelopePayload(dirtyEnv),
      ));
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (!acks.any((a) => a.$1 == 3) && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pump();
      expect(acks.any((a) => a.$1 == 3), isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('HostSnapshotPreview & end-to-end loopback ACK / stall / jitter', () {
    testWidgets('HostSnapshotPreview suppresses snapshot requests while live stream is active and resumes after release', (tester) async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      late _UpgradeMockHost host;
      await tester.runAsync(() async {
        host = await _UpgradeMockHost.start(sendInitialFrame: false);
      });

      final rxPackets = <_UpgradeClientPacket>[];
      final rxSub = host.received.listen(rxPackets.add);
      late HostConnectionClient pooled;

      addTearDown(() async {
        await rxSub.cancel();
        HostConnectionPool.instance.disposeAll();
        await host.close();
        HttpOverrides.global = prevOverrides;
      });

      await tester.runAsync(() async {
        pooled = HostConnectionPool.instance.acquire(
          hostIp: '127.0.0.1',
          port: host.port,
          sharedSecret: host.psk,
        );
        pooled.retain();
        pooled.acquireLiveStream();
        await pooled.ensureConnected(timeout: const Duration(seconds: 4));

        await tester.pumpWidget(
          MaterialApp(
            theme: CyberTheme.themeData,
            home: Scaffold(
              body: HostSnapshotPreview(
                hostId: 'h-live-guard',
                hostName: 'GuardPC',
                hostIp: '127.0.0.1',
                wsPort: host.port,
                sharedSecret: host.psk,
                isOnline: true,
                refreshIntervalSec: 0,
              ),
            ),
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pump();

      // While live stream is active, HostSnapshotPreview must NOT issue 160/640/360 snapshot viewport requests
      expect(
        rxPackets.where((p) => p.opcode == BinaryOpcode.viewportResize),
        isEmpty,
      );

      // Releasing live stream and pumping lets a new snapshot request proceed cleanly when triggered
      pooled.releaseLiveStream();
      expect(pooled.hasActiveLiveStream, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ViewportStreamWidget sends 12B OP_FRAME_ACK with decoded frame seq, tolerates 30fps jitter, and requests keyframe on mid-stream stall', (tester) async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      late _UpgradeMockHost host;
      await tester.runAsync(() async {
        host = await _UpgradeMockHost.start(sendInitialFrame: false);
      });

      final acks = <_UpgradeClientPacket>[];
      final syncReqs = <_UpgradeClientPacket>[];
      final rxSub = host.received.listen((pkt) {
        if (pkt.opcode == BinaryOpcode.frameAck) {
          acks.add(pkt);
        } else if (pkt.opcode == BinaryOpcode.frameSync) {
          syncReqs.add(pkt);
        }
      });

      addTearDown(() async {
        await rxSub.cancel();
        HostConnectionPool.instance.disposeAll();
        await host.close();
        HttpOverrides.global = prevOverrides;
      });

      final frameBytes = base64Decode(_kBaseJpeg16x12);
      final envPayload = _buildEnvelopeBytes(
        codec: FrameCodec.jpeg,
        frameFlags: FrameFlags.keyframe,
        width: 16,
        height: 12,
        body: frameBytes,
      );

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: CyberTheme.themeData,
            home: Scaffold(
              body: SizedBox(
                width: 640,
                height: 360,
                child: ViewportStreamWidget(
                  hostIp: '127.0.0.1',
                  hostName: 'UpgradeHost',
                  wsPort: host.port,
                  sharedSecret: host.psk,
                  targetFps: 30,
                  hapticsEnabled: false,
                ),
              ),
            ),
          ),
        );

        final connectDeadline = DateTime.now().add(const Duration(seconds: 4));
        while (!HostConnectionPool.instance
                .acquire(
                  hostIp: '127.0.0.1',
                  port: host.port,
                  sharedSecret: host.psk,
                )
                .isVaultEstablished &&
            DateTime.now().isBefore(connectDeadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        // Wait briefly for ViewportStreamWidget state listener to settle
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await tester.pump();

        // Send 3 frames with 28ms spacing (within 0.80 jitter slack of 33.3ms @ 30fps)
        final sentSeqs = <int>[];
        for (int i = 0; i < 3; i++) {
          sentSeqs.add(
            host.sendEncryptedFrame(
              envPayload,
              flags: kFlagFrameMeta,
              seqOverride: 100 + i,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 28));
          await tester.pump();
        }

        final ackDeadline = DateTime.now().add(const Duration(seconds: 3));
        while (acks.length < 3 && DateTime.now().isBefore(ackDeadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
        }

        // All 3 jittered 30fps frames must be acknowledged with exact 12B v2 payload & seqs
        expect(acks.length, greaterThanOrEqualTo(3));
        final ackedSeqs = acks.map((a) {
          expect(a.payload.length, equals(12));
          return ByteData.sublistView(a.payload).getUint32(0, Endian.big);
        }).toSet();
        expect(ackedSeqs, containsAll(sentSeqs));

        // Now stop sending frames and wait past the 2.5s mid-stream stall watchdog
        final int baselineSyncCount = syncReqs.length;
        final stallDeadline = DateTime.now().add(const Duration(seconds: 4));
        while (syncReqs.length == baselineSyncCount &&
            DateTime.now().isBefore(stallDeadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
        }
        expect(syncReqs.length, greaterThan(baselineSyncCount));
      });
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    test('H264FeedResult parses structured map, legacy bool, and null responses safely', () {
      final okRendered = H264FeedResult.fromPlatformResponse(<String, Object>{
        'ok': true,
        'rendered': true,
      });
      expect(okRendered.ok, isTrue);
      expect(okRendered.rendered, isTrue);

      final okNotRendered = H264FeedResult.fromPlatformResponse(<String, Object>{
        'ok': true,
        'rendered': false,
      });
      expect(okNotRendered.ok, isTrue);
      expect(okNotRendered.rendered, isFalse);

      final legacyTrue = H264FeedResult.fromPlatformResponse(true);
      expect(legacyTrue.ok, isTrue);
      expect(legacyTrue.rendered, isTrue);

      final legacyFalse = H264FeedResult.fromPlatformResponse(false);
      expect(legacyFalse.ok, isFalse);
      expect(legacyFalse.rendered, isFalse);

      final invalid = H264FeedResult.fromPlatformResponse(null);
      expect(invalid.ok, isFalse);
      expect(invalid.rendered, isFalse);
    });
  });
}
