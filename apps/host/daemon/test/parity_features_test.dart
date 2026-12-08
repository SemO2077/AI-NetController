import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/ai.dart';
import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart';
import 'package:ainet_core/updater.dart';
import 'package:ainet_core/wol.dart';
import 'package:ainet_host/ainet_host.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Minimal RFC 8032 Ed25519 Test Signer (used solely to sign test manifests)
// ---------------------------------------------------------------------------
class _TestEd25519Signer {
  static final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _l = (BigInt.one << 252) +
      BigInt.parse('27742317777372353535851937790883648493');
  static final BigInt _d =
      _mod(BigInt.from(-121665) * BigInt.from(121666).modInverse(_p), _p);
  static final BigInt _bx = BigInt.parse(
    '15112221349535400772501151409588531511454012693041857206046113283949847762202',
  );
  static final BigInt _by = BigInt.parse(
    '46316835694926478169428394003475163141307993866256225615783033603165251855960',
  );

  static BigInt _mod(BigInt v, BigInt m) {
    final BigInt r = v % m;
    return r.isNegative ? r + m : r;
  }

  static BigInt _leToBigInt(List<int> b) {
    BigInt acc = BigInt.zero;
    for (int i = b.length - 1; i >= 0; i--) {
      acc = (acc << 8) | BigInt.from(b[i] & 0xFF);
    }
    return acc;
  }

  static Uint8List _bigIntToLe32(BigInt v) {
    final Uint8List out = Uint8List(32);
    BigInt cur = v;
    for (int i = 0; i < 32; i++) {
      out[i] = (cur & BigInt.from(0xFF)).toInt();
      cur >>= 8;
    }
    return out;
  }

  static ({BigInt x, BigInt y, BigInt z, BigInt t}) _add(
    ({BigInt x, BigInt y, BigInt z, BigInt t}) p1,
    ({BigInt x, BigInt y, BigInt z, BigInt t}) p2,
  ) {
    final BigInt a = _mod((p1.y - p1.x) * (p2.y - p2.x), _p);
    final BigInt b = _mod((p1.y + p1.x) * (p2.y + p2.x), _p);
    final BigInt c = _mod(BigInt.two * p1.t * p2.t * _d, _p);
    final BigInt d = _mod(BigInt.two * p1.z * p2.z, _p);
    final BigInt e = _mod(b - a, _p);
    final BigInt f = _mod(d - c, _p);
    final BigInt g = _mod(d + c, _p);
    final BigInt h = _mod(b + a, _p);
    return (
      x: _mod(e * f, _p),
      y: _mod(g * h, _p),
      z: _mod(f * g, _p),
      t: _mod(e * h, _p),
    );
  }

  static ({BigInt x, BigInt y, BigInt z, BigInt t}) _scalarBase(BigInt k) {
    ({BigInt x, BigInt y, BigInt z, BigInt t}) acc =
        (x: BigInt.zero, y: BigInt.one, z: BigInt.one, t: BigInt.zero);
    ({BigInt x, BigInt y, BigInt z, BigInt t}) cur =
        (x: _bx, y: _by, z: BigInt.one, t: _mod(_bx * _by, _p));
    BigInt s = k;
    while (s > BigInt.zero) {
      if (s.isOdd) acc = _add(acc, cur);
      cur = _add(cur, cur);
      s >>= 1;
    }
    return acc;
  }

  static Uint8List _encodePoint(({BigInt x, BigInt y, BigInt z, BigInt t}) pt) {
    final BigInt invZ = pt.z.modInverse(_p);
    final BigInt x = _mod(pt.x * invZ, _p);
    final BigInt y = _mod(pt.y * invZ, _p);
    final Uint8List out = _bigIntToLe32(y);
    if (x.isOdd) out[31] |= 0x80;
    return out;
  }

  static ({String pubKeyB64, String Function(Uint8List msg) signB64}) fromSeed(
    List<int> seed32,
  ) {
    final List<int> h = crypto_pkg.sha512.convert(seed32).bytes;
    final Uint8List aBytes = Uint8List.fromList(h.sublist(0, 32));
    aBytes[0] &= 248;
    aBytes[31] &= 127;
    aBytes[31] |= 64;
    final BigInt a = _leToBigInt(aBytes);
    final Uint8List prefix = Uint8List.fromList(h.sublist(32, 64));
    final Uint8List pub = _encodePoint(_scalarBase(a));

    return (
      pubKeyB64: base64Encode(pub),
      signB64: (Uint8List msg) {
        final BigInt r = _mod(
          _leToBigInt(crypto_pkg.sha512.convert(<int>[...prefix, ...msg]).bytes),
          _l,
        );
        final Uint8List rEnc = _encodePoint(_scalarBase(r));
        final BigInt k = _mod(
          _leToBigInt(
            crypto_pkg.sha512.convert(<int>[...rEnc, ...pub, ...msg]).bytes,
          ),
          _l,
        );
        final BigInt s = _mod(r + k * a, _l);
        return base64Encode(<int>[...rEnc, ..._bigIntToLe32(s)]);
      },
    );
  }
}

class _AvailableFakeNativeApi extends FakeNativeApi {
  _AvailableFakeNativeApi({
    this.failClipboardWatch = false,
  }) : super(simulateDpapi: true, emitFakeFrames: false);

  final bool failClipboardWatch;
  int clipboardWatchStartCalls = 0;

  @override
  bool get isAvailable => true;

  @override
  void clipboardWatchStart(void Function(String text, int seq) onChange) {
    clipboardWatchStartCalls++;
    if (failClipboardWatch) {
      throw NativeException(NativeStatus.initFailed, 'simulated watch error');
    }
    super.clipboardWatchStart(onChange);
  }
}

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

Future<({int status, Map<String, dynamic> json})> _httpJson(
  HttpClient client,
  String method,
  String url, {
  Map<String, dynamic>? body,
}) async {
  final HttpClientRequest req = await client.openUrl(method, Uri.parse(url));
  if (body != null) {
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
  }
  final HttpClientResponse res = await rClose(req);
  final String text = await utf8.decodeStream(res);
  final Map<String, dynamic> decoded = text.trim().isNotEmpty
      ? Map<String, dynamic>.from(jsonDecode(text) as Map)
      : <String, dynamic>{};
  return (status: res.statusCode, json: decoded);
}

Future<HttpClientResponse> rClose(HttpClientRequest req) => req.close();

Future<({WebSocket ws, StreamIterator<Object?> it, CryptoVaultSession vault})>
    _connectAeadClient(int wsPort, String secret) async {
  // ignore: close_sinks
  final WebSocket ws = await WebSocket.connect('ws://127.0.0.1:$wsPort');
  final StreamIterator<Object?> it = StreamIterator<Object?>(ws);
  final CryptoVaultSession vault = CryptoVaultSession(
    role: CryptoRole.client,
    preSharedKey: secret,
  );

  expect(await it.moveNext(), isTrue);
  final ProtocolPacket chal =
      parsePacket(Uint8List.fromList(it.current as List<int>))!;
  final List<int> mac = crypto_pkg.Hmac(
    crypto_pkg.sha256,
    utf8.encode(secret),
  ).convert(chal.payload).bytes;
  ws.add(packPacket(BinaryOpcode.auth, mac, seq: 1));
  expect(await it.moveNext(), isTrue);
  expect(
    parsePacket(Uint8List.fromList(it.current as List<int>))!.payloadAsString,
    equals('OK_AUTHENTICATED'),
  );

  ws.add(packPacket(
    BinaryOpcode.auth,
    vault.buildMutualInitPayload(),
    seq: 2,
    flags: 0x01,
  ));
  expect(await it.moveNext(), isTrue);
  final ProtocolPacket hChal =
      parsePacket(Uint8List.fromList(it.current as List<int>))!;
  ws.add(packPacket(
    BinaryOpcode.auth,
    vault.processMutualHostChallenge(hChal.payload)!,
    seq: 3,
    flags: 0x01,
  ));
  expect(await it.moveNext(), isTrue);
  expect(
    parsePacket(Uint8List.fromList(it.current as List<int>))!.payloadAsString,
    equals('OK_ECDH_VAULT'),
  );

  return (ws: ws, it: it, vault: vault);
}

void main() {
  group('Native System Metrics, lock_pc & Clipboard Watch', () {
    test('populates real system metrics in /api/daemon/state and OP_TELEMETRY and falls back cleanly when null', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_metrics_');
      final FakeNativeApi fakeNative = FakeNativeApi(
        simulateDpapi: true,
        emitFakeFrames: false,
        systemMetrics: const SystemMetrics(
          cpuPercent: 42.5,
          ramTotalGb: 32.0,
          ramUsedGb: 12.8,
          diskPercent: 67.3,
        ),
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
          enableTelemetryLoop: true,
          enableStreamLoop: false,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: fakeNative,
      );
      await daemon.start();
      final HttpClient http = HttpClient();
      try {
        final String base = 'http://127.0.0.1:${daemon.httpServer.boundPort}';
        final stateRes = await _httpJson(http, 'GET', '$base/api/daemon/state');
        expect(stateRes.status, equals(200));
        final Map<String, dynamic> d =
            Map<String, dynamic>.from(stateRes.json['daemon'] as Map);
        expect(d['cpuPercent'], equals(42.5));
        expect(d['ramTotalGb'], equals(32.0));
        expect(d['ramUsedGb'], equals(12.8));
        expect(d['ramPercent'], equals(40.0));
        expect(d['diskPercent'], equals(67.3));

        // OP_TELEMETRY receives real metrics
        final String tok = daemon.configManager.current['pairing_token'].toString();
        final conn = await _connectAeadClient(daemon.wsServer.boundPort, tok);
        try {
          Map<String, dynamic>? tele;
          final int deadline = DateTime.now().millisecondsSinceEpoch + 4000;
          while (DateTime.now().millisecondsSinceEpoch < deadline) {
            if (!await conn.it.moveNext().timeout(const Duration(seconds: 3))) {
              break;
            }
            final dec = conn.vault.decryptWirePacket(
              Uint8List.fromList(conn.it.current as List<int>),
            );
            if (dec != null && dec.opcode == BinaryOpcode.telemetry) {
              tele = Map<String, dynamic>.from(
                jsonDecode(utf8.decode(dec.plaintext)) as Map,
              );
              break;
            }
          }
          expect(tele, isNotNull);
          expect(tele!['cpu_percent'], equals(42.5));
          expect(tele['ram_total_gb'], equals(32.0));
          expect(tele['ram_used_gb'], equals(12.8));
          expect(tele['ram_percent'], equals(40.0));
          expect(tele['disk_percent'], equals(67.3));

          // OP_AUDIO lock_pc invokes lockWorkstation()
          conn.ws.add(conn.vault.encryptWirePacket(
            BinaryOpcode.audio,
            Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{'action': 'lock_pc'}))),
          ));
          conn.ws.add(conn.vault.encryptWirePacket(
            BinaryOpcode.ping,
            Uint8List.fromList(utf8.encode('SYNC')),
          ));
          while (await conn.it.moveNext().timeout(const Duration(seconds: 3))) {
            final dec = conn.vault.decryptWirePacket(
              Uint8List.fromList(conn.it.current as List<int>),
            );
            if (dec != null && dec.opcode == BinaryOpcode.ping) break;
          }
          expect(fakeNative.lockWorkstationCalls, equals(1));
        } finally {
          conn.vault.close();
          await conn.it.cancel();
          await conn.ws.close();
        }

        // Local POST /api/pc-control/execute {type: lock_pc}
        final lockRes = await _httpJson(
          http,
          'POST',
          '$base/api/pc-control/execute',
          body: <String, dynamic>{'type': 'lock_pc'},
        );
        expect(lockRes.status, equals(200));
        expect(lockRes.json['success'], isTrue);
        expect(fakeNative.lockWorkstationCalls, equals(2));

        // Null systemMetrics falls back cleanly to process RSS in ramUsedGb
        fakeNative.systemMetrics = null;
        final fallbackRes = await _httpJson(http, 'GET', '$base/api/daemon/state');
        final Map<String, dynamic> fd =
            Map<String, dynamic>.from(fallbackRes.json['daemon'] as Map);
        expect(fd['cpuPercent'], equals(0.0));
        expect(fd['ramTotalGb'], equals(0.0));
        expect(fd['ramUsedGb'], greaterThan(0.0));
      } finally {
        http.close(force: true);
        await daemon.stop();
        tmp.deleteSync(recursive: true);
      }
    });

    test('uses clipboardWatchStart when available and falls back to polling on error', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_clip_');
      final _AvailableFakeNativeApi watchNative = _AvailableFakeNativeApi();
      final HostDaemon daemon = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: Directory(p.join(tmp.path, 'appdata1')),
          installDir: Directory(p.join(tmp.path, 'install1')),
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: false,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: watchNative,
      );
      await daemon.start();
      try {
        expect(watchNative.clipboardWatchStartCalls, equals(1));
        final String tok = daemon.configManager.current['pairing_token'].toString();
        final conn = await _connectAeadClient(daemon.wsServer.boundPort, tok);
        try {
          watchNative.simulateExternalClipboard('watched-clip-event');
          expect(await conn.it.moveNext().timeout(const Duration(seconds: 2)), isTrue);
          final dec = conn.vault.decryptWirePacket(
            Uint8List.fromList(conn.it.current as List<int>),
          )!;
          expect(dec.opcode, equals(BinaryOpcode.clip));
          expect(utf8.decode(dec.plaintext), equals('watched-clip-event'));
        } finally {
          conn.vault.close();
          await conn.it.cancel();
          await conn.ws.close();
        }
      } finally {
        await daemon.stop();
      }

      // Error fallback path: clipboardWatchStart throws -> logs warning & uses 750ms polling
      final _AvailableFakeNativeApi pollFallbackNative =
          _AvailableFakeNativeApi(failClipboardWatch: true);
      final HostDaemon daemon2 = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: Directory(p.join(tmp.path, 'appdata2')),
          installDir: Directory(p.join(tmp.path, 'install2')),
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: false,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: pollFallbackNative,
      );
      await daemon2.start();
      try {
        expect(pollFallbackNative.clipboardWatchStartCalls, equals(1));
        expect(
          daemon2.wsServer.logsJson.any(
            (Map<String, dynamic> l) =>
                l['level'] == 'WARN' &&
                l['message'].toString().contains('falling back to 750ms polling'),
          ),
          isTrue,
        );
        final String tok = daemon2.configManager.current['pairing_token'].toString();
        final conn = await _connectAeadClient(daemon2.wsServer.boundPort, tok);
        try {
          pollFallbackNative.simulateExternalClipboard('polled-clip-event');
          expect(await conn.it.moveNext().timeout(const Duration(seconds: 3)), isTrue);
          final dec = conn.vault.decryptWirePacket(
            Uint8List.fromList(conn.it.current as List<int>),
          )!;
          expect(dec.opcode, equals(BinaryOpcode.clip));
          expect(utf8.decode(dec.plaintext), equals('polled-clip-event'));
        } finally {
          conn.vault.close();
          await conn.it.cancel();
          await conn.ws.close();
        }
      } finally {
        await daemon2.stop();
        tmp.deleteSync(recursive: true);
      }
    });
  });

  group('Token-by-Token Streaming OP_LLM_STREAM', () {
    test('streams incremental NDJSON (Ollama) and SSE (LM Studio) chunks and blocks disallowed ports', () async {
      final HttpServer mockLlm = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      mockLlm.listen((HttpRequest req) async {
        if (req.uri.path == '/api/chat') {
          req.response
            ..statusCode = 200
            ..bufferOutput = false
            ..headers.contentType = ContentType('application', 'x-ndjson');
          req.response.write('${jsonEncode(<String, dynamic>{
                'message': <String, dynamic>{'content': 'Hello'},
                'done': false,
              })}\n');
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 15));
          req.response.write('${jsonEncode(<String, dynamic>{
                'message': <String, dynamic>{'content': ' streamed'},
                'done': false,
              })}\n');
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 15));
          req.response.write('${jsonEncode(<String, dynamic>{
                'message': <String, dynamic>{'content': ' world'},
                'done': true,
              })}\n');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/generate') {
          req.response
            ..statusCode = 200
            ..bufferOutput = false;
          req.response.write('{"response":"Tok1","done":false}\n');
          await req.response.flush();
          req.response.write('{"response":"Tok2","done":true}\n');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/v1/chat/completions') {
          req.response
            ..statusCode = 200
            ..bufferOutput = false
            ..headers.contentType = ContentType('text', 'event-stream');
          req.response.write('data: ${jsonEncode(<String, dynamic>{
                'choices': <Map<String, dynamic>>[
                  <String, dynamic>{'delta': <String, dynamic>{'content': 'LM'}},
                ],
              })}\n\n');
          await req.response.flush();
          req.response.write('data: ${jsonEncode(<String, dynamic>{
                'choices': <Map<String, dynamic>>[
                  <String, dynamic>{'delta': <String, dynamic>{'content': ' Studio'}},
                ],
              })}\n\n');
          await req.response.flush();
          req.response.write('data: [DONE]\n\n');
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final Directory tmp = Directory.systemTemp.createTempSync('ainet_llm_');
      final HostDaemon daemon = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: Directory(p.join(tmp.path, 'appdata')),
          installDir: Directory(p.join(tmp.path, 'install')),
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: false,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: FakeNativeApi(emitFakeFrames: false),
      );
      await daemon.start();
      // Configure mock LLM port in daemon config allowlist
      await daemon.configManager.patch(<String, dynamic>{'ollama_port': mockLlm.port});

      try {
        final String tok = daemon.configManager.current['pairing_token'].toString();
        final conn = await _connectAeadClient(daemon.wsServer.boundPort, tok);
        try {
          Future<List<String>> collectUntilDone(Map<String, dynamic> req) async {
            conn.ws.add(conn.vault.encryptWirePacket(
              BinaryOpcode.llmStream,
              Uint8List.fromList(utf8.encode(jsonEncode(req))),
            ));
            final List<String> chunks = <String>[];
            while (await conn.it.moveNext().timeout(const Duration(seconds: 5))) {
              final dec = conn.vault.decryptWirePacket(
                Uint8List.fromList(conn.it.current as List<int>),
              )!;
              expect(dec.opcode, equals(BinaryOpcode.llmStream));
              final String text = utf8.decode(dec.plaintext);
              chunks.add(text);
              if (text.trimLeft().startsWith('{')) {
                final Object? obj = jsonDecode(text);
                if (obj is Map && (obj['done'] == true || obj['error'] != null)) {
                  break;
                }
              }
            }
            return chunks;
          }

          // 1. Ollama NDJSON chat -> 3 separate token packets + 1 done packet
          final List<String> chatChunks = await collectUntilDone(<String, dynamic>{
            'action': 'chat',
            'req_id': 'c1',
            'model': 'qwen2.5-coder:latest',
            'backend': 'ollama',
            'port': mockLlm.port,
            'messages': <Map<String, String>>[
              <String, String>{'role': 'user', 'content': 'Hi'},
            ],
          });
          expect(chatChunks, hasLength(4));
          expect(jsonDecode(chatChunks[0])['token'], equals('Hello'));
          expect(jsonDecode(chatChunks[1])['token'], equals(' streamed'));
          expect(jsonDecode(chatChunks[2])['token'], equals(' world'));
          expect(jsonDecode(chatChunks[3])['done'], isTrue);

          // 2. LM Studio SSE chat -> 2 separate token packets + 1 done packet
          final List<String> sseChunks = await collectUntilDone(<String, dynamic>{
            'action': 'chat',
            'req_id': 'c2',
            'model': 'local-model',
            'backend': 'lmstudio',
            'port': mockLlm.port,
            'messages': <Map<String, String>>[
              <String, String>{'role': 'user', 'content': 'Hi'},
            ],
          });
          expect(sseChunks, hasLength(3));
          expect(jsonDecode(sseChunks[0])['token'], equals('LM'));
          expect(jsonDecode(sseChunks[1])['token'], equals(' Studio'));
          expect(jsonDecode(sseChunks[2])['done'], isTrue);

          // 3. Legacy /api/generate -> raw token strings + {"done":true}
          final List<String> genChunks = await collectUntilDone(<String, dynamic>{
            'model': 'qwen2.5-coder:latest',
            'prompt': 'Test',
            'port': mockLlm.port,
          });
          expect(genChunks, equals(<String>['Tok1', 'Tok2', '{"done":true}']));

          // 4. Disallowed port rejected by SSRF guard
          final List<String> badPortChunks = await collectUntilDone(<String, dynamic>{
            'action': 'chat',
            'req_id': 'bad1',
            'port': 9999,
            'model': 'x',
            'messages': <Map<String, String>>[
              <String, String>{'role': 'user', 'content': 'Hi'},
            ],
          });
          expect(jsonDecode(badPortChunks.single)['error'], contains('SSRF'));
        } finally {
          conn.vault.close();
          await conn.it.cancel();
          await conn.ws.close();
        }
      } finally {
        await daemon.stop();
        await mockLlm.close(force: true);
        tmp.deleteSync(recursive: true);
      }
    });
  });

  group('RemoteAgentRpc, Remote Relays, Releases ETag & Wake-and-Retry', () {
    test('RemoteAgentRpc relays OP_SHELL, OP_INPUT/OP_AUDIO (lock_pc), OP_UPDATE_TRIGGER over AEAD WS and WSS with TLS fingerprint pinning', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_rpc_');
      final List<int> seed = List<int>.generate(32, (int i) => i + 1);
      final signer = _TestEd25519Signer.fromSeed(seed);

      final FakeNativeApi remoteNative = FakeNativeApi(
        simulateDpapi: true,
        emitFakeFrames: false,
      );
      final FakeNativeApi localNative = FakeNativeApi(
        simulateDpapi: true,
        emitFakeFrames: false,
      );

      // Build valid portable zip artifact + signed manifest
      final Archive zip = Archive()
        ..addFile(ArchiveFile('ainet_host.exe', 4, <int>[0x4D, 0x5A, 0x90, 0x00]));
      final Uint8List zipBytes = Uint8List.fromList(ZipEncoder().encode(zip)!);
      final File zipFile = File(p.join(tmp.path, 'portable.zip'))
        ..writeAsBytesSync(zipBytes);
      final String zipSha = crypto_pkg.sha256.convert(zipBytes).toString();
      final Map<String, dynamic> signedManifest = <String, dynamic>{
        'schemaVersion': 2,
        'version': '0.131.0',
        'tag': 'v0.131.0',
        'channel': 'beta',
        'artifacts': <Map<String, dynamic>>[
          <String, dynamic>{
            'filename': 'AI_NetController_HostAgent_v0.131.0_win64_portable.zip',
            'kind': 'zip',
            'platform': 'windows',
            'sizeBytes': zipBytes.length,
            'sha256': zipSha,
          },
        ],
      };
      final String manifestSig = signer.signB64(canonicalManifestBytes(signedManifest));

      // Remote peer daemon (WS)
      final HostDaemon remoteDaemon = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: Directory(p.join(tmp.path, 'remote_appdata')),
          installDir: Directory(p.join(tmp.path, 'remote_install')),
          downloadDir: Directory(p.join(tmp.path, 'remote_downloads')),
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: false,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: remoteNative,
      );
      // Override remote SelfUpdater pubkey to match test signer via HostWsServer?
      // Use a dedicated SelfUpdater with the test pubkey directly on a custom HostWsServer for remote update test,
      // and also test HttpControlServer -> remoteDaemon for command + pc-control!
      final SelfUpdater remoteUpdater = SelfUpdater(
        installDir: Directory(p.join(tmp.path, 'remote_install')),
        publicKeyB64: signer.pubKeyB64,
      );
      final Directory remoteAppData2 = Directory(p.join(tmp.path, 'remote_appdata2'));
      final DaemonConfigManager remoteCfg2 = DaemonConfigManager(
        appDataDir: remoteAppData2,
        nativeApi: remoteNative,
      )..loadOrInitialize();
      final HostWsServer remoteWsCustom = HostWsServer(
        configManager: remoteCfg2,
        nativeApi: remoteNative,
        hitlManager: HitlManager(hitlSecret: remoteCfg2.hitlSecret),
        selfUpdater: remoteUpdater,
        memoryStore: HostMemoryStore(File(p.join(remoteAppData2.path, 'mem.json'))),
        hostOverride: '127.0.0.1',
        portOverride: 0,
        enableDiscovery: false,
        enableMdns: false,
        enableTelemetryLoop: false,
        enableStreamLoop: false,
      );

      // Local control daemon (routes remote requests to remoteDaemon / remoteWsCustom)
      final Directory localAppData = Directory(p.join(tmp.path, 'local_appdata'));
      final Directory localInstall = Directory(p.join(tmp.path, 'local_install'));
      final DaemonConfigManager localCfg = DaemonConfigManager(
        appDataDir: localAppData,
        nativeApi: localNative,
      )..loadOrInitialize();
      final SelfUpdater localUpdater = SelfUpdater(
        installDir: localInstall,
        publicKeyB64: signer.pubKeyB64,
      );
      final HostWsServer localWs = HostWsServer(
        configManager: localCfg,
        nativeApi: localNative,
        hitlManager: HitlManager(hitlSecret: localCfg.hitlSecret),
        selfUpdater: localUpdater,
        memoryStore: HostMemoryStore(File(p.join(localAppData.path, 'mem.json'))),
        hostOverride: '127.0.0.1',
        portOverride: 0,
        enableDiscovery: false,
        enableMdns: false,
        enableTelemetryLoop: false,
        enableStreamLoop: false,
      );
      final _FakeWolTransport wolTransport = _FakeWolTransport();
      final RemoteAgentRpc rpc = RemoteAgentRpc();
      bool simulateWolBoot = false;
      int probeChecks = 0;
      final RemoteAgentRpc wolTestRpc = RemoteAgentRpc(
        tcpProbe: (String host, int port, {Duration timeout = const Duration(milliseconds: 550)}) async {
          if (simulateWolBoot) {
            probeChecks++;
            if (probeChecks < 2) {
              return (open: false, rttMs: 2);
            }
          }
          return RemoteAgentRpc.defaultTcpProbe(host, port, timeout: timeout);
        },
      );
      final HttpControlServer localHttp = HttpControlServer(
        wsServer: localWs,
        configManager: localCfg,
        nativeApi: localNative,
        hitlManager: localWs.hitlManager,
        selfUpdater: localUpdater,
        memoryStore: localWs.memoryStore,
        aiHub: AiHubService(
          appDataDir: localAppData,
          nativeApi: localNative,
          memoryStore: localWs.memoryStore,
        ),
        wolBroadcaster: WolBroadcaster(transport: wolTransport),
        wolScheduleEngine: WolScheduleEngine(
          storageFile: localCfg.wolSchedulesFile,
          broadcaster: WolBroadcaster(transport: wolTransport),
        ),
        remoteRpc: wolTestRpc,
        releaseCatalog: ReleaseCatalogService(
          selfUpdater: localUpdater,
          enableRemoteFetch: false,
        ),
        wolWaitTimeout: const Duration(seconds: 2),
        wolPollInterval: const Duration(milliseconds: 20),
        bindHost: '127.0.0.1',
        port: 0,
      );

      await remoteDaemon.start();
      await remoteWsCustom.start();
      await localWs.start();
      await localHttp.start();

      final HttpClient http = HttpClient();
      try {
        final String base = 'http://127.0.0.1:${localHttp.boundPort}';
        final String remoteSecret =
            remoteDaemon.configManager.current['pairing_token'].toString();
        final String remoteSecret2 =
            remoteCfg2.current['pairing_token'].toString();

        // 1. Remote /api/command/execute over AEAD WS
        final cmdRes = await _httpJson(
          http,
          'POST',
          '$base/api/command/execute',
          body: <String, dynamic>{
            'command': 'echo relayed-shell-ok',
            'hostIp': '127.0.0.1',
            'hostPort': remoteDaemon.wsServer.boundPort,
            'secret': remoteSecret,
          },
        );
        expect(cmdRes.status, equals(200));
        expect(cmdRes.json['success'], isTrue);
        expect(cmdRes.json['relayed'], isTrue);
        expect(cmdRes.json['output'], contains('relayed-shell-ok'));
        expect(
          remoteNative.recordedExecs.any((e) => e.commandLine.contains('relayed-shell-ok')),
          isTrue,
        );
        expect(localNative.recordedExecs, isEmpty);

        // 2. Remote /api/pc-control/execute (mouse_click, keyboard_type, lock_pc)
        final pcClick = await _httpJson(
          http,
          'POST',
          '$base/api/pc-control/execute',
          body: <String, dynamic>{
            'type': 'mouse_click',
            'x': 333,
            'y': 444,
            'button': 'left',
            'hostIp': '127.0.0.1',
            'hostPort': remoteDaemon.wsServer.boundPort,
            'secret': remoteSecret,
          },
        );
        expect(pcClick.status, equals(200));
        expect(pcClick.json['relayed'], isTrue);
        expect(remoteNative.recordedMouse, isNotEmpty);
        expect(localNative.recordedMouse, isEmpty);

        final pcLock = await _httpJson(
          http,
          'POST',
          '$base/api/pc-control/execute',
          body: <String, dynamic>{
            'type': 'lock_pc',
            'hostIp': '127.0.0.1',
            'hostPort': remoteDaemon.wsServer.boundPort,
            'secret': remoteSecret,
          },
        );
        expect(pcLock.status, equals(200));
        expect(pcLock.json['relayed'], isTrue);
        expect(remoteNative.lockWorkstationCalls, equals(1));
        expect(localNative.lockWorkstationCalls, equals(0));

        // 3. Remote /api/update/execute dispatching signed OP_UPDATE_TRIGGER
        final updRes = await _httpJson(
          http,
          'POST',
          '$base/api/update/execute',
          body: <String, dynamic>{
            'hostIp': '127.0.0.1',
            'hostPort': remoteWsCustom.boundPort,
            'targetHostId': 'lan-workstation-2',
            'secret': remoteSecret2,
            'manifest': signedManifest,
            'signature_b64': manifestSig,
            'localArtifactPath': zipFile.path,
            'dryRunNoExit': true,
          },
        );
        expect(updRes.status, equals(200));
        expect(updRes.json['success'], isTrue);
        expect(updRes.json['relayed'], isTrue);
        expect(updRes.json['updateStatus'], equals('applying'));
        expect(
          File(p.join(tmp.path, 'remote_install', 'pending.json')).existsSync(),
          isTrue,
        );

        // 4. POST /api/ai/wake-and-retry: WoL + TCP poll retry until online + OP_PING retry
        simulateWolBoot = true;
        probeChecks = 0;
        final wolRetryRes = await _httpJson(
          http,
          'POST',
          '$base/api/ai/wake-and-retry',
          body: <String, dynamic>{
            'hosts': <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'pc-2',
                'mac': 'AA:BB:CC:DD:EE:FF',
                'ip': '127.0.0.1',
                'port': remoteDaemon.wsServer.boundPort,
                'secret': remoteSecret,
              },
            ],
            'retryTool': 'ping',
            'waitOnline': true,
          },
        );
        expect(wolRetryRes.status, equals(200));
        expect(wolRetryRes.json['success'], isTrue);
        expect(probeChecks, greaterThanOrEqualTo(2));
        expect((wolRetryRes.json['wakeResults'] as List).first['online'], isTrue);
        expect((wolRetryRes.json['retryResults'] as List).first['status'], equals('success'));
        expect((wolRetryRes.json['retryResults'] as List).first['output'], equals('PONG'));

        // 5. RemoteAgentRpc SSRF guard & WSS TLS SHA-256 fingerprint pinning
        final ssrfRes = await rpc.executeShell(
          targetIp: '8.8.8.8',
          secret: remoteSecret,
          command: 'whoami',
        );
        expect(ssrfRes.ok, isFalse);
        expect(ssrfRes.error, contains('LAN/loopback'));

        // Spin up a WSS-enabled HostWsServer and verify pinned vs wrong-pin vs unpinned
        final Directory tlsAppData = Directory(p.join(tmp.path, 'tls_appdata'));
        final DaemonConfigManager tlsCfg = DaemonConfigManager(
          appDataDir: tlsAppData,
          nativeApi: FakeNativeApi(emitFakeFrames: false),
        )..loadOrInitialize();
        await tlsCfg.patch(<String, dynamic>{'require_tls': true});
        final HostWsServer wssServer = HostWsServer(
          configManager: tlsCfg,
          nativeApi: FakeNativeApi(emitFakeFrames: false),
          hitlManager: HitlManager(hitlSecret: tlsCfg.hitlSecret),
          selfUpdater: SelfUpdater(installDir: Directory(p.join(tmp.path, 'tls_install'))),
          memoryStore: HostMemoryStore(File(p.join(tlsAppData.path, 'mem.json'))),
          hostOverride: '127.0.0.1',
          portOverride: 0,
          enableDiscovery: false,
          enableMdns: false,
          enableTelemetryLoop: false,
          enableStreamLoop: false,
        );
        await wssServer.start();
        try {
          expect(wssServer.tlsActive, isTrue);
          final String tlsSecret = tlsCfg.current['pairing_token'].toString();
          final String goodPin = wssServer.tlsFingerprint;

          // Matching SHA-256 pin succeeds
          final wssOk = await rpc.executeShell(
            targetIp: '127.0.0.1',
            port: wssServer.boundPort,
            secret: tlsSecret,
            command: 'echo wss-pinned-ok',
            useTls: true,
            tlsFingerprint: goodPin,
          );
          expect(wssOk.ok, isTrue);
          expect(wssOk.data?['output'], contains('wss-pinned-ok'));

          // Wrong SHA-256 pin fails closed
          final wssBadPin = await rpc.executeShell(
            targetIp: '127.0.0.1',
            port: wssServer.boundPort,
            secret: tlsSecret,
            command: 'echo should-fail',
            useTls: true,
            tlsFingerprint: '0' * 64,
          );
          expect(wssBadPin.ok, isFalse);

          // Unpinned self-signed cert fails closed
          final wssUnpinned = await rpc.executeShell(
            targetIp: '127.0.0.1',
            port: wssServer.boundPort,
            secret: tlsSecret,
            command: 'echo should-fail',
            useTls: true,
          );
          expect(wssUnpinned.ok, isFalse);
        } finally {
          await wssServer.stop();
        }
      } finally {
        http.close(force: true);
        await localHttp.stop();
        await localWs.stop();
        await remoteWsCustom.stop();
        await remoteDaemon.stop();
        tmp.deleteSync(recursive: true);
      }
    });

    test('GET /api/releases/latest uses MultiMirrorReleaseFetcher ETag + TTL cache + Ed25519 verification + offline local fallback', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_rel_');
      final signer = _TestEd25519Signer.fromSeed(
        List<int>.generate(32, (int i) => i + 7),
      );

      final Map<String, dynamic> remoteManifest = <String, dynamic>{
        'schemaVersion': 2,
        'version': '0.135.0',
        'tag': 'v0.135.0',
        'channel': 'beta',
        'artifacts': <Map<String, dynamic>>[
          <String, dynamic>{
            'filename': 'AI_NetController_HostAgent_v0.135.0_win64_portable.zip',
            'kind': 'zip',
            'platform': 'windows',
            'sizeBytes': 1024,
            'sha256': 'a' * 64,
          },
        ],
      };
      final String remoteSig =
          signer.signB64(canonicalManifestBytes(remoteManifest));

      // Local fallback manifest (older v0.130.0)
      final Directory releasesDir = Directory(p.join(tmp.path, 'releases'));
      final Directory localVerDir = Directory(p.join(releasesDir.path, 'v0.130.0'))
        ..createSync(recursive: true);
      final Map<String, dynamic> localManifest = <String, dynamic>{
        'schemaVersion': 2,
        'version': '0.130.0',
        'tag': 'v0.130.0',
        'channel': 'beta',
        'artifacts': <dynamic>[],
      };
      File(p.join(localVerDir.path, 'RELEASE_MANIFEST.json'))
          .writeAsStringSync(jsonEncode(localManifest));
      File(p.join(localVerDir.path, 'RELEASE_MANIFEST.json.sig'))
          .writeAsStringSync(signer.signB64(canonicalManifestBytes(localManifest)));

      int githubHits = 0;
      bool serveBadSig = false;
      bool simulateOffline = false;
      final HttpServer mockGh = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      mockGh.listen((HttpRequest req) async {
        if (simulateOffline) {
          req.response.statusCode = 503;
          await req.response.close();
          return;
        }
        if (req.uri.path == '/releases') {
          githubHits++;
          final String? ifNoneMatch = req.headers.value('if-none-match');
          if (ifNoneMatch == '"etag-v1"') {
            req.response.statusCode = HttpStatus.notModified;
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..headers.set('ETag', '"etag-v1"')
            ..write(jsonEncode(<Map<String, dynamic>>[
              <String, dynamic>{
                'tag_name': 'v0.135.0',
                'prerelease': true,
                'body': 'Remote release notes',
                'assets': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'name': 'RELEASE_MANIFEST.json',
                    'browser_download_url':
                        'http://127.0.0.1:${mockGh.port}/RELEASE_MANIFEST.json',
                  },
                  <String, dynamic>{
                    'name': 'RELEASE_MANIFEST.json.sig',
                    'browser_download_url':
                        'http://127.0.0.1:${mockGh.port}/RELEASE_MANIFEST.json.sig',
                  },
                ],
              },
            ]));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/RELEASE_MANIFEST.json') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(remoteManifest));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/RELEASE_MANIFEST.json.sig') {
          req.response
            ..statusCode = 200
            ..write(serveBadSig ? base64Encode(List<int>.filled(64, 0)) : remoteSig);
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final Directory appData = Directory(p.join(tmp.path, 'appdata'));
      final Directory installDir = Directory(p.join(tmp.path, 'install'));
      final SelfUpdater updater = SelfUpdater(
        installDir: installDir,
        publicKeyB64: signer.pubKeyB64,
        releasesSearchDir: releasesDir,
      );
      final ReleaseCatalogService catalog = ReleaseCatalogService(
        selfUpdater: updater,
        githubReleasesApiUrl: 'http://127.0.0.1:${mockGh.port}/releases',
        gitlabReleasesApiUrl: '',
      );
      final HostDaemon daemon = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: appData,
          installDir: installDir,
          releasesDir: releasesDir,
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: false,
          enableWolScheduler: false,
        ),
        nativeApiOverride: FakeNativeApi(emitFakeFrames: false),
        releaseCatalogOverride: catalog,
      );
      await daemon.start();
      final HttpClient http = HttpClient();
      try {
        final String base = 'http://127.0.0.1:${daemon.httpServer.boundPort}';

        // 1. First fetch hits GitHub, verifies Ed25519 .sig, merges remote v0.135.0
        final r1 = await _httpJson(http, 'GET', '$base/api/releases/latest');
        expect(r1.status, equals(200));
        expect(r1.json['latestTag'], equals('v0.135.0'));
        expect(r1.json['source'], equals('github'));
        expect(r1.json['fromCache'], isFalse);
        expect(r1.json['verification']['ed25519Status'], equals('verified'));
        expect(githubHits, equals(1));

        // 2. Within TTL, returns from in-memory TTL cache without hitting GitHub
        final r2 = await _httpJson(http, 'GET', '$base/api/releases/latest');
        expect(r2.status, equals(200));
        expect(r2.json['fromCache'], isTrue);
        expect(githubHits, equals(1));

        // 3. ?refresh=1 sends If-None-Match ETag and handles 304 Not Modified
        final r3 = await _httpJson(http, 'GET', '$base/api/releases/latest?refresh=1');
        expect(r3.status, equals(200));
        expect(r3.json['fromCache'], isTrue);
        expect(r3.json['latestTag'], equals('v0.135.0'));
        expect(githubHits, equals(2));

        // 4. Tampered remote signature + fresh catalog falls back to verified local manifest
        serveBadSig = true;
        final ReleaseCatalogService badSigCatalog = ReleaseCatalogService(
          selfUpdater: updater,
          githubReleasesApiUrl: 'http://127.0.0.1:${mockGh.port}/releases',
          gitlabReleasesApiUrl: '',
        );
        final Map<String, dynamic> badSigMerged =
            await badSigCatalog.getMergedLatestRelease(forceRemote: true);
        expect(badSigMerged['source'], equals('local'));
        expect(badSigMerged['latestTag'], equals('v0.130.0'));
        expect(badSigMerged['verification']['ed25519Status'], equals('verified'));

        // 5. Offline mirror gracefully falls back to local manifest
        simulateOffline = true;
        final ReleaseCatalogService offlineCatalog = ReleaseCatalogService(
          selfUpdater: updater,
          githubReleasesApiUrl: 'http://127.0.0.1:${mockGh.port}/releases',
          gitlabReleasesApiUrl: '',
        );
        final Map<String, dynamic> offlineMerged =
            await offlineCatalog.getMergedLatestRelease(forceRemote: true);
        expect(offlineMerged['source'], equals('local'));
        expect(offlineMerged['latestTag'], equals('v0.130.0'));
        expect(offlineMerged['remoteCheckError'], isNotNull);
      } finally {
        http.close(force: true);
        await daemon.stop();
        await mockGh.close(force: true);
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
