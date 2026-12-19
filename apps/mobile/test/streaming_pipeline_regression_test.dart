import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_netcontroller/main.dart' show AINetControllerApp;
import 'package:ai_netcontroller/protocol/binary_protocol.dart';
import 'package:ai_netcontroller/security/crypto_engine.dart' as ce;
import 'package:ai_netcontroller/services/frame_decrypt_isolate.dart';
import 'package:ai_netcontroller/services/host_connection_client.dart';
import 'package:ai_netcontroller/services/zero_gc_video_pipeline.dart';
import 'package:ai_netcontroller/theme/fluid_theme.dart';
import 'package:ai_netcontroller/ui/viewport/stream_settings_popover.dart';
import 'package:ai_netcontroller/ui/viewport_stream_widget.dart';
import 'package:ai_netcontroller/ui/widgets/liquid_glass_surface.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _buildEncryptedPacket({
  required Uint8List key,
  required int seq,
  required Uint8List payload,
  int flags = ProtocolFlags.encrypted | ProtocolFlags.frameMeta,
}) {
  final nonce = Uint8List(ce.kNonceSize);
  ByteData.sublistView(nonce)
    ..setUint32(0, 0, Endian.big)
    ..setUint64(4, seq, Endian.big);
  final wirePayloadLen = ce.kNonceSize + payload.length + ce.kTagSize;
  final out = Uint8List(kHeaderSize + wirePayloadLen);
  writeHeader(
    out,
    opcode: BinaryOpcode.frame,
    payloadLength: wirePayloadLen,
    flags: flags,
    seq: seq,
  );
  out.setRange(kHeaderSize, kHeaderSize + ce.kNonceSize, nonce);
  ce.PureDartChaCha20Poly1305Backend().encryptInto(
    key,
    nonce,
    payload,
    out,
    kHeaderSize + ce.kNonceSize,
    aad: Uint8List.sublistView(out, 0, kHeaderSize),
  );
  return out;
}

class _RxMsg {
  final int opcode;
  final Uint8List payload;
  const _RxMsg(this.opcode, this.payload);
}

class _MockVideoHost {
  final HttpServer _server;
  final String psk;
  final List<WebSocket> _sockets = <WebSocket>[];
  final StreamController<_RxMsg> _rxCtrl = StreamController<_RxMsg>.broadcast();
  Uint8List? _activeTxKey;
  int _txSeq = 0;

  _MockVideoHost._(this._server, this.psk) {
    _server.listen((HttpRequest req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      _sockets.add(ws);
      _serve(ws);
    });
  }

  int get port => _server.port;
  Stream<_RxMsg> get received => _rxCtrl.stream;

  static Future<_MockVideoHost> start({String psk = 'reg_test_secret_99'}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _MockVideoHost._(server, psk);
  }

  void sendEncryptedFrame(Uint8List framePayload, {int flags = ProtocolFlags.encrypted | ProtocolFlags.frameMeta}) {
    final kTx = _activeTxKey;
    if (kTx == null || _sockets.isEmpty) return;
    _txSeq++;
    final pkt = _buildEncryptedPacket(
      key: kTx,
      seq: _txSeq,
      payload: framePayload,
      flags: flags,
    );
    for (final ws in _sockets) {
      if (ws.readyState == WebSocket.open) {
        ws.add(pkt);
      }
    }
  }

  void _serve(WebSocket ws) {
    final authNonce = Uint8List.fromList(List<int>.generate(16, (i) => i + 7));
    bool authed = false;
    bool vault = false;
    Uint8List? hostPriv;
    Uint8List? hostN2;
    Uint8List? kRx;
    Uint8List? kTx;

    void send(Uint8List data) {
      if (ws.readyState == WebSocket.open) ws.add(data);
    }

    Uint8List enc(int op, Uint8List plain, {int? seq}) {
      _txSeq++;
      final wireLen = ce.kNonceSize + plain.length + ce.kTagSize;
      final out = Uint8List(kHeaderSize + wireLen);
      writeHeader(out, opcode: op, payloadLength: wireLen, flags: ProtocolFlags.encrypted, seq: seq ?? _txSeq);
      ByteData.sublistView(out)
        ..setUint32(12, 0, Endian.big)
        ..setUint64(16, _txSeq, Endian.big);
      ce.ChaCha20Poly1305.encryptInto(
        kTx!,
        Uint8List.sublistView(out, 12, 24),
        plain,
        out,
        24,
        aad: Uint8List.sublistView(out, 0, kHeaderSize),
      );
      return out;
    }

    send(packPacket(BinaryOpcode.auth, authNonce, seq: 1));
    ws.listen((dynamic msg) {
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
          hostN2 = Uint8List.fromList(List<int>.generate(16, (i) => i + 50));
          final core59 = Uint8List.fromList([...ce.kMagicBytes, ...hostPub, ...hostN2!]);
          final mac = crypto_pkg.Hmac(crypto_pkg.sha256, utf8.encode(psk))
              .convert([...utf8.encode('CST_HOST_CHAL_M:'), ...cliChal, ...core59])
              .bytes;
          send(packPacket(BinaryOpcode.auth, Uint8List.fromList([...core59, ...mac]), flags: ProtocolFlags.compressed, seq: 3));
        } else if (pkt.payload.length == 80 && hostPriv != null) {
          final cliPub = Uint8List.sublistView(pkt.payload, 0, 32);
          final cliN1 = Uint8List.sublistView(pkt.payload, 32, 48);
          final shared = ce.X25519.scalarMult(hostPriv!, cliPub);
          final salt = Uint8List(32)
            ..setRange(0, 16, cliN1)
            ..setRange(16, 32, hostN2!);
          kRx = ce.hkdfExpandAndExtract(salt, shared, Uint8List.fromList(utf8.encode(ce.kCtxClientTx)), ce.kKeySize);
          kTx = ce.hkdfExpandAndExtract(salt, shared, Uint8List.fromList(utf8.encode(ce.kCtxHostTx)), ce.kKeySize);
          _activeTxKey = kTx;
          vault = true;
          send(packPacket(BinaryOpcode.auth, utf8.encode('OK_ECDH_VAULT'), seq: 4));
          send(enc(
            BinaryOpcode.displayEnum,
            Uint8List.fromList(utf8.encode(jsonEncode({
              'active': 1,
              'monitors': [
                {'index': 1, 'label': 'Main 4K', 'width': 3840, 'height': 2160, 'primary': true},
                {'index': 2, 'label': 'Side QHD', 'width': 2560, 'height': 1440, 'primary': false},
              ],
            }))),
          ));
        }
        return;
      }
      if ((pkt.flags & ProtocolFlags.encrypted) == 0 || pkt.payload.length < ce.kNonceSize + ce.kTagSize) {
        return;
      }
      final plain = ce.ChaCha20Poly1305.decrypt(
        kRx!,
        Uint8List.sublistView(pkt.payload, 0, ce.kNonceSize),
        Uint8List.sublistView(pkt.payload, ce.kNonceSize),
        aad: Uint8List.sublistView(raw, 0, kHeaderSize),
      );
      if (plain == null) return;
      if (!_rxCtrl.isClosed) _rxCtrl.add(_RxMsg(pkt.opcode, plain));
      if (pkt.opcode == BinaryOpcode.ping) {
        send(enc(BinaryOpcode.ping, Uint8List(0), seq: pkt.seq));
      }
    });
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
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Fused Protocol & HardwareH264Decoder Regression', () {
    tearDown(() {
      HardwareH264Decoder.debugAssumeAndroid = null;
      NativeAeadBridge.debugFusedDecryptOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.cst.autonomouslan/video_decoder'),
        null,
      );
    });

    test('parseFusedReply is zero-copy for still frames and decodes mediaBytes + needKeyframe + needInput', () {
      // 1. Video-only 20-byte extended header with needInput + needKeyframe + mediaBytes
      const meta = FusedDecodeMetadata(
        status: FusedDecodeStatus.needInput,
        codecId: FrameCodec.hevcAnnexB,
        frameFlags: FrameFlags.keyframe,
        rendered: false,
        needKeyframe: true,
        outerFlags: ProtocolFlags.encrypted | ProtocolFlags.frameMeta,
        width: 1920,
        height: 1080,
        textureId: 5,
        elapsedUs: 444,
        mediaBytes: 123456,
      );
      final encoded = meta.encode(includeMediaBytes: true);
      expect(encoded.length, equals(FusedDecodeMetadata.extendedByteSize));

      final parsed = NativeAeadBridge.parseFusedReply(ByteData.sublistView(encoded));
      expect(parsed.errorKind, isNull);
      expect(parsed.payload, isNull);
      expect(parsed.meta?.status, equals(FusedDecodeStatus.needInput));
      expect(parsed.meta?.needKeyframe, isTrue);
      expect(parsed.meta?.rendered, isFalse);
      expect(parsed.meta?.mediaBytes, equals(123456));

      // 2. Zero-copy sublistView for plaintextFrame
      final stillHdr = const FusedDecodeMetadata(
        status: FusedDecodeStatus.plaintextFrame,
        codecId: FrameCodec.jpeg,
        frameFlags: 0,
        rendered: false,
        outerFlags: ProtocolFlags.frameMeta,
        width: 640,
        height: 360,
        textureId: -1,
        elapsedUs: 55,
      ).encode();
      final combined = Uint8List(stillHdr.length + 8)
        ..setRange(0, stillHdr.length, stillHdr)
        ..setRange(stillHdr.length, stillHdr.length + 8, [0xAA, 0xBB, 0xCC, 0xDD, 1, 2, 3, 4]);
      final stillRes = NativeAeadBridge.parseFusedReply(ByteData.sublistView(combined));
      expect(stillRes.errorKind, isNull);
      expect(stillRes.payload, isNotNull);
      expect(stillRes.payload!.offsetInBytes, equals(FusedDecodeMetadata.byteSize));
      expect(stillRes.payload!.length, equals(8));
      // Verify zero-copy aliasing directly over combined's backing buffer
      combined[FusedDecodeMetadata.byteSize] = 0x99;
      expect(stillRes.payload![0], equals(0x99));
    });

    test('HardwareH264Decoder.setFrameRate and release invoke Kotlin channel in fused mode even with null textureId', () async {
      HardwareH264Decoder.debugAssumeAndroid = true;
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.cst.autonomouslan/video_decoder'),
        (call) async {
          calls.add(call);
          return true;
        },
      );

      final decoder = HardwareH264Decoder();
      final int initialId = decoder.decoderId;
      expect(decoder.textureId, isNull);
      decoder.markFusedActive();
      expect(decoder.isFusedActive, isTrue);

      await decoder.setFrameRate(90.0);
      await decoder.release();
      expect(decoder.isFusedActive, isFalse);

      expect(calls.map((c) => c.method).toList(), equals(['setFrameRate', 'releaseDecoder']));
      expect((calls[0].arguments as Map)['decoderId'], equals(initialId));
      expect((calls[0].arguments as Map)['fps'], equals(90.0));
      expect((calls[1].arguments as Map)['decoderId'], equals(initialId));
      expect(decoder.decoderId, greaterThan(initialId));

      // Second release is a no-op
      calls.clear();
      await decoder.release();
      expect(calls, isEmpty);
    });
  });

  group('FrameDecryptIsolate Keyframe-Aware Bounded FIFO', () {
    tearDown(() {
      NativeAeadBridge.debugFusedDecryptOverride = null;
    });

    test('preserves inter-frame packet ordering up to depth 4 and requests keyframe on overflow', () async {
      final key = Uint8List.fromList(List<int>.generate(32, (i) => i + 9));
      final deliveredSeqs = <int>[];
      final droppedSeqs = <int>[];
      int syncRequests = 0;

      final iso = FrameDecryptIsolate(
        recvKey: key,
        onFrameReady: (f) => deliveredSeqs.add(f.seq),
        onFrameDropped: droppedSeqs.add,
        onFrameSyncRequested: (_) => syncRequests++,
      );
      addTearDown(iso.dispose);
      await iso.ready;
      iso.forceNativeAeadForTest(enabled: true, fused: true);
      iso.setFusedDecoderId(42);
      expect(iso.isInterFrameQueueMode, isTrue);

      final inflightGate = Completer<void>();
      NativeAeadBridge.debugFusedDecryptOverride = (sid, decId, raw) async {
        if (!inflightGate.isCompleted) {
          await inflightGate.future;
        }
        return (
          meta: const FusedDecodeMetadata(
            status: FusedDecodeStatus.decodedOk,
            codecId: FrameCodec.hevcAnnexB,
            frameFlags: FrameFlags.keyframe,
            rendered: true,
            outerFlags: ProtocolFlags.encrypted | ProtocolFlags.frameMeta,
            width: 1920,
            height: 1080,
            textureId: 1,
            elapsedUs: 100,
            mediaBytes: 4096,
          ),
          payload: null,
          errorKind: null,
        );
      };

      Uint8List pkt(int seq) => _buildEncryptedPacket(key: key, seq: seq, payload: Uint8List(32));

      // seq 1 in-flight; seq 2,3,4,5 fill bounded FIFO (depth 4); seq 6 overflows & drops seq 2
      iso.enqueueEncryptedFrame(pkt(1), 1);
      iso.enqueueEncryptedFrame(pkt(2), 2);
      iso.enqueueEncryptedFrame(pkt(3), 3);
      iso.enqueueEncryptedFrame(pkt(4), 4);
      iso.enqueueEncryptedFrame(pkt(5), 5);
      expect(droppedSeqs, isEmpty);
      expect(syncRequests, equals(0));

      iso.enqueueEncryptedFrame(pkt(6), 6);
      expect(droppedSeqs, equals([2]));
      expect(syncRequests, equals(1));

      inflightGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(deliveredSeqs, equals([1, 3, 4, 5, 6]));
    });
  });

  group('ViewportStreamWidget Isolation, Pause-on-Exit & Stream Settings UI', () {
    testWidgets('suspends inline ACKs while fullscreen widget owns pooled client and sends stream_enabled=false on last exit', (tester) async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      late _MockVideoHost host;
      await tester.runAsync(() async {
        host = await _MockVideoHost.start();
      });

      final acks = <int>[];
      final streamEnabledValues = <bool>[];
      final rxSub = host.received.listen((m) {
        if (m.opcode == BinaryOpcode.frameAck && m.payload.length >= 4) {
          acks.add(ByteData.sublistView(m.payload).getUint32(0, Endian.big));
        } else if (m.opcode == BinaryOpcode.viewportResize) {
          final map = jsonDecode(utf8.decode(m.payload)) as Map<String, dynamic>;
          if (map.containsKey('stream_enabled')) {
            streamEnabledValues.add(map['stream_enabled'] == true);
          }
        }
      });

      addTearDown(() async {
        await rxSub.cancel();
        HostConnectionPool.instance.disposeAll();
        await host.close();
        HttpOverrides.global = prevOverrides;
      });

      // Retain an extra ref simulating HostSnapshotPreview keeping the pool alive
      final pooled = HostConnectionPool.instance.acquire(
        hostIp: '127.0.0.1',
        port: host.port,
        sharedSecret: host.psk,
      );
      pooled.retain();

      final showFullscreen = ValueNotifier<bool>(false);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: CyberTheme.themeData,
            home: Scaffold(
              body: ValueListenableBuilder<bool>(
                valueListenable: showFullscreen,
                builder: (_, fs, _) => Stack(
                  children: [
                    SizedBox(
                      width: 400,
                      height: 225,
                      child: ViewportStreamWidget(
                        key: const ValueKey('inline-vp'),
                        hostIp: '127.0.0.1',
                        hostName: 'Inline-Host',
                        wsPort: host.port,
                        sharedSecret: host.psk,
                      ),
                    ),
                    if (fs)
                      Positioned.fill(
                        child: ViewportStreamWidget(
                          key: const ValueKey('fullscreen-vp'),
                          hostIp: '127.0.0.1',
                          hostName: 'Fullscreen-Host',
                          wsPort: host.port,
                          isInline: false,
                          sharedSecret: host.psk,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );

        final deadline = DateTime.now().add(const Duration(seconds: 4));
        while (!pooled.isVaultEstablished && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
        }
      });
      expect(pooled.isVaultEstablished, isTrue);

      // Push fullscreen widget on top of inline widget sharing the same pooled client
      showFullscreen.value = true;
      await tester.pump();
      expect(pooled.hasActiveLiveStream, isTrue);

      // Unmount BOTH stream widgets while HostSnapshotPreview still retains the client
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      expect(pooled.hasActiveLiveStream, isFalse);
      expect(streamEnabledValues, contains(false));
      pooled.release();
    });

    testWidgets('StreamSettingsPopover disables blur over video and renders monitor PRIMARY badge + toggles', (tester) async {
      String selectedCodec = 'auto';
      bool miniStats = false;
      int? switchedMonitor;

      await tester.pumpWidget(
        MaterialApp(
          theme: CyberTheme.themeData,
          home: Scaffold(
            body: StreamSettingsPopover(
              qualityPreset: 'auto',
              targetFps: 60,
              preferredCodec: selectedCodec,
              activeCodecName: 'HEVC',
              hwHevcSupported: true,
              hwH264Supported: true,
              videoFit: BoxFit.contain,
              miniStatsPinned: miniStats,
              hostViewOnly: false,
              isRefreshingMonitors: false,
              monitors: const [
                {'index': 1, 'label': 'Main 4K', 'width': 3840, 'height': 2160, 'primary': true},
                {'index': 2, 'label': 'Side QHD', 'width': 2560, 'height': 1440, 'primary': false},
              ],
              activeMonitorIdx: 1,
              onQualityChanged: (_) {},
              onFpsChanged: (_) {},
              onCodecChanged: (c) => selectedCodec = c,
              onFitChanged: (_) {},
              onMiniStatsToggled: (v) => miniStats = v,
              onSelectMonitor: (idx) => switchedMonitor = idx,
              onRefreshMonitors: () {},
              onShowAudio: () {},
              onOpenDiagnostics: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      final surface = tester.widget<LiquidGlassSurface>(
        find.byKey(const ValueKey('viewport-stream-settings-popover')),
      );
      expect(surface.enableBlur, isFalse);
      expect(find.text('Main 4K'), findsOneWidget);
      expect(find.text('PRIMARY'), findsOneWidget);
      expect(find.text('Side QHD'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('stream-codec-jpeg')));
      expect(selectedCodec, equals('jpeg'));

      await tester.tap(find.byKey(const ValueKey('stream-toggle-mini-stats')));
      expect(miniStats, isTrue);

      await tester.tap(find.byKey(const ValueKey('stream-monitor-card-2')));
      expect(switchedMonitor, equals(2));
    });

    test('HardwareH264Decoder.release rotates decoderId BEFORE calling native releaseDecoder', () async {
      final calls = <MethodCall>[];
      const channel = MethodChannel('com.cst.autonomouslan/video_decoder');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
        calls.add(call);
        if (call.method == 'releaseDecoder') return true;
        if (call.method == 'createDecoder') return 77;
        return null;
      });
      final prevAndroid = HardwareH264Decoder.debugAssumeAndroid;
      HardwareH264Decoder.debugAssumeAndroid = true;
      addTearDown(() {
        HardwareH264Decoder.debugAssumeAndroid = prevAndroid;
        messenger.setMockMethodCallHandler(channel, null);
      });

      final decoder = HardwareH264Decoder();
      final int firstId = decoder.decoderId;
      decoder.markFusedActive(active: true);
      await decoder.release();
      final int rotatedId = decoder.decoderId;

      expect(rotatedId, greaterThan(firstId));
      final relCall = calls.singleWhere((c) => c.method == 'releaseDecoder');
      expect((relCall.arguments as Map)['decoderId'], equals(firstId));
      decoder.dispose();
    });

    test('H264FeedResult.fromPlatformResponse parses needInput and needKeyframe flags', () {
      final res1 = H264FeedResult.fromPlatformResponse(<String, dynamic>{
        'ok': false,
        'rendered': false,
        'needInput': true,
        'needKeyframe': true,
      });
      expect(res1.ok, isFalse);
      expect(res1.rendered, isFalse);
      expect(res1.needInput, isTrue);
      expect(res1.needKeyframe, isTrue);

      final res2 = H264FeedResult.fromPlatformResponse(true);
      expect(res2.ok, isTrue);
      expect(res2.rendered, isTrue);
      expect(res2.needInput, isFalse);
      expect(res2.needKeyframe, isFalse);
    });

    testWidgets('Crisp preset keeps chroma=auto/balanced when HW video is enabled and sends codec_preference', (tester) async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final resizePayloads = <Map<String, dynamic>>[];
      late _MockVideoHost host;
      late StreamSubscription<_RxMsg> rxSub;
      await tester.runAsync(() async {
        host = await _MockVideoHost.start();
        rxSub = host.received.listen((msg) {
          if (msg.opcode == BinaryOpcode.viewportResize) {
            try {
              final decoded = jsonDecode(utf8.decode(msg.payload));
              if (decoded is Map<String, dynamic>) {
                resizePayloads.add(decoded);
              }
            } catch (_) {}
          }
        });
      });

      const decChannel = MethodChannel('com.cst.autonomouslan/video_decoder');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(decChannel, (call) async {
        if (call.method == 'isSupported') return true;
        if (call.method == 'isHevcSupported') return true;
        if (call.method == 'releaseDecoder' || call.method == 'setFrameRate') return true;
        return null;
      });
      final prevAndroid = HardwareH264Decoder.debugAssumeAndroid;
      HardwareH264Decoder.resetCachesForTesting();
      HardwareH264Decoder.debugAssumeAndroid = true;

      addTearDown(() async {
        await rxSub.cancel();
        HardwareH264Decoder.debugAssumeAndroid = prevAndroid;
        HardwareH264Decoder.resetCachesForTesting();
        messenger.setMockMethodCallHandler(decChannel, null);
        HostConnectionPool.instance.disposeAll();
        await host.close();
        HttpOverrides.global = prevOverrides;
      });

      await tester.runAsync(() async {
        final c = HostConnectionPool.instance.acquire(
          hostIp: '127.0.0.1',
          port: host.port,
          sharedSecret: host.psk,
          useTls: false,
        );
        await c.ensureConnected(timeout: const Duration(seconds: 5));
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: CyberTheme.themeData,
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 450,
              child: ViewportStreamWidget(
                hostName: 'PC',
                hostIp: '127.0.0.1',
                wsPort: host.port,
                sharedSecret: host.psk,
                qualityPreset: 'crisp',
              ),
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pump();

      final hwResizes = resizePayloads.where((m) {
        final codecs = (m['codecs'] as List?)?.cast<String>() ?? const [];
        return codecs.contains('h264') || codecs.contains('hevc');
      }).toList();
      expect(hwResizes, isNotEmpty);
      final lastHw = hwResizes.last;
      expect(lastHw['codec_preference'], equals('auto'));
      expect(lastHw['chroma'], equals('auto'));
      expect(lastHw['quality_mode'], equals('balanced'));
      expect((lastHw['codecs'] as List).contains('webp'), isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('onFirstFrameRendered platform push mounts Texture and clears loading overlay', (tester) async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      late _MockVideoHost host;
      await tester.runAsync(() async {
        host = await _MockVideoHost.start();
      });

      const decChannel = MethodChannel('com.cst.autonomouslan/video_decoder');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(decChannel, (call) async {
        if (call.method == 'isSupported') return true;
        if (call.method == 'isHevcSupported') return false;
        if (call.method == 'createDecoder') return 42;
        if (call.method == 'setFrameRate' || call.method == 'releaseDecoder') return true;
        return null;
      });
      final prevAndroid = HardwareH264Decoder.debugAssumeAndroid;
      HardwareH264Decoder.resetCachesForTesting();
      HardwareH264Decoder.debugAssumeAndroid = true;

      addTearDown(() async {
        HardwareH264Decoder.debugAssumeAndroid = prevAndroid;
        HardwareH264Decoder.resetCachesForTesting();
        messenger.setMockMethodCallHandler(decChannel, null);
        HostConnectionPool.instance.disposeAll();
        await host.close();
        HttpOverrides.global = prevOverrides;
      });

      await tester.runAsync(() async {
        final c = HostConnectionPool.instance.acquire(
          hostIp: '127.0.0.1',
          port: host.port,
          sharedSecret: host.psk,
          useTls: false,
        );
        await c.ensureConnected(timeout: const Duration(seconds: 5));
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: CyberTheme.themeData,
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 450,
              child: ViewportStreamWidget(
                hostName: 'PC',
                hostIp: '127.0.0.1',
                wsPort: host.port,
                sharedSecret: host.psk,
              ),
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();

      final client = HostConnectionPool.instance.acquire(
        hostIp: '127.0.0.1',
        port: host.port,
        sharedSecret: host.psk,
        useTls: false,
      );
      final int? decoderId = client.activeFusedDecoderId;
      expect(decoderId, isNotNull);

      final pushBytes = const StandardMethodCodec().encodeMethodCall(
        MethodCall('onFirstFrameRendered', <String, Object>{
          'decoderId': decoderId!,
          'textureId': 42,
          'width': 1280,
          'height': 720,
        }),
      );
      await messenger.handlePlatformMessage(
        'com.cst.autonomouslan/video_decoder',
        pushBytes,
        (_) {},
      );
      await tester.pump();

      expect(find.byType(Texture), findsOneWidget);
      final tex = tester.widget<Texture>(find.byType(Texture));
      expect(tex.textureId, equals(42));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    test('fullscreen owner is never preempted by inline claimLiveStreamOwner', () {
      final client = HostConnectionClient(
        hostIp: '127.0.0.1',
        port: 8775,
        sharedSecret: 'secret',
      );
      addTearDown(client.dispose);

      final fsOwner = Object();
      final inlineOwner = Object();
      client.claimLiveStreamOwner(fsOwner, isFullscreen: true);
      expect(client.isActiveLiveStreamOwner(fsOwner), isTrue);
      expect(client.isActiveLiveStreamOwner(inlineOwner), isFalse);

      // Background inline widget attempts to claim ownership while fullscreen is active.
      client.claimLiveStreamOwner(inlineOwner, isFullscreen: false);
      expect(client.isActiveLiveStreamOwner(fsOwner), isTrue);
      expect(client.isActiveLiveStreamOwner(inlineOwner), isFalse);

      // Releasing fullscreen restores inline owner.
      client.releaseLiveStreamOwner(fsOwner);
      expect(client.isActiveLiveStreamOwner(inlineOwner), isTrue);
    });

    testWidgets('cached frame hydration does not flash stall banner after 2s ticks', (tester) async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      late _MockVideoHost host;
      await tester.runAsync(() async {
        host = await _MockVideoHost.start();
      });

      addTearDown(() async {
        HostConnectionPool.instance.disposeAll();
        await host.close();
        HttpOverrides.global = prevOverrides;
      });

      await tester.runAsync(() async {
        final c = HostConnectionPool.instance.acquire(
          hostIp: '127.0.0.1',
          port: host.port,
          sharedSecret: host.psk,
          useTls: false,
        );
        await c.ensureConnected(timeout: const Duration(seconds: 5));
        // Seed a minimal valid cached JPEG frame directly onto the host.
        final Uint8List tinyJpeg = Uint8List.fromList(<int>[
          0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00,
          0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9,
        ]);
        host.sendEncryptedFrame(tinyJpeg, flags: ProtocolFlags.encrypted);
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (c.lastFrame == null && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: CyberTheme.themeData,
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 450,
              child: ViewportStreamWidget(
                hostName: 'PC',
                hostIp: '127.0.0.1',
                wsPort: host.port,
                sharedSecret: host.psk,
                isInline: false,
              ),
            ),
          ),
        ),
      );

      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('Re-syncing stalled stream'), findsNothing);
      final Size clipSize = tester.getSize(
        find
            .descendant(
              of: find.byType(ViewportStreamWidget),
              matching: find.byType(ClipRRect),
            )
            .first,
      );
      expect(clipSize.width, greaterThan(400));
      expect(clipSize.height, greaterThan(200));
      expect(
        find.byKey(const ValueKey('viewport-open-diagnostics-btn')),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('AINetControllerApp handles Android deep-link route without route error', (tester) async {
      final caughtErrors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = caughtErrors.add;
      addTearDown(() => FlutterError.onError = prevOnError);

      await tester.pumpWidget(const ProviderScope(child: AINetControllerApp()));
      await tester.pump();

      final navState = tester.state<NavigatorState>(find.byType(Navigator).first);
      navState.pushNamed('/?host=10.0.2.2&port=8775&pin=240262&name=TEST');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        caughtErrors.where((e) => e.exceptionAsString().contains('Could not find a generator for route')),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}
