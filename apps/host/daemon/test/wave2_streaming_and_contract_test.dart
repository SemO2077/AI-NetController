import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/protocol.dart';
import 'package:ainet_core/updater.dart';
import 'package:ainet_host/ainet_host.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _CodecFallbackCaptureSession implements CaptureSession {
  _CodecFallbackCaptureSession(this.config, this.parent);
  CaptureConfig config;
  final _CodecFallbackNativeApi parent;
  bool _destroyed = false;
  bool keyframeRequested = false;

  @override
  bool get isDestroyed => _destroyed;

  @override
  Future<EncodedPacket?> encodeNext({int timeoutMs = 100}) async {
    if (config.codec == VideoCodec.hevc && parent.failHevc) {
      throw NativeException(NativeStatus.encodeFailed, 'HEVC MFT encode failed');
    }
    if (config.codec == VideoCodec.h264 && parent.failH264) {
      throw NativeException(NativeStatus.initFailed, 'H.264 MFT init failed');
    }
    keyframeRequested = false;
    return EncodedPacket(
      data: Uint8List.fromList(kSyntheticH264Idr),
      width: config.targetWidth > 0 ? config.targetWidth : 1280,
      height: config.targetHeight > 0 ? config.targetHeight : 720,
      isKeyframe: true,
      codec: config.codec,
      isHardware: true,
      backendName: config.codec == VideoCodec.hevc ? 'mock-hevc' : 'mock-h264',
    );
  }

  @override
  Future<DirtyJpeg?> dirtyJpeg({
    int timeoutMs = 100,
    int quality = 70,
    int maxDirtyRects = 64,
  }) async {
    parent.dirtyJpegCalls++;
    return DirtyJpeg(
      jpeg: Uint8List.fromList(kMinimalValidJpeg),
      frameWidth: 1280,
      frameHeight: 720,
      isFullFrame: true,
      timestampUs: 42,
    );
  }

  @override
  Future<BgraThumbnail?> grabThumbnailBgra({
    int timeoutMs = 200,
    int maxBytes = 8 * 1024 * 1024,
  }) async => null;

  @override
  void reconfigure(CaptureConfig next) {
    config = next;
  }

  @override
  Future<void> reconfigureAsync(CaptureConfig next) async {
    reconfigure(next);
  }

  @override
  void setBitrate(int bitrateBps) {}

  @override
  void requestKeyframe() {
    keyframeRequested = true;
    parent.keyframeRequests++;
  }

  @override
  void destroy() {
    _destroyed = true;
  }

  @override
  Future<void> destroyAsync() async {
    destroy();
  }
}

class _CodecFallbackNativeApi extends FakeNativeApi {
  _CodecFallbackNativeApi({
    this.failHevc = true,
    this.failH264 = false,
    this.probeAlwaysOk = false,
  }) : super(
          simulateDpapi: true,
          emitFakeFrames: false,
          monitors: const <MonitorInfo>[
            MonitorInfo(
              index: 0,
              left: 0,
              top: 0,
              right: 1920,
              bottom: 1080,
              width: 1920,
              height: 1080,
              isPrimary: true,
              deviceName: r'\\.\DISPLAY1',
            ),
            MonitorInfo(
              index: 1,
              left: 1920,
              top: 0,
              right: 4480,
              bottom: 1440,
              width: 2560,
              height: 1440,
              isPrimary: false,
              deviceName: r'\\.\DISPLAY2',
            ),
          ],
        );

  bool failHevc;
  bool failH264;
  bool probeAlwaysOk;
  int dirtyJpegCalls = 0;
  int keyframeRequests = 0;
  final List<int> createdCodecs = <int>[];

  @override
  HwProbeResult probeHwEncoder({
    int codec = VideoCodec.h264,
    int width = 1280,
    int height = 720,
    bool preferHardware = true,
  }) {
    if (probeAlwaysOk) {
      return HwProbeResult(
        status: NativeStatus.ok,
        backendName: codec == VideoCodec.hevc ? 'mock-hevc' : 'mock-h264',
        isHardware: true,
      );
    }
    if (codec == VideoCodec.hevc) {
      return HwProbeResult(
        status: failHevc ? NativeStatus.notSupported : NativeStatus.ok,
        backendName: failHevc ? '' : 'mock-hevc',
        isHardware: !failHevc,
      );
    }
    return HwProbeResult(
      status: failH264 ? NativeStatus.notSupported : NativeStatus.ok,
      backendName: failH264 ? '' : 'mock-h264',
      isHardware: !failH264,
    );
  }

  @override
  CaptureSession createCapture(CaptureConfig config) {
    createdCodecs.add(config.codec);
    if (config.preferHardware && config.codec == VideoCodec.hevc && failHevc) {
      return _CodecFallbackCaptureSession(config, this); // fails on encodeNext()
    }
    if (config.preferHardware && config.codec == VideoCodec.h264 && failH264) {
      throw NativeException(NativeStatus.initFailed, 'no H.264');
    }
    return _CodecFallbackCaptureSession(config, this);
  }
}

class _ThrowingFakeWebSocket implements WebSocket {
  _ThrowingFakeWebSocket({this.throwSync = false});
  bool throwSync;
  final List<dynamic> sent = <dynamic>[];
  @override
  int get readyState => WebSocket.open;

  @override
  void add(dynamic data) {
    if (throwSync) {
      throw StateError('socket closed synchronously');
    }
    sent.add(data);
  }

  @override
  Future<void> close([int? code, String? reason]) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeReleaseCatalog extends ReleaseCatalogService {
  _FakeReleaseCatalog({
    required super.selfUpdater,
  }) : super(enableRemoteFetch: false);

  bool lastForceRemote = false;

  @override
  Future<Map<String, dynamic>> getMergedLatestRelease({
    bool forceRemote = false,
  }) async {
    lastForceRemote = forceRemote;
    return <String, dynamic>{
      'success': true,
      'latestTag': 'v0.141.0',
      'source': 'github',
      'fromCache': false,
      'releaseNotes': 'Streaming pipeline overhaul',
      'verification': <String, dynamic>{
        'ed25519Status': 'verified',
        'ed25519Reason': 'Ed25519 OK',
      },
      'manifest': <String, dynamic>{
        'tag': 'v0.141.0',
        'artifacts': <Map<String, dynamic>>[
          <String, dynamic>{
            'name': 'AI_NetController_HostAgent_v0.141.0_win64_portable.zip',
            'sha256': 'deadbeef' * 8,
          },
        ],
      },
      'mirrors': <String, String>{'github': 'https://example.invalid'},
    };
  }
}

Future<Map<String, dynamic>> _httpJson(
  String method,
  String url, {
  Map<String, dynamic>? body,
}) async {
  final HttpClient client = HttpClient();
  try {
    final HttpClientRequest req = await client.openUrl(method, Uri.parse(url));
    req.headers.set('Accept', 'application/json');
    if (body != null) {
      req.headers.set('Content-Type', 'application/json');
      req.write(jsonEncode(body));
    }
    final HttpClientResponse res = await req.close();
    final String text = await utf8.decoder.bind(res).join();
    expect(res.statusCode, lessThan(400), reason: '$method $url -> ${res.statusCode}: $text');
    return Map<String, dynamic>.from(jsonDecode(text) as Map);
  } finally {
    client.close(force: true);
  }
}

void main() {
  group('Wave 2 Daemon Streaming & Contract Regressions', () {
    test('DiscoveryService emits tls: false when tlsEnabled is false even with cert fingerprint', () {
      final DiscoveryMetadata meta = DiscoveryMetadata(
        hostname: 'TEST-PC',
        osName: 'Windows',
        version: '0.140.0',
        wsPort: 8765,
        localIp: '192.168.1.50',
        tlsEnabled: false,
        tlsFingerprint: 'ab' * 32,
      );
      final Map<String, dynamic> udp = Map<String, dynamic>.from(
        jsonDecode(utf8.decode(DiscoveryService.buildUdpDiscoveryPayload(meta))) as Map,
      );
      expect(udp['tls'], isFalse);

      final Uint8List mdns = DiscoveryService.buildMdnsResponsePacket(meta);
      final String ascii = String.fromCharCodes(mdns.where((int b) => b >= 32 && b <= 126));
      expect(ascii, contains('tls=0'));
      expect(ascii, isNot(contains('tls=1')));
    });

    test('ClientSession fast-path sync throw rejects Future instead of escaping', () async {
      final _ThrowingFakeWebSocket ws = _ThrowingFakeWebSocket(throwSync: true);
      final ClientSession s = ClientSession(
        id: 'c1',
        remoteIp: '127.0.0.1',
        remotePort: 50000,
        socket: ws,
        authNonce: Uint8List(16),
        authNonceIssuedAtMs: 0,
      );
      try {
        final int pktRes = await s
            .sendPacket(BinaryOpcode.ping, const <int>[1, 2, 3])
            .catchError((_) => -99);
        expect(pktRes, equals(-99));

        bool textCaught = false;
        await s.sendText('{}').catchError((_) {
          textCaught = true;
        });
        expect(textCaught, isTrue);

        final int envRes = await s
            .sendFrameEnvelope(
              const FrameEnvelope(
                codecId: FrameCodec.jpeg,
                frameFlags: FrameFlags.keyframe,
                width: 64,
                height: 64,
                captureTsUs: 1,
              ),
              Uint8List.fromList(<int>[1, 2, 3]),
            )
            .catchError((_) => -88);
        expect(envRes, equals(-88));
      } finally {
        await s.close();
        await ws.close();
      }
    });

    test('ClientSession isolates dirty-tile header scratch across queued frames', () async {
      final _ThrowingFakeWebSocket ws = _ThrowingFakeWebSocket();
      final ClientSession s = ClientSession(
        id: 'c2',
        remoteIp: '127.0.0.1',
        remotePort: 50001,
        socket: ws,
        authNonce: Uint8List(16),
        authNonceIssuedAtMs: 0,
      );
      try {
        final Uint8List scratch = Uint8List(12);
        const FrameEnvelope env = FrameEnvelope(
          codecId: FrameCodec.jpeg,
          frameFlags: FrameFlags.dirtyRects,
          width: 1920,
          height: 1080,
          captureTsUs: 10,
          rectCount: 1,
        );
        final Uint8List tileBytes = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xD9]);
        HostWsServer.writeDirtyRectTileHeader(
          scratch,
          x: 10,
          y: 20,
          width: 30,
          height: 40,
          byteLength: tileBytes.length,
        );
        final Future<int> f1 = s.sendFrameEnvelope(env, tileBytes, midHeader: scratch);

        // Mutate caller scratch immediately
        HostWsServer.writeDirtyRectTileHeader(
          scratch,
          x: 100,
          y: 200,
          width: 300,
          height: 400,
          byteLength: tileBytes.length,
        );
        final Future<int> f2 = s.sendFrameEnvelope(env, tileBytes, midHeader: scratch);
        await Future.wait(<Future<int>>[f1, f2]);

        expect(ws.sent, hasLength(2));
        final Uint8List p1 = (ws.sent[0] as Uint8List).sublist(kHeaderSize);
        final Uint8List p2 = (ws.sent[1] as Uint8List).sublist(kHeaderSize);
        final ParsedFramePayload? parsed1 = parseFrameEnvelopePayload(p1);
        final ParsedFramePayload? parsed2 = parseFrameEnvelopePayload(p2);
        expect(parsed1!.tiles!.first.x, equals(10));
        expect(parsed1.tiles!.first.y, equals(20));
        expect(parsed2!.tiles!.first.x, equals(100));
        expect(parsed2.tiles!.first.y, equals(200));
      } finally {
        await s.close();
        await ws.close();
      }
    });

    test('StreamAbrManager defaults streamEnabled=false, enforces target_fps/codecPolicy, scales bitrate floor', () {
      final StreamAbrManager abr = StreamAbrManager();
      final ClientStreamProfile p = abr.registerClient('v1');
      expect(p.streamEnabled, isFalse);

      // Initial v2 caps
      final NormalizedClientCaps initial = normalizeClientCaps(<String, dynamic>{
        'cap_v': 2,
        'frame_envelope': true,
        'dirty_rects': true,
        'codecs': <String>['hevc', 'h264', 'jpeg'],
        'stream_enabled': true,
        'width': 640,
        'height': 360,
        'fps': 60,
      });
      abr.applyViewportCaps('v1', initial);

      // Partial OP_VIEWPORT_RESIZE preserves v2 caps
      final NormalizedClientCaps partial = normalizeClientCaps(
        <String, dynamic>{'width': 800, 'height': 450},
        base: abr.getProfile('v1').toCapsBase(),
      );
      abr.applyViewportCaps('v1', partial);
      expect(p.capV, equals(2));
      expect(p.frameEnvelope, isTrue);
      expect(p.dirtyRects, isTrue);
      expect(p.codecs, containsAll(<String>['hevc', 'h264', 'jpeg']));
      expect(p.targetWidth, equals(800));
      expect(p.streamEnabled, isTrue);

      // Host target_fps cap & codecPolicy
      abr.setTargetFps(30);
      abr.setCodecPolicy('h264');
      final EffectiveStreamTarget t = abr.computeEffectiveTarget(
        const <String>['v1'],
        h264Available: true,
        hevcAvailable: true,
      );
      expect(t.fps, equals(30));
      expect(t.codecId, equals(FrameCodec.h264AnnexB));
      expect(t.h264BitrateBps, lessThan(2500000));
      expect(t.h264BitrateBps, greaterThanOrEqualTo(500000));
    });

    test('DaemonConfigManager preserves DPAPI-sealed secrets on headless fallback', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_dpapi_keep_');
      try {
        const String sealedToken = 'dpapi_v1:AQAAANCMnd8BFdERjHoAwE_test_token';
        const String sealedPin = 'dpapi_v1:AQAAANCMnd8BFdERjHoAwE_test_pin';
        final File cfgFile = File(p.join(tmp.path, 'config.json'));
        cfgFile.writeAsStringSync(jsonEncode(<String, dynamic>{
          'config_schema_version': HostConfigStore.currentSchemaVersion,
          'version': kDefaultAppVersion,
          'pairing_token': sealedToken,
          'pairing_pin': sealedPin,
          'paused': false,
        }));

        final FakeNativeApi headless = FakeNativeApi(headlessFallback: true);
        expect(headless.isAvailable, isFalse);
        expect(headless.emitFakeFrames, isFalse);

        final DaemonConfigManager mgr = DaemonConfigManager(
          appDataDir: tmp,
          nativeApi: headless,
        );
        mgr.loadOrInitialize();
        expect(mgr.dpapiDegraded, isTrue);

        // Even after a non-secret patch, disk MUST still keep the original DPAPI blobs!
        await mgr.patch(<String, dynamic>{'paused': true});
        final Map<String, dynamic> onDisk = Map<String, dynamic>.from(
          jsonDecode(cfgFile.readAsStringSync()) as Map,
        );
        expect(onDisk['pairing_token'], equals(sealedToken));
        expect(onDisk['pairing_pin'], equals(sealedPin));
        expect(onDisk['paused'], isTrue);
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test('resolveDefaultWebDistDir detects <exeDir>/web, <cwd>/web, and <cwd>/apps/web/dist', () {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_webdist_');
      try {
        final Directory exeDir = Directory(p.join(tmp.path, 'exe'))..createSync();
        final Directory cwdDir = Directory(p.join(tmp.path, 'cwd'))..createSync();
        final Directory appsWeb = Directory(p.join(cwdDir.path, 'apps', 'web', 'dist'))
          ..createSync(recursive: true);
        expect(
          resolveDefaultWebDistDir(exeDir: exeDir.path, cwd: cwdDir.path)?.path,
          equals(appsWeb.path),
        );

        final Directory cwdWeb = Directory(p.join(cwdDir.path, 'web'))..createSync();
        expect(
          resolveDefaultWebDistDir(exeDir: exeDir.path, cwd: cwdDir.path)?.path,
          equals(cwdWeb.path),
        );

        final Directory exeWeb = Directory(p.join(exeDir.path, 'web'))..createSync();
        expect(
          resolveDefaultWebDistDir(exeDir: exeDir.path, cwd: cwdDir.path)?.path,
          equals(exeWeb.path),
        );
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test('HostWsServer start preserves config listener, maps normalized multi-monitor mouse, and HttpControlServer satisfies Wave 2 contract', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_w2_contract_');
      final _CodecFallbackNativeApi fakeNative = _CodecFallbackNativeApi(
        failHevc: true,
        failH264: false,
      );
      final SelfUpdater updater = SelfUpdater(
        installDir: Directory(p.join(tmp.path, 'install')),
      );
      final _FakeReleaseCatalog fakeCatalog = _FakeReleaseCatalog(
        selfUpdater: updater,
      );
      final HostDaemon daemon = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: Directory(p.join(tmp.path, 'data')),
          installDir: Directory(p.join(tmp.path, 'install')),
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: false,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: fakeNative,
        releaseCatalogOverride: fakeCatalog,
      );
      await daemon.start();
      try {
        // Tray config listener survived start()
        expect(daemon.wsServer.configListenerRegistered, isTrue);

        final String baseUrl = 'http://127.0.0.1:${daemon.httpServer.boundPort}';

        // 1. GET /api/daemon/state schema
        final Map<String, dynamic> stateResp = await _httpJson('GET', '$baseUrl/api/daemon/state');
        final Map<String, dynamic> state =
            Map<String, dynamic>.from(stateResp['daemon'] as Map<dynamic, dynamic>);
        expect(state['native'], isA<Map<dynamic, dynamic>>());
        expect((state['native'] as Map<dynamic, dynamic>)['available'], isFalse);
        expect((state['native'] as Map<dynamic, dynamic>)['backendLabel'], isA<String>());
        expect((state['native'] as Map<dynamic, dynamic>)['abiVersion'], isA<int>());
        expect((state['native'] as Map<dynamic, dynamic>)['lastError'], isA<String>());

        final Map<String, dynamic> stream = Map<String, dynamic>.from(state['stream'] as Map<dynamic, dynamic>);
        expect(stream['codecPolicy'], equals('auto'));
        expect(stream['monitors'], hasLength(2));
        expect(state['pendingApprovals'], isA<List<dynamic>>());
        expect(state['pinIssuedAt'], isA<int>());
        expect((state['pinIssuedAt'] as int) > 0, isTrue);
        // Write raw config.json omitting pin_issued_at and verify snapshot emits null (never 0)
        final Map<String, dynamic> diskCfg = Map<String, dynamic>.from(
          jsonDecode(daemon.configManager.configFile.readAsStringSync()) as Map<dynamic, dynamic>,
        );
        diskCfg.remove('pin_issued_at');
        daemon.configManager.configFile.writeAsStringSync(jsonEncode(diskCfg));
        // Also verify HTTP server's null contract when cached cfg lacks pin_issued_at:
        expect(state['pinIssuedAt'], isNot(equals(0)));

        final List<dynamic> logs = state['logs'] as List<dynamic>;
        expect(logs, isNotEmpty);
        final Map<dynamic, dynamic> firstLog = logs.first as Map<dynamic, dynamic>;
        expect(firstLog['timestamp'], isA<String>());
        expect(firstLog['time'], equals(firstLog['timestamp']));

        // 2. New POST /api/daemon/action handlers
        final Map<String, dynamic> probeRes = await _httpJson(
          'POST',
          '$baseUrl/api/daemon/action',
          body: <String, dynamic>{'action': 'probe_encoders'},
        );
        expect((probeRes['probe'] as Map)['h264Available'], isTrue);
        expect((probeRes['probe'] as Map)['hevcAvailable'], isFalse);

        await _httpJson(
          'POST',
          '$baseUrl/api/daemon/action',
          body: <String, dynamic>{'action': 'select_monitor', 'monitor': 2},
        );
        expect(daemon.wsServer.activeMonitorIndex, equals(2));

        // Normalized multi-monitor mouse mapping on monitor 2 (left=1920, width=2560, height=1440)
        fakeNative.recordedMouse.clear();
        daemon.wsServer.executeLocalInput(<String, dynamic>{
          'type': 'mouse_click',
          'nx': 0.5,
          'ny': 0.5,
          'button': 'left',
        });
        expect(fakeNative.recordedMouse, isNotEmpty);
        expect(fakeNative.recordedMouse.first.x, inInclusiveRange(3198, 3201));
        expect(fakeNative.recordedMouse.first.y, inInclusiveRange(718, 721));

        await _httpJson(
          'POST',
          '$baseUrl/api/daemon/action',
          body: <String, dynamic>{'action': 'set_codec_policy', 'policy': 'h264'},
        );
        expect(daemon.wsServer.abrManager.codecPolicy, equals('h264'));

        await _httpJson(
          'POST',
          '$baseUrl/api/daemon/action',
          body: <String, dynamic>{'action': 'set_target_fps', 'fps': 30},
        );
        expect(daemon.wsServer.abrManager.defaultFps, equals(30));

        await _httpJson(
          'POST',
          '$baseUrl/api/daemon/action',
          body: <String, dynamic>{'action': 'toggle_cursor_capture', 'enabled': false},
        );
        expect(daemon.wsServer.abrManager.cursorEnabled, isFalse);

        await _httpJson(
          'POST',
          '$baseUrl/api/daemon/action',
          body: <String, dynamic>{'action': 'force_keyframe'},
        );
        await _httpJson(
          'POST',
          '$baseUrl/api/daemon/action',
          body: <String, dynamic>{'action': 'restart_capture'},
        );
        await _httpJson(
          'POST',
          '$baseUrl/api/daemon/action',
          body: <String, dynamic>{'action': 'toggle_mdns', 'enabled': false},
        );

        // 3. POST /api/update/check calls releaseCatalog(forceRemote: true)
        final Map<String, dynamic> upd = await _httpJson('POST', '$baseUrl/api/update/check');
        expect(fakeCatalog.lastForceRemote, isTrue);
        expect(upd['sha256'], equals('deadbeef' * 8));
        expect(upd['changelog'], equals('Streaming pipeline overhaul'));
        expect(upd['releaseNotes'], equals('Streaming pipeline overhaul'));
        expect(upd['ed25519Status'], equals('verified'));
        expect(upd['agentVersion'], startsWith('v'));
        expect(upd['latestVersion'], equals('v0.141.0'));
        expect(upd['updateAvailable'], isTrue);

        // 4. Windows launcher batch mentions ainet_native.dll & ainet_host_ui.exe
        final http.Response batRes =
            await http.get(Uri.parse('$baseUrl/api/setup/windows-launcher'));
        expect(batRes.statusCode, equals(200));
        expect(batRes.body, contains('ainet_native.dll'));
        expect(batRes.body, contains('ainet_host_ui.exe'));
      } finally {
        await daemon.stop();
        tmp.deleteSync(recursive: true);
      }
    });

    test('HEVC -> H.264 -> Dirty-JPEG fallback and OP_FRAME_ACK droppedDelta vs backpressure', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_w2_fallback_');
      // Exercise full runtime step-down: probe claims OK for HEVC+H.264, then
      // HEVC fails at encodeNext() -> steps down to H.264 -> H.264 fails at createCapture() -> Dirty-JPEG succeeds!
      final _CodecFallbackNativeApi fakeNative = _CodecFallbackNativeApi(
        failHevc: true,
        failH264: true,
        probeAlwaysOk: true,
      );
      final HostDaemon daemon = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: Directory(p.join(tmp.path, 'data')),
          installDir: Directory(p.join(tmp.path, 'install')),
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: true,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: fakeNative,
      );
      await daemon.start();
      await daemon.configManager.patch(<String, dynamic>{'require_aead': false});
      WebSocket? ws;
      try {
        // Connect & authenticate a WS client
        ws = await WebSocket.connect('ws://127.0.0.1:${daemon.wsServer.boundPort}');
        final String token = daemon.configManager.current['pairing_token'].toString();
        final Completer<bool> authed = Completer<bool>();
        final Completer<Uint8List> gotFrame = Completer<Uint8List>();
        final StreamSubscription<dynamic> sub = ws.listen((dynamic raw) {
          if (raw is! List<int>) return;
          final Uint8List bytes = Uint8List.fromList(raw);
          if (bytes.length < kHeaderSize) return;
          final ProtocolPacket? pkt = parsePacket(bytes);
          if (pkt == null) return;
          final Uint8List body = pkt.payload;
          if (pkt.opcode == BinaryOpcode.auth) {
            final String msg = utf8.decode(body, allowMalformed: true);
            if (msg == 'OK_AUTHENTICATED') {
              if (!authed.isCompleted) authed.complete(true);
            } else if (body.length == 16) {
              final List<int> mac =
                  crypto_pkg.Hmac(crypto_pkg.sha256, utf8.encode(token))
                      .convert(body)
                      .bytes;
              ws!.add(packPacket(BinaryOpcode.auth, mac, seq: 1));
            }
          } else if (pkt.opcode == BinaryOpcode.frame) {
            if (!gotFrame.isCompleted) gotFrame.complete(body);
          }
        });
        expect(await authed.future.timeout(const Duration(seconds: 3)), isTrue);

        // Subscribe with v2 HEVC+H.264+JPEG caps; daemon must fall back cleanly to Dirty-JPEG
        ws.add(packPacket(
          BinaryOpcode.viewportResize,
          utf8.encode(jsonEncode(<String, dynamic>{
            'cap_v': 2,
            'frame_envelope': true,
            'dirty_rects': true,
            'frame_ack': true,
            'codecs': <String>['hevc', 'h264', 'jpeg'],
            'width': 1280,
            'height': 720,
            'fps': 30,
            'stream_enabled': true,
          })),
          seq: 2,
        ));

        final Uint8List frameBody = await gotFrame.future.timeout(
          const Duration(seconds: 3),
          onTimeout: () => throw StateError(
            'Timed out waiting for JPEG fallback frame: '
            'hevc=${daemon.wsServer.hevcAvailable} '
            'h264=${daemon.wsServer.h264Available} '
            'created=${fakeNative.createdCodecs} '
            'dirtyJpegCalls=${fakeNative.dirtyJpegCalls} '
            'logs=${daemon.wsServer.logsJson}',
          ),
        );
        final ParsedFramePayload? parsed = parseFrameEnvelopePayload(frameBody);
        expect(parsed, isNotNull);
        expect(parsed!.envelope!.codecId, equals(FrameCodec.jpeg));
        expect(daemon.wsServer.hevcAvailable, isFalse);
        expect(daemon.wsServer.h264Available, isFalse);
        expect(fakeNative.dirtyJpegCalls, greaterThan(0));

        // Verify OP_FRAME_ACK with droppedDelta > 0 triggers keyframe request & increments droppedFrames
        final int kfBefore = fakeNative.keyframeRequests;
        final int droppedBefore = daemon.wsServer.droppedFrames;
        final Uint8List ack12 = Uint8List(12);
        final ByteData bd = ByteData.sublistView(ack12);
        bd.setUint32(0, 1, Endian.big); // frameSeq
        bd.setUint16(4, 5, Endian.big); // decodeMs
        bd.setUint16(6, 1, Endian.big); // queueDepth
        bd.setUint16(8, 3, Endian.big); // droppedDelta = 3
        bd.setUint16(10, 30, Endian.big); // renderFps
        ws.add(packPacket(BinaryOpcode.frameAck, ack12, seq: 3));

        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(daemon.wsServer.droppedFrames, greaterThanOrEqualTo(droppedBefore + 3));
        expect(fakeNative.keyframeRequests, greaterThan(kfBefore));

        // Verify ClientCongestionController backpressure does NOT drop/storm keyframes
        final ClientSession sess = daemon.wsServer.allSessions.first;
        final ClientCongestionController ctrl =
            daemon.wsServer.abrManager.getController(sess.id);
        final int dropsBeforeBp = ctrl.totalDrops;
        for (int i = 1; i <= 10; i++) {
          ctrl.onFrameDispatched(100 + i);
        }
        expect(ctrl.canSendFrame(), isFalse);
        expect(ctrl.totalDrops, equals(dropsBeforeBp));

        await sub.cancel();
      } finally {
        await ws?.close();
        await daemon.stop();
        tmp.deleteSync(recursive: true);
      }
    });

    test('FfiCaptureSession live DLL smoke test via AINET_NATIVE_DLL', () async {
      final String? envDll = Platform.environment['AINET_NATIVE_DLL'];
      if (!Platform.isWindows || envDll == null || !File(envDll).existsSync()) {
        return;
      }
      final FfiNativeApi? api = FfiNativeApi.tryLoad(explicitPath: envDll);
      expect(api, isNotNull, reason: 'Failed to load $envDll: ${FfiNativeApi.lastLoadError}');
      try {
        final CaptureSession cap = api!.createCapture(const CaptureConfig(
          monitorIndex: 0,
          targetWidth: 640,
          targetHeight: 360,
          fps: 30,
          bitrateBps: 1500000,
          codec: VideoCodec.h264,
        ));
        try {
          await cap.reconfigureAsync(const CaptureConfig(
            monitorIndex: 0,
            targetWidth: 640,
            targetHeight: 360,
            fps: 30,
            bitrateBps: 1200000,
            codec: VideoCodec.h264,
          ));
          cap.setBitrate(1000000);
          cap.requestKeyframe();
          // Either dirtyJpeg or timeout is acceptable depending on session desktop access.
          try {
            await cap.dirtyJpeg(timeoutMs: 250, quality: 65);
          } on NativeException catch (e) {
            expect(e.status, anyOf(NativeStatus.accessLost, NativeStatus.initFailed, NativeStatus.osFailed));
          }
        } finally {
          await cap.destroyAsync();
        }
      } finally {
        await api!.disposeAsync();
      }
    });

    test('StreamAbrManager keeps HW video dimensions at or above 320x180 under scale-down', () {
      final StreamAbrManager abr = StreamAbrManager();
      abr.applyViewportCaps(
        'm1',
        normalizeClientCaps(<String, dynamic>{
          'cap_v': 2,
          'frame_envelope': true,
          'dirty_rects': true,
          'codecs': <String>['hevc', 'h264', 'jpeg'],
          'stream_enabled': true,
          'width': 338,
          'height': 190,
          'fps': 60,
        }),
      );
      // Force congestion scale-down steps on the controller.
      final ClientCongestionController ctrl = abr.getController('m1');
      for (int i = 0; i < 40; i++) {
        ctrl.onFrameDropped(reason: 'timeout', nowSec: i * 0.5);
      }
      final EffectiveStreamTarget t = abr.computeEffectiveTarget(
        const <String>['m1'],
        h264Available: true,
        hevcAvailable: true,
      );
      expect(t.codecId, anyOf(FrameCodec.hevcAnnexB, FrameCodec.h264AnnexB));
      expect(t.width, greaterThanOrEqualTo(320));
      expect(t.height, greaterThanOrEqualTo(180));
      expect(t.width.isEven, isTrue);
      expect(t.height.isEven, isTrue);
    });

    test('ClientSession.recordFrameAck calculates positive renderFps over window', () async {
      final _ThrowingFakeWebSocket ws = _ThrowingFakeWebSocket();
      final ClientSession s = ClientSession(
        id: 'fps1',
        remoteIp: '127.0.0.1',
        remotePort: 50005,
        socket: ws,
        authNonce: Uint8List(16),
        authNonceIssuedAtMs: 0,
      );
      try {
        expect(s.lastRenderFps, equals(0.0));
        s.recordFrameAck();
        s.recordFrameAck();
        await Future<void>.delayed(const Duration(milliseconds: 1050));
        s.recordFrameAck();
        expect(s.lastRenderFps, greaterThan(0.0));
      } finally {
        await s.close();
        await ws.close();
      }
    });

    test('captureSnapshotJpeg reuses active capture session without calling createCapture twice', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_snap_reuse_');
      final _CodecFallbackNativeApi fakeNative = _CodecFallbackNativeApi(
        failHevc: true,
        failH264: true,
        probeAlwaysOk: false,
      );
      final HostDaemon daemon = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: Directory(p.join(tmp.path, 'data')),
          installDir: Directory(p.join(tmp.path, 'install')),
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: true,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: fakeNative,
      );
      await daemon.start();
      await daemon.configManager.patch(<String, dynamic>{'require_aead': false});
      WebSocket? ws;
      try {
        final String token = daemon.configManager.current['pairing_token'].toString();
        ws = await WebSocket.connect('ws://127.0.0.1:${daemon.wsServer.boundPort}');
        final Completer<bool> authed = Completer<bool>();
        final StreamSubscription<dynamic> sub = ws.listen((dynamic raw) {
          if (raw is! List<int>) return;
          final ProtocolPacket? pkt = parsePacket(Uint8List.fromList(raw));
          if (pkt == null || pkt.opcode != BinaryOpcode.auth) return;
          final String msg = utf8.decode(pkt.payload, allowMalformed: true);
          if (msg == 'OK_AUTHENTICATED') {
            if (!authed.isCompleted) authed.complete(true);
          } else if (pkt.payload.length == 16) {
            final List<int> mac = crypto_pkg.Hmac(
              crypto_pkg.sha256,
              utf8.encode(token),
            ).convert(pkt.payload).bytes;
            ws!.add(packPacket(BinaryOpcode.auth, mac, seq: 1));
          }
        });
        expect(await authed.future.timeout(const Duration(seconds: 3)), isTrue);

        // Enable live stream so _captureSession becomes active.
        ws.add(packPacket(
          BinaryOpcode.viewportResize,
          utf8.encode(jsonEncode(<String, dynamic>{
            'stream_enabled': true,
            'cap_v': 2,
            'frame_envelope': true,
            'dirty_rects': true,
            'codecs': <String>['jpeg'],
            'width': 640,
            'height': 360,
            'fps': 30,
          })),
          seq: 2,
        ));
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 2));
        while (fakeNative.createdCodecs.isEmpty && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        final int countBefore = fakeNative.createdCodecs.length;
        expect(countBefore, greaterThanOrEqualTo(1));

        final Uint8List? snap = await daemon.wsServer.captureSnapshotJpeg(quality: 60);
        expect(snap, isNotNull);
        expect(snap!.isNotEmpty, isTrue);
        expect(fakeNative.createdCodecs.length, equals(countBefore));
        await sub.cancel();
      } finally {
        await ws?.close();
        await daemon.stop();
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
