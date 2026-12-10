import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ainet_core/protocol.dart' show FrameEnvelope;
import 'package:ai_netcontroller/protocol/binary_protocol.dart';
import 'package:ai_netcontroller/security/crypto_engine.dart';
import 'package:ai_netcontroller/services/app_preferences.dart';
import 'package:ai_netcontroller/services/frame_decrypt_isolate.dart';
import 'package:ai_netcontroller/services/thermal_governor.dart';
import 'package:ai_netcontroller/services/zero_gc_video_pipeline.dart';
import 'package:ai_netcontroller/theme/fluid_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> _encodeSolidPng(int width, int height, Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  picture.dispose();
  image.dispose();
  return byteData!.buffer.asUint8List();
}

Uint8List _buildMinimalValidJpeg() {
  // Minimal valid 1x1 baseline JPEG bytes (SOI ... EOI) for frame validation tests.
  return Uint8List.fromList(<int>[
    0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01,
    0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9,
  ]);
}

Uint8List _buildEncryptedVideoPacket({
  required Uint8List key,
  required int seq,
  required Uint8List frameEnvelopeBytes,
}) {
  const int flags = ProtocolFlags.encrypted | ProtocolFlags.frameMeta;
  final Uint8List nonce = Uint8List(kNonceSize);
  final ByteData nonceBd = ByteData.sublistView(nonce);
  nonceBd.setUint32(0, 0, Endian.big);
  nonceBd.setUint64(4, seq, Endian.big);

  final int wirePayloadLen = kNonceSize + frameEnvelopeBytes.length + kTagSize;
  final Uint8List out = Uint8List(kHeaderSize + wirePayloadLen);
  writeHeader(
    out,
    opcode: BinaryOpcode.frame,
    payloadLength: wirePayloadLen,
    flags: flags,
    seq: seq,
  );
  out.setRange(kHeaderSize, kHeaderSize + kNonceSize, nonce);
  final Uint8List aad = Uint8List.sublistView(out, 0, kHeaderSize);
  PureDartChaCha20Poly1305Backend().encryptInto(
    key,
    nonce,
    frameEnvelopeBytes,
    out,
    kHeaderSize + kNonceSize,
    aad: aad,
  );
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Fused Native MediaCodec Metadata & Pipeline', () {
    tearDown(() {
      NativeAeadBridge.debugFusedDecryptOverride = null;
      NativeAeadBridge.debugDecryptOverride = null;
    });

    test('FusedDecodeMetadata encodes and decodes 16-byte struct accurately', () {
      const original = FusedDecodeMetadata(
        status: FusedDecodeStatus.decodedOk,
        codecId: FrameCodec.hevcAnnexB,
        frameFlags: FrameFlags.keyframe,
        rendered: true,
        outerFlags: ProtocolFlags.encrypted | ProtocolFlags.frameMeta,
        width: 2560,
        height: 1440,
        textureId: 42,
        elapsedUs: 315,
      );
      final encoded = original.encode();
      expect(encoded.length, equals(FusedDecodeMetadata.byteSize));

      final decoded = FusedDecodeMetadata.fromBytes(
        ByteData.sublistView(encoded),
      );
      expect(decoded, isNotNull);
      expect(decoded!.status, equals(FusedDecodeStatus.decodedOk));
      expect(decoded.codecId, equals(FrameCodec.hevcAnnexB));
      expect(decoded.frameFlags, equals(FrameFlags.keyframe));
      expect(decoded.isKeyframe, isTrue);
      expect(decoded.rendered, isTrue);
      expect(
        decoded.outerFlags,
        equals(ProtocolFlags.encrypted | ProtocolFlags.frameMeta),
      );
      expect(decoded.width, equals(2560));
      expect(decoded.height, equals(1440));
      expect(decoded.textureId, equals(42));
      expect(decoded.elapsedUs, equals(315));

      expect(FusedDecodeMetadata.fromBytes(ByteData(15)), isNull);
    });

    test('NativeAeadBridge.parseFusedReply handles all status codes and payloads', () {
      final okBytes = const FusedDecodeMetadata(
        status: FusedDecodeStatus.decodedOk,
        codecId: FrameCodec.h264AnnexB,
        frameFlags: FrameFlags.keyframe,
        rendered: true,
        outerFlags: ProtocolFlags.frameMeta,
        width: 1920,
        height: 1080,
        textureId: 9,
        elapsedUs: 120,
      ).encode();
      final okRes = NativeAeadBridge.parseFusedReply(
        ByteData.sublistView(okBytes),
      );
      expect(okRes.errorKind, isNull);
      expect(okRes.payload, isNull);
      expect(okRes.meta?.textureId, equals(9));

      // Plaintext still image returns [16B meta][plaintext]
      final metaBytes = const FusedDecodeMetadata(
        status: FusedDecodeStatus.plaintextFrame,
        codecId: FrameCodec.jpeg,
        frameFlags: 0,
        rendered: false,
        outerFlags: ProtocolFlags.frameMeta,
        width: 800,
        height: 600,
        textureId: -1,
        elapsedUs: 80,
      ).encode();
      final stillPayload = Uint8List.fromList([1, 2, 3, 4]);
      final combined = Uint8List(metaBytes.length + stillPayload.length)
        ..setRange(0, metaBytes.length, metaBytes)
        ..setRange(
          metaBytes.length,
          metaBytes.length + stillPayload.length,
          stillPayload,
        );
      final stillRes = NativeAeadBridge.parseFusedReply(
        ByteData.sublistView(combined),
      );
      expect(stillRes.errorKind, isNull);
      expect(stillRes.payload, equals(stillPayload));

      for (final pair in [
        (FusedDecodeStatus.aeadFail, 'aead'),
        (FusedDecodeStatus.headerError, 'header'),
        (FusedDecodeStatus.codecError, 'codec'),
        (FusedDecodeStatus.fallback, 'fallback'),
      ]) {
        final errBytes = FusedDecodeMetadata(
          status: pair.$1,
          codecId: FrameCodec.h264AnnexB,
          frameFlags: 0,
          rendered: false,
          outerFlags: 0,
          width: 0,
          height: 0,
          textureId: -1,
          elapsedUs: 0,
        ).encode();
        final errRes = NativeAeadBridge.parseFusedReply(
          ByteData.sublistView(errBytes),
        );
        expect(errRes.errorKind, equals(pair.$2));
      }
    });

    test(
      'FrameDecryptIsolate handles fused decodedOk, codecError, and TransferableTypedData fallback',
      () async {
        final key = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
        final jpeg = _buildMinimalValidJpeg();
        const env = FrameEnvelope(
          codecId: FrameCodec.jpeg,
          frameFlags: FrameFlags.keyframe,
          width: 1,
          height: 1,
          captureTsUs: 1000,
        );
        final fullEnvBytes = Uint8List(kFrameEnvelopeHeaderSize + jpeg.length)
          ..setRange(0, kFrameEnvelopeHeaderSize, env.encodeHeader())
          ..setRange(
            kFrameEnvelopeHeaderSize,
            kFrameEnvelopeHeaderSize + jpeg.length,
            jpeg,
          );

        final packet1 = _buildEncryptedVideoPacket(
          key: key,
          seq: 1,
          frameEnvelopeBytes: fullEnvBytes,
        );
        final packet2 = _buildEncryptedVideoPacket(
          key: key,
          seq: 2,
          frameEnvelopeBytes: fullEnvBytes,
        );
        final packet3 = _buildEncryptedVideoPacket(
          key: key,
          seq: 3,
          frameEnvelopeBytes: fullEnvBytes,
        );

        final delivered = <DecryptedVideoFrame>[];
        final errors = <String>[];
        final completer3 = Completer<void>();

        late final FrameDecryptIsolate isolate;
        isolate = FrameDecryptIsolate(
          recvKey: key,
          onFrameReady: (frame) {
            delivered.add(frame);
            if (frame.seq == 3 && !completer3.isCompleted) {
              completer3.complete();
            }
          },
          onDecryptError: (seq, reason) => errors.add('$seq:$reason'),
        );
        addTearDown(isolate.dispose);
        await isolate.ready;
        isolate.forceNativeAeadForTest(enabled: true, fused: true);
        isolate.setFusedDecoderId(77);
        expect(isolate.fusedDecoderId, equals(77));

        int mode = 0;
        NativeAeadBridge.debugFusedDecryptOverride = (sid, decId, raw) async {
          expect(decId, equals(77));
          mode++;
          if (mode == 1) {
            return (
              meta: const FusedDecodeMetadata(
                status: FusedDecodeStatus.decodedOk,
                codecId: FrameCodec.hevcAnnexB,
                frameFlags: FrameFlags.keyframe,
                rendered: true,
                outerFlags: ProtocolFlags.encrypted | ProtocolFlags.frameMeta,
                width: 1920,
                height: 1080,
                textureId: 12,
                elapsedUs: 95,
              ),
              payload: null,
              errorKind: null,
            );
          }
          if (mode == 2) {
            return (
              meta: const FusedDecodeMetadata(
                status: FusedDecodeStatus.codecError,
                codecId: FrameCodec.h264AnnexB,
                frameFlags: 0,
                rendered: false,
                outerFlags: ProtocolFlags.encrypted | ProtocolFlags.frameMeta,
                width: 1920,
                height: 1080,
                textureId: 12,
                elapsedUs: 110,
              ),
              payload: null,
              errorKind: 'codec',
            );
          }
          // mode == 3 -> triggers Dart isolate TransferableTypedData fallback!
          return (meta: null, payload: null, errorKind: 'fallback');
        };

        // Packet 1 -> native fused decodedOk (HEVC)
        isolate.enqueueEncryptedFrame(packet1, 1);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(delivered.length, equals(1));
        expect(delivered[0].isNativeDecoded, isTrue);
        expect(delivered[0].nativeRendered, isTrue);
        expect(delivered[0].nativeTextureId, equals(12));
        expect(delivered[0].nativeCodecId, equals(FrameCodec.hevcAnnexB));
        expect(delivered[0].plaintext, isEmpty);
        expect(isolate.lastVerifiedNonceSeq, equals(1));

        // Packet 2 -> native fused codecError
        isolate.enqueueEncryptedFrame(packet2, 2);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(delivered.length, equals(2));
        expect(delivered[1].isNativeDecoded, isTrue);
        expect(delivered[1].nativeCodecError, isTrue);
        expect(delivered[1].nativeRendered, isFalse);

        // Packet 3 -> fallback to Dart background worker via TransferableTypedData
        isolate.enqueueEncryptedFrame(packet3, 3);
        await completer3.future.timeout(const Duration(seconds: 5));
        expect(delivered.length, equals(3));
        expect(delivered[2].isNativeDecoded, isFalse);
        expect(delivered[2].plaintext, equals(fullEnvBytes));
        expect(errors, isEmpty);
      },
    );
  });

  group('ThermalGovernor -> CyberPalette & FluidMetrics', () {
    tearDown(() {
      ThermalGovernor.instance.forceProfile(ThermalProfile.nominal);
    });

    test('ThermalGovernor degrades CyberPalette blurSigma and shadows across thermal tiers', () {
      final base = CyberPalette.fromPreset(
        CyberAccentPreset.violet,
        glass: GlassIntensity.ultra,
        themeMode: AppThemeMode.dark,
      );

      final nominal = base.withThermalConfig(ThermalConfig.nominal);
      expect(nominal.effectiveBlurSigma, equals(base.glass.blurSigma));
      expect(nominal.thermalForceFlatAcrylic, isFalse);
      expect(nominal.elevationShadows(isSelected: true), isNotEmpty);

      final severe = base.withThermalConfig(ThermalConfig.severe);
      expect(severe.effectiveBlurSigma, lessThan(nominal.effectiveBlurSigma));
      expect(severe.thermalShadowScale, lessThan(1.0));

      final critical = base.withThermalConfig(ThermalConfig.critical);
      expect(critical.effectiveBlurSigma, equals(0.0));
      expect(critical.thermalForceFlatAcrylic, isTrue);
      expect(critical.elevationShadows(isSelected: false), isEmpty);
    });

    test('cyberPaletteProvider reacts live to ThermalGovernor profile shifts', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      ThermalGovernor.instance.forceProfile(ThermalProfile.nominal);
      final initial = container.read(cyberPaletteProvider);
      expect(initial.thermalBlurScale, equals(1.0));
      expect(initial.effectiveBlurSigma, greaterThan(0.0));

      ThermalGovernor.instance.forceProfile(ThermalProfile.critical);
      final throttled = container.read(cyberPaletteProvider);
      expect(throttled.thermalForceFlatAcrylic, isTrue);
      expect(throttled.effectiveBlurSigma, equals(0.0));
    });

    testWidgets(
      'FluidMetrics caches responsive typography without repeated MediaQuery allocations',
      (tester) async {
        late double cachedFont;
        late double cachedWidth;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                final mq = MediaQuery.of(context);
                final metrics = FluidMetricsData.compute(
                  const Size(390, 844),
                  mq.textScaler,
                );
                return FluidMetrics(
                  data: metrics,
                  child: Builder(
                    builder: (innerCtx) {
                      cachedFont = innerCtx.fluidFont(14);
                      cachedWidth = innerCtx.screenWidth;
                      return const SizedBox.shrink();
                    },
                  ),
                );
              },
            ),
          ),
        );

        expect(cachedWidth, equals(390));
        expect(cachedFont, closeTo(14.0, 1.5));
      },
    );

    testWidgets(
      'ZeroGcVideoRenderer decodes zero-copy sublistView still frame & parallel dirty-rect tiles',
      (tester) async {
        final controller = StreamController<DecryptedVideoFrame>.broadcast();
        addTearDown(controller.close);

        late Uint8List basePng;
        late Uint8List tilePng1;
        late Uint8List tilePng2;
        await tester.runAsync(() async {
          basePng = await _encodeSolidPng(16, 12, const Color(0xFF0000FF));
          tilePng1 = await _encodeSolidPng(8, 6, const Color(0xFFFF0000));
          tilePng2 = await _encodeSolidPng(8, 6, const Color(0xFF00FF00));
        });

        // Wrap base PNG inside a padded backing array and slice via sublistView
        final padded = Uint8List(32 + basePng.length)
          ..setRange(16, 16 + basePng.length, basePng);
        final subView = Uint8List.sublistView(padded, 16, 16 + basePng.length);

        final decodedSeqs = <int>[];
        await tester.pumpWidget(
          MaterialApp(
            home: ZeroGcVideoRenderer(
              videoFrameStream: controller.stream,
              onFrameDecoded: (seq, _, _, _) => decodedSeqs.add(seq),
            ),
          ),
        );

        await tester.runAsync(() async {
          controller.add(
            DecryptedVideoFrame(
              seq: 7,
              outerFlags: ProtocolFlags.none,
              plaintext: subView,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 60));
        });
        await tester.pump();
        expect(decodedSeqs, contains(7));

        // Now send a Protocol v2 multi-tile dirty-rect envelope -> decoded via Future.wait
        final tileRec1 = Uint8List(kDirtyRectTileHeaderSize + tilePng1.length);
        ByteData.sublistView(tileRec1)
          ..setUint16(0, 0, Endian.big)
          ..setUint16(2, 0, Endian.big)
          ..setUint16(4, 8, Endian.big)
          ..setUint16(6, 6, Endian.big)
          ..setUint32(8, tilePng1.length, Endian.big);
        tileRec1.setRange(kDirtyRectTileHeaderSize, tileRec1.length, tilePng1);

        final tileRec2 = Uint8List(kDirtyRectTileHeaderSize + tilePng2.length);
        ByteData.sublistView(tileRec2)
          ..setUint16(0, 8, Endian.big)
          ..setUint16(2, 6, Endian.big)
          ..setUint16(4, 8, Endian.big)
          ..setUint16(6, 6, Endian.big)
          ..setUint32(8, tilePng2.length, Endian.big);
        tileRec2.setRange(kDirtyRectTileHeaderSize, tileRec2.length, tilePng2);

        const dirtyEnv = FrameEnvelope(
          codecId: FrameCodec.webp,
          frameFlags: FrameFlags.dirtyRects,
          width: 16,
          height: 12,
          captureTsUs: 456,
          rectCount: 2,
        );
        final dirtyBytes = Uint8List(
          kFrameEnvelopeHeaderSize + tileRec1.length + tileRec2.length,
        )
          ..setRange(0, kFrameEnvelopeHeaderSize, dirtyEnv.encodeHeader())
          ..setRange(
            kFrameEnvelopeHeaderSize,
            kFrameEnvelopeHeaderSize + tileRec1.length,
            tileRec1,
          )
          ..setRange(
            kFrameEnvelopeHeaderSize + tileRec1.length,
            kFrameEnvelopeHeaderSize + tileRec1.length + tileRec2.length,
            tileRec2,
          );
        final parsedDirty = parseFrameEnvelopePayload(dirtyBytes);
        expect(parsedDirty, isNotNull);
        expect(parsedDirty!.tiles?.length, equals(2));

        await tester.runAsync(() async {
          controller.add(
            DecryptedVideoFrame(
              seq: 8,
              outerFlags: ProtocolFlags.frameMeta,
              plaintext: dirtyBytes,
              parsed: parsedDirty,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 80));
        });
        await tester.pump();
        expect(decodedSeqs, contains(8));
      },
    );
  });
}
