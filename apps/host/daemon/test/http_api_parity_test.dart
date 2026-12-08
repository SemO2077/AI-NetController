import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/ai.dart';
import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart';
import 'package:ainet_core/wol.dart';
import 'package:ainet_host/ainet_host.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _FakeWolTransport implements WolUdpTransport {
  final List<({Uint8List packet, InternetAddress broadcastIp, int port})> sent =
      <({Uint8List packet, InternetAddress broadcastIp, int port})>[];

  @override
  Future<void> sendDatagram(
    Uint8List packet,
    InternetAddress broadcastIp,
    int port,
  ) async {
    sent.add((packet: packet, broadcastIp: broadcastIp, port: port));
  }
}

class _FakeAiTransport implements AiHttpTransport {
  @override
  Future<AiHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 5),
  }) async {
    return AiHttpResponse(
      statusCode: 200,
      body: jsonEncode(<String, dynamic>{
        'models': <Map<String, dynamic>>[
          <String, dynamic>{'name': 'llama3:8b'},
        ],
      }),
    );
  }

  @override
  Future<AiHttpResponse> postJson(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 5),
  }) async {
    return AiHttpResponse(
      statusCode: 200,
      body: jsonEncode(<String, dynamic>{
        'choices': <Map<String, dynamic>>[
          <String, dynamic>{
            'message': <String, dynamic>{'content': 'AI OK [ACTION:RESCAN]'},
          },
        ],
      }),
    );
  }
}

Future<({int status, String raw, Map<String, dynamic>? json})> _req(
  HttpClient client,
  String method,
  String url, {
  Map<String, dynamic>? body,
  Map<String, String>? headers,
}) async {
  final HttpClientRequest r = await client.openUrl(method, Uri.parse(url));
  headers?.forEach((String k, String v) => r.headers.set(k, v));
  if (body != null) {
    r.headers.contentType = ContentType.json;
    r.write(jsonEncode(body));
  }
  final HttpClientResponse res = await r.close();
  final String text = await utf8.decodeStream(res);
  Map<String, dynamic>? decoded;
  try {
    final Object? o = jsonDecode(text);
    if (o is Map) decoded = Map<String, dynamic>.from(o);
  } catch (_) {}
  return (status: res.statusCode, raw: text, json: decoded);
}

void main() {
  test('HTTP API full parity routes & WS streaming + ordered TX queue', () async {
    final Directory tmp = Directory.systemTemp.createTempSync('ainet_parity_');
    final _FakeWolTransport wolTransport = _FakeWolTransport();
    final FakeNativeApi fakeNative = FakeNativeApi(
      simulateDpapi: true,
      emitFakeFrames: true,
    );

    final HostDaemon daemon = HostDaemon(
      options: HostDaemonOptions(
        wsHost: '127.0.0.1',
        wsPort: 0,
        httpHost: '127.0.0.1',
        httpPort: 0,
        appDataDir: Directory(p.join(tmp.path, 'appdata')),
        installDir: Directory(p.join(tmp.path, 'install')),
        downloadDir: Directory(p.join(tmp.path, 'downloads')),
        enableDiscovery: false,
        enableMdns: false,
        enableTray: false,
        enableTelemetryLoop: false,
        enableStreamLoop: true,
        enableWolScheduler: false,
      ),
      nativeApiOverride: fakeNative,
      wolBroadcasterOverride: WolBroadcaster(transport: wolTransport),
      aiProviderClient: AiProviderClient(transport: _FakeAiTransport()),
    );

    await daemon.start();
    final String base = 'http://127.0.0.1:${daemon.httpServer.boundPort}';
    final HttpClient http = HttpClient();

    try {
      // Auth session sign-in with PIN + logout
      final String pin = daemon.configManager.current['pairing_pin'].toString();
      final rLogin = await _req(http, 'POST', '$base/api/auth/session',
          body: <String, dynamic>{'pin': pin});
      expect(rLogin.status, equals(200));
      expect(rLogin.json?['authenticated'], isTrue);
      expect(rLogin.json?['mode'], equals('pin'));

      final rLogout = await _req(http, 'POST', '$base/api/auth/logout');
      expect(rLogout.status, equals(200));
      expect(rLogout.json?['authenticated'], isFalse);

      // HITL resolve 404 on unknown approvalId (#43)
      final rHitl404 = await _req(http, 'POST', '$base/api/hitl/resolve',
          body: <String, dynamic>{'approvalId': 'nonexistent', 'approved': true});
      expect(rHitl404.status, equals(404));

      // Settings GET/POST
      final rSetPost = await _req(http, 'POST', '$base/api/settings',
          body: <String, dynamic>{'isHitlEnabled': true, 'isAutoDiscovery': false});
      expect(rSetPost.status, equals(200));
      final rSetGet = await _req(http, 'GET', '$base/api/settings');
      expect(rSetGet.status, equals(200));
      expect(rSetGet.json?['settings']['isAutoDiscovery'], isFalse);

      // Windows launcher batch script
      final rBat = await _req(http, 'GET', '$base/api/setup/windows-launcher');
      expect(rBat.status, equals(200));
      expect(rBat.raw, contains('ainet_host.exe'));

      // Releases & source-files & update endpoints
      expect((await _req(http, 'GET', '$base/api/releases')).status, equals(200));
      expect((await _req(http, 'GET', '$base/api/releases/latest')).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/releases/rebuild')).status, equals(501));
      expect((await _req(http, 'GET', '$base/api/source-files')).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/update/check')).status, equals(200));
      final rUpdExec = await _req(http, 'POST', '$base/api/update/execute',
          body: <String, dynamic>{'componentId': 'cst-host-agent'});
      expect(rUpdExec.status, equals(200));

      // WoL dispatch
      final rWol = await _req(http, 'POST', '$base/api/wol',
          body: <String, dynamic>{'mac': 'AA:BB:CC:DD:EE:FF', 'broadcastIp': '192.168.1.255', 'port': 9});
      expect(rWol.status, equals(200));
      expect(wolTransport.sent, isNotEmpty);

      // Hosts scan
      final rScan = await _req(http, 'POST', '$base/api/hosts/scan');
      expect(rScan.status, equals(200));
      expect(rScan.json?['count'], greaterThanOrEqualTo(1));

      // Daemon actions: rotate_pin, rotate_token, blacklist/unban/clear, toggles, clear_logs
      expect((await _req(http, 'POST', '$base/api/daemon/action', body: <String, dynamic>{'action': 'rotate_pin'})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/daemon/action', body: <String, dynamic>{'action': 'set_target_fps', 'fps': 30})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/daemon/action', body: <String, dynamic>{'action': 'blacklist_client', 'ip': '10.0.0.99'})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/daemon/action', body: <String, dynamic>{'action': 'unban_device', 'ip': '10.0.0.99'})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/daemon/action', body: <String, dynamic>{'action': 'clear_blacklist'})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/daemon/action', body: <String, dynamic>{'action': 'run_diagnostics'})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/daemon/action', body: <String, dynamic>{'action': 'clear_logs'})).status, equals(200));

      // AI providers, models CRUD, discover, test, groups CRUD, routines CRUD, memory sync/update, tools, chat
      expect((await _req(http, 'GET', '$base/api/ai/providers')).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/providers/openai', body: <String, dynamic>{'apiKey': 'sk-test-fake'})).status, equals(200));
      expect((await _req(http, 'GET', '$base/api/ai/models')).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/models', body: <String, dynamic>{'id': 'custom-1', 'name': 'Custom Test', 'provider': 'openai'})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/models/test', body: <String, dynamic>{'modelId': 'custom-1'})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/models/discover', body: <String, dynamic>{})).status, equals(200));
      expect((await _req(http, 'DELETE', '$base/api/ai/models/custom-1')).status, equals(200));

      expect((await _req(http, 'GET', '$base/api/ai/memory')).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/memory/host-1/sync', body: <String, dynamic>{})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/memory/host-1/update', body: <String, dynamic>{'op': 'add_fact', 'fact': 'Uses 144Hz display'})).status, equals(200));

      final rGrp = await _req(http, 'POST', '$base/api/ai/groups',
          body: <String, dynamic>{'id': 'g1', 'name': 'Lab', 'hostIds': <String>['h1']});
      expect(rGrp.status, equals(200));
      expect((await _req(http, 'GET', '$base/api/ai/groups')).json?['groups'], hasLength(1));
      expect((await _req(http, 'DELETE', '$base/api/ai/groups/g1')).json?['groups'], isEmpty);

      final rRtn = await _req(http, 'POST', '$base/api/ai/routines',
          body: <String, dynamic>{'id': 'r1', 'name': 'Audit', 'prompt': 'Check health'});
      expect(rRtn.status, equals(200));
      expect((await _req(http, 'GET', '$base/api/ai/routines')).json?['routines'], hasLength(1));
      expect((await _req(http, 'DELETE', '$base/api/ai/routines/r1')).json?['routines'], isEmpty);

      expect((await _req(http, 'POST', '$base/api/ai/discover-apps', body: <String, dynamic>{'host': <String, dynamic>{'id': 'local'}})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/capture-screen', body: <String, dynamic>{'hosts': <dynamic>[]})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/health-audit', body: <String, dynamic>{'hosts': <dynamic>[]})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/clipboard-relay', body: <String, dynamic>{'text': 'relay-clip'})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/execute-plan', body: <String, dynamic>{'tool': 'host_health', 'args': <String, dynamic>{}})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/resolve-choice', body: <String, dynamic>{'host': <String, dynamic>{'id': 'host-1'}, 'category': 'browser', 'app': <String, dynamic>{'id': 'edge', 'name': 'Edge'}})).status, equals(200));
      expect((await _req(http, 'POST', '$base/api/ai/wake-and-retry', body: <String, dynamic>{'hosts': <Map<String, dynamic>>[<String, dynamic>{'id': 'h1', 'mac': '11:22:33:44:55:66'}]})).status, equals(200));

      final rAiChat = await _req(http, 'POST', '$base/api/ai/chat', body: <String, dynamic>{
        'model': 'gpt-4o',
        'messages': <Map<String, dynamic>>[<String, dynamic>{'role': 'user', 'content': 'Status?'}],
      });
      expect(rAiChat.status, equals(200));
      expect(rAiChat.json?['reply'], contains('AI OK'));

      final rLegacyChat = await _req(http, 'POST', '$base/api/chat', body: <String, dynamic>{
        'model': 'gpt-4o',
        'messages': <Map<String, dynamic>>[<String, dynamic>{'role': 'user', 'content': 'Scan'}],
      });
      expect(rLegacyChat.status, equals(200));
      expect((rLegacyChat.json?['actions'] as List), isNotEmpty);

      // WS live streaming + concurrent AEAD TX ordering check (tx_seq strictly monotonic!)
      final String tok = daemon.configManager.current['pairing_token'].toString();
      // ignore: close_sinks
      final WebSocket ws =
          await WebSocket.connect('ws://127.0.0.1:${daemon.wsServer.boundPort}');
      final StreamIterator<Object?> it = StreamIterator<Object?>(ws);
      final CryptoVaultSession vault = CryptoVaultSession(
        role: CryptoRole.client,
        preSharedKey: tok,
      );
      try {
        expect(await it.moveNext(), isTrue);
        final ProtocolPacket chal = parsePacket(Uint8List.fromList(it.current as List<int>))!;
        final List<int> mac = crypto_pkg.Hmac(crypto_pkg.sha256, utf8.encode(tok))
            .convert(chal.payload)
            .bytes;
        ws.add(packPacket(BinaryOpcode.auth, mac, seq: 1));
        expect(await it.moveNext(), isTrue);

        ws.add(packPacket(BinaryOpcode.auth, vault.buildMutualInitPayload(), seq: 2, flags: 0x01));
        expect(await it.moveNext(), isTrue);
        final ProtocolPacket hChal = parsePacket(Uint8List.fromList(it.current as List<int>))!;
        ws.add(packPacket(BinaryOpcode.auth, vault.processMutualHostChallenge(hChal.payload)!, seq: 3, flags: 0x01));
        expect(await it.moveNext(), isTrue);

        // Request H.264 + FrameEnvelope streaming AND send 10 concurrent pings
        ws.add(vault.encryptWirePacket(
          BinaryOpcode.viewportResize,
          Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
            'cap_v': 2,
            'frame_envelope': true,
            'codecs': <String>['h264', 'jpeg'],
            'width': 1280,
            'height': 720,
            'stream_enabled': true,
          }))),
        ));
        for (int i = 0; i < 10; i++) {
          ws.add(vault.encryptWirePacket(BinaryOpcode.ping, Uint8List.fromList(utf8.encode('P$i'))));
        }

        int lastNonceSeq = 0;
        int pongCount = 0;
        int frameCount = 0;
        while ((pongCount < 10 || frameCount < 1) && await it.moveNext().timeout(const Duration(seconds: 5))) {
          final Uint8List raw = Uint8List.fromList(it.current as List<int>);
          final dec = vault.decryptWirePacket(raw);
          expect(dec, isNotNull);
          expect(dec!.seq, greaterThan(lastNonceSeq), reason: 'TX queue must never reorder AEAD nonces');
          lastNonceSeq = dec.seq;
          if (dec.opcode == BinaryOpcode.ping) pongCount++;
          if (dec.opcode == BinaryOpcode.frame) frameCount++;
        }
        expect(pongCount, equals(10));
        expect(frameCount, greaterThanOrEqualTo(1));
      } finally {
        vault.close();
        await it.cancel();
        await ws.close();
      }
    } finally {
      http.close(force: true);
      await daemon.stop();
      tmp.deleteSync(recursive: true);
    }
  });
}
