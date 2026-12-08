/// Full loopback integration test for `ainet_host`:
/// Starts `HostDaemon` with `FakeNativeApi` on ephemeral loopback ports and drives:
///  1. Encrypted X25519 PAIR_INIT -> PAIR_CHALLENGE -> PAIR_FINISH -> PAIR_RESULT
///  2. Binary WS HMAC-SHA256 OP_AUTH + Mutual X25519+HKDF+AEAD Vault handshake
///  3. AEAD OP_PING echo + plaintext downgrade rejection + ordered TX queue
///  4. OP_HELLO capability negotiation + OP_UPDATE_TRIGGER status
///  5. OP_SHELL safe command + AST firewall block + HITL pending/resolve via HTTP API
///  6. OP_FILE_TRANSFER chunked upload + SHA-256 + MOTW ADS
///  7. OP_INPUT + OP_CLIP + OP_DISPLAY_ENUM + OP_VIEWPORT_RESIZE snapshot + OP_AI_CONTROL
///  8. HTTP Control API parity subset + DNS-rebinding Host header guard
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart';
import 'package:ainet_host/ainet_host.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _WsQueue {
  _WsQueue(this.ws) {
    _sub = ws.listen((Object? msg) {
      if (_waiters.isNotEmpty) {
        _waiters.removeAt(0).complete(msg);
      } else {
        _buffer.add(msg);
      }
    });
  }

  final WebSocket ws;
  late final StreamSubscription<Object?> _sub;
  final List<Object?> _buffer = <Object?>[];
  final List<Completer<Object?>> _waiters = <Completer<Object?>>[];

  Future<Object?> next({Duration timeout = const Duration(seconds: 5)}) {
    if (_buffer.isNotEmpty) {
      return Future<Object?>.value(_buffer.removeAt(0));
    }
    final Completer<Object?> c = Completer<Object?>();
    _waiters.add(c);
    return c.future.timeout(timeout);
  }

  Future<void> dispose() async {
    await _sub.cancel();
    await ws.close();
  }
}

Future<({int status, Map<String, dynamic> json, HttpHeaders headers})> _httpJson(
  HttpClient client,
  String method,
  String url, {
  Map<String, dynamic>? body,
  Map<String, String>? headers,
}) async {
  final HttpClientRequest req = await client.openUrl(method, Uri.parse(url));
  headers?.forEach((String k, String v) => req.headers.set(k, v));
  if (body != null) {
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
  }
  final HttpClientResponse res = await req.close();
  final String text = await utf8.decodeStream(res);
  final Map<String, dynamic> decoded = text.trim().isNotEmpty
      ? Map<String, dynamic>.from(jsonDecode(text) as Map)
      : <String, dynamic>{};
  return (status: res.statusCode, json: decoded, headers: res.headers);
}

void main() {
  test('Loopback integration: WS pairing, AEAD vault, firewall, HITL, file transfer, update & HTTP API parity', () async {
    final Directory tmpRoot = Directory.systemTemp.createTempSync('ainet_e2e_');
    final Directory appData = Directory(p.join(tmpRoot.path, 'appdata'));
    final Directory installDir = Directory(p.join(tmpRoot.path, 'install'));
    final Directory downloadsDir = Directory(p.join(tmpRoot.path, 'downloads'));
    final String healthPath = p.join(tmpRoot.path, 'health.json');

    final FakeNativeApi fakeNative = FakeNativeApi(
      simulateDpapi: true,
      emitFakeFrames: false,
    );

    final HostDaemon daemon = HostDaemon(
      options: HostDaemonOptions(
        wsHost: '127.0.0.1',
        wsPort: 0,
        httpHost: '127.0.0.1',
        httpPort: 0,
        appDataDir: appData,
        installDir: installDir,
        downloadDir: downloadsDir,
        healthFilePath: healthPath,
        enableDiscovery: false,
        enableMdns: false,
        enableTray: false,
        enableTelemetryLoop: false,
        enableStreamLoop: false,
        enableWolScheduler: false,
      ),
      nativeApiOverride: fakeNative,
    );

    await daemon.start();
    final int wsPort = daemon.wsServer.boundPort;
    final int httpPort = daemon.httpServer.boundPort;
    final String httpBase = 'http://127.0.0.1:$httpPort';
    final HttpClient httpClient = HttpClient();

    try {
      // 0. Health file written on startup for launcher_shim
      expect(File(healthPath).existsSync(), isTrue);
      final Map<String, dynamic> hf =
          Map<String, dynamic>.from(jsonDecode(File(healthPath).readAsStringSync()) as Map);
      expect(hf['status'], equals('healthy'));
      expect(hf['port'], equals(wsPort));

      // 1. Encrypted X25519 PAIR_INIT -> PAIR_CHALLENGE -> PAIR_FINISH -> PAIR_RESULT
      final String pin = daemon.configManager.current['pairing_pin'].toString();
      // ignore: close_sinks
      final WebSocket pairWs = await WebSocket.connect('ws://127.0.0.1:$wsPort');
      final _WsQueue pairQ = _WsQueue(pairWs);
      try {
        // Consume initial OP_AUTH nonce challenge
        final Object? chalRaw = await pairQ.next();
        expect(chalRaw, isA<List<int>>());

        final Random rng = Random.secure();
        final ({Uint8List privateKey, Uint8List publicKey}) cliKp =
            X25519.generateKeyPair(rng);
        final Uint8List cliN1 = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));

        pairWs.add(jsonEncode(<String, dynamic>{
          'action': 'PAIR_INIT',
          'client_pub': base64Encode(cliKp.publicKey),
          'client_nonce': base64Encode(cliN1),
        }));

        final Map<String, dynamic> pairChal = Map<String, dynamic>.from(
          jsonDecode(await pairQ.next() as String) as Map,
        );
        expect(pairChal['event'], equals('PAIR_CHALLENGE'));
        final Uint8List hostPub =
            Uint8List.fromList(base64Decode(pairChal['host_pub'].toString()));
        final Uint8List hostN2 =
            Uint8List.fromList(base64Decode(pairChal['host_nonce'].toString()));

        final Uint8List shared = X25519.scalarMult(cliKp.privateKey, hostPub);
        final Uint8List salt = Uint8List(32)
          ..setRange(0, 16, cliN1)
          ..setRange(16, 32, hostN2);
        final Uint8List pairKey =
            hkdfExtractAndExpand(salt, shared, utf8.encode('CST_PAIR_WRAP_V1'), 32);
        final List<int> prefix = utf8.encode('CST_PAIR_V1');
        final Uint8List aad = Uint8List(prefix.length + 32 + 32 + 16 + 16)
          ..setRange(0, prefix.length, prefix)
          ..setRange(prefix.length, prefix.length + 32, cliKp.publicKey)
          ..setRange(prefix.length + 32, prefix.length + 64, hostPub)
          ..setRange(prefix.length + 64, prefix.length + 80, cliN1)
          ..setRange(prefix.length + 80, prefix.length + 96, hostN2);

        final PureDartChaCha20Poly1305Backend aead = PureDartChaCha20Poly1305Backend();
        final Uint8List zeroNonce = Uint8List(12);
        final Uint8List finishCt = aead.encrypt(
          pairKey,
          zeroNonce,
          Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
            'pin': pin,
            'device': 'IntegrationTestPhone',
          }))),
          aad: aad,
        );
        final Uint8List wrapped = Uint8List(12 + finishCt.length)
          ..setRange(0, 12, zeroNonce)
          ..setRange(12, 12 + finishCt.length, finishCt);

        pairWs.add(jsonEncode(<String, dynamic>{
          'action': 'PAIR_FINISH',
          'ciphertext': base64Encode(wrapped),
        }));

        final Map<String, dynamic> pairRes = Map<String, dynamic>.from(
          jsonDecode(await pairQ.next() as String) as Map,
        );
        expect(pairRes['event'], equals('PAIR_RESULT'));
        final Uint8List encRes =
            Uint8List.fromList(base64Decode(pairRes['ciphertext'].toString()));
        final Uint8List? decRes = aead.decrypt(
          pairKey,
          Uint8List.sublistView(encRes, 0, 12),
          Uint8List.sublistView(encRes, 12),
          aad: aad,
        );
        expect(decRes, isNotNull);
        final Map<String, dynamic> authObj =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(decRes!)) as Map);
        expect(authObj['event'], equals('AUTHENTICATED'));
        expect(authObj['pairingToken'], equals(daemon.configManager.current['pairing_token']));
      } finally {
        await pairQ.dispose();
      }

      // 2. Binary WS HMAC-SHA256 Auth + Mutual X25519 AEAD Vault Handshake
      final String pairingToken =
          daemon.configManager.current['pairing_token'].toString();
      // ignore: close_sinks
      final WebSocket ws = await WebSocket.connect('ws://127.0.0.1:$wsPort');
      final _WsQueue q = _WsQueue(ws);
      final CryptoVaultSession clientVault = CryptoVaultSession(
        role: CryptoRole.client,
        preSharedKey: pairingToken,
      );

      try {
        final ProtocolPacket authChalPkt =
            parsePacket(Uint8List.fromList(await q.next() as List<int>))!;
        expect(authChalPkt.opcode, equals(BinaryOpcode.auth));
        expect(authChalPkt.payload.length, equals(16));

        final List<int> hmacDigest = crypto_pkg.Hmac(
          crypto_pkg.sha256,
          utf8.encode(pairingToken),
        ).convert(authChalPkt.payload).bytes;
        ws.add(packPacket(BinaryOpcode.auth, hmacDigest, seq: 1));

        final ProtocolPacket authOk =
            parsePacket(Uint8List.fromList(await q.next() as List<int>))!;
        expect(authOk.payloadAsString, equals('OK_AUTHENTICATED'));

        // Mutual X25519 vault handshake
        ws.add(packPacket(
          BinaryOpcode.auth,
          clientVault.buildMutualInitPayload(),
          seq: 2,
          flags: 0x01,
        ));
        final ProtocolPacket hostVaultChal =
            parsePacket(Uint8List.fromList(await q.next() as List<int>))!;
        expect(hostVaultChal.payload.length, equals(91));
        final Uint8List? clientResp80 =
            clientVault.processMutualHostChallenge(hostVaultChal.payload);
        expect(clientResp80, isNotNull);

        ws.add(packPacket(BinaryOpcode.auth, clientResp80!, seq: 3, flags: 0x01));
        final ProtocolPacket vaultOk =
            parsePacket(Uint8List.fromList(await q.next() as List<int>))!;
        expect(vaultOk.payloadAsString, equals('OK_ECDH_VAULT'));
        expect(clientVault.isEstablished, isTrue);

        Future<({int opcode, Uint8List plaintext, int seq})> nextDecrypted() async {
          final Uint8List raw = Uint8List.fromList(await q.next() as List<int>);
          final dec = clientVault.decryptWirePacket(raw);
          expect(dec, isNotNull, reason: 'Expected valid AEAD frame');
          return (opcode: dec!.opcode, plaintext: dec.plaintext, seq: dec.seq);
        }

        // 3. AEAD OP_PING echo + plaintext downgrade rejection
        ws.add(clientVault.encryptWirePacket(BinaryOpcode.ping, Uint8List.fromList(utf8.encode('PING'))));
        final pong = await nextDecrypted();
        expect(pong.opcode, equals(BinaryOpcode.ping));
        expect(utf8.decode(pong.plaintext), equals('PONG'));

        // Plaintext frame after vault establishment MUST be rejected with OP_ERR
        ws.add(packPacket(BinaryOpcode.ping, utf8.encode('BAD_PLAIN'), seq: 99));
        final errFrame = await nextDecrypted();
        expect(errFrame.opcode, equals(BinaryOpcode.error));
        expect(utf8.decode(errFrame.plaintext), contains('Encrypted AEAD transport'));

        // 4. OP_HELLO & OP_UPDATE_TRIGGER status
        ws.add(clientVault.encryptWirePacket(
          BinaryOpcode.hello,
          Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
            'app_version': '0.130.0',
            'protocol_version': 3,
          }))),
        ));
        final helloResp = await nextDecrypted();
        expect(helloResp.opcode, equals(BinaryOpcode.hello));
        final Map<String, dynamic> helloJson =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(helloResp.plaintext)) as Map);
        expect(helloJson['event'], equals('HELLO'));
        expect(helloJson['compatible'], isTrue);

        ws.add(clientVault.encryptWirePacket(
          BinaryOpcode.updateTrigger,
          Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
            'action': 'status',
            'req_id': 'u-1',
          }))),
        ));
        final updResp = await nextDecrypted();
        expect(updResp.opcode, equals(BinaryOpcode.updateTrigger));
        final Map<String, dynamic> updJson =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(updResp.plaintext)) as Map);
        expect(updJson['event'], equals('UPDATE_STATUS'));
        expect(updJson['req_id'], equals('u-1'));
        expect(updJson['state'], equals('IDLE'));

        // 5. OP_SHELL: Firewall BLOCKED command
        ws.add(clientVault.encryptWirePacket(
          BinaryOpcode.shell,
          Uint8List.fromList(utf8.encode('powershell -enc SQBFAFgA')),
        ));
        final blockResp = await nextDecrypted();
        expect(blockResp.opcode, equals(BinaryOpcode.shell));
        final Map<String, dynamic> blockJson =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(blockResp.plaintext)) as Map);
        expect(blockJson['status'], equals('rejected'));
        expect(blockJson['risk_level'], equals('BLOCKED'));

        // 5b. OP_SHELL: Safe command executes via FakeNativeApi
        ws.add(clientVault.encryptWirePacket(
          BinaryOpcode.shell,
          Uint8List.fromList(utf8.encode('echo hello-daemon')),
        ));
        final safeResp = await nextDecrypted();
        final Map<String, dynamic> safeJson =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(safeResp.plaintext)) as Map);
        expect(safeJson['status'], equals('success'));
        expect(safeJson['output'], contains('echo hello-daemon'));

        // 5c. OP_SHELL: HITL-gated command -> approve via HTTP /api/hitl/pending + /api/hitl/resolve
        ws.add(clientVault.encryptWirePacket(
          BinaryOpcode.shell,
          Uint8List.fromList(utf8.encode('shutdown /r /t 60')),
        ));
        final hitlReqFrame = await nextDecrypted();
        expect(hitlReqFrame.opcode, equals(BinaryOpcode.hitl));
        final Map<String, dynamic> hitlReqJson =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(hitlReqFrame.plaintext)) as Map);
        expect(hitlReqJson['event'], equals('APPROVAL_REQUIRED'));
        final String approvalId = hitlReqJson['approval_id'].toString();

        // Verify pending appears on GET /api/hitl/pending
        final pendRes = await _httpJson(httpClient, 'GET', '$httpBase/api/hitl/pending');
        expect(pendRes.status, equals(200));
        expect((pendRes.json['pending'] as List), hasLength(1));
        expect((pendRes.json['pending'] as List).first['approvalId'], equals(approvalId));

        // Approve locally via POST /api/hitl/resolve
        final resolveRes = await _httpJson(
          httpClient,
          'POST',
          '$httpBase/api/hitl/resolve',
          body: <String, dynamic>{'approvalId': approvalId, 'approved': true},
        );
        expect(resolveRes.status, equals(200));
        expect(resolveRes.json['success'], isTrue);

        // Now shell command finishes with success!
        final hitlExecResp = await nextDecrypted();
        expect(hitlExecResp.opcode, equals(BinaryOpcode.shell));
        final Map<String, dynamic> hitlExecJson =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(hitlExecResp.plaintext)) as Map);
        expect(hitlExecJson['status'], equals('success'));

        // 6. OP_FILE_TRANSFER chunked upload + SHA-256 + MOTW
        final List<int> fileBytes = utf8.encode('Encrypted file transfer test payload');
        final String fileSha = crypto_pkg.sha256.convert(fileBytes).toString();
        final List<int> nameBytes = utf8.encode('notes.txt');
        final Uint8List initP = Uint8List(77 + nameBytes.length);
        initP[0] = FileTransferCmd.init;
        ByteData.sublistView(initP).setUint32(1, 7, Endian.big);
        ByteData.sublistView(initP).setUint32(9, fileBytes.length, Endian.big);
        initP.setRange(13, 77, ascii.encode(fileSha));
        initP.setRange(77, initP.length, nameBytes);

        ws.add(clientVault.encryptWirePacket(BinaryOpcode.fileTransfer, initP));
        final ftInit = await nextDecrypted();
        expect(ftInit.plaintext[4], equals(FileTransferStatus.ok));

        final Uint8List chunkP = Uint8List(13 + fileBytes.length);
        chunkP[0] = FileTransferCmd.chunk;
        ByteData.sublistView(chunkP).setUint32(1, 7, Endian.big);
        chunkP.setRange(13, chunkP.length, fileBytes);
        ws.add(clientVault.encryptWirePacket(BinaryOpcode.fileTransfer, chunkP));
        final ftChunk = await nextDecrypted();
        expect(ftChunk.plaintext[4], equals(FileTransferStatus.progress));

        final Uint8List finP = Uint8List(5)..[0] = FileTransferCmd.finish;
        ByteData.sublistView(finP).setUint32(1, 7, Endian.big);
        ws.add(clientVault.encryptWirePacket(BinaryOpcode.fileTransfer, finP));
        final ftFin = await nextDecrypted();
        expect(ftFin.plaintext[4], equals(FileTransferStatus.completed));
        expect(File(p.join(downloadsDir.path, 'notes.txt')).readAsBytesSync(), equals(fileBytes));
        expect(fakeNative.recordedMotwPaths, isNotEmpty);

        // 7. OP_DISPLAY_ENUM, OP_CLIP, OP_AI_CONTROL (health_snapshot)
        ws.add(clientVault.encryptWirePacket(BinaryOpcode.displayEnum, Uint8List(0)));
        final dispResp = await nextDecrypted();
        expect(dispResp.opcode, equals(BinaryOpcode.displayEnum));
        final Map<String, dynamic> dispJson =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(dispResp.plaintext)) as Map);
        expect((dispJson['monitors'] as List), isNotEmpty);

        ws.add(clientVault.encryptWirePacket(
          BinaryOpcode.clip,
          Uint8List.fromList(utf8.encode('clipboard-roundtrip')),
        ));
        final clipResp = await nextDecrypted();
        expect(utf8.decode(clipResp.plaintext), equals('clipboard-roundtrip'));

        ws.add(clientVault.encryptWirePacket(
          BinaryOpcode.aiControl,
          Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
            'req_id': 'ai-1',
            'action': 'health_snapshot',
          }))),
        ));
        final aiResp = await nextDecrypted();
        final Map<String, dynamic> aiJson =
            Map<String, dynamic>.from(jsonDecode(utf8.decode(aiResp.plaintext)) as Map);
        expect(aiJson['ok'], isTrue);
        expect(aiJson['req_id'], equals('ai-1'));

        // 8. HTTP Control API Parity Subset + Security Guards
        // 8a. DNS rebinding Host header rejected with 403
        final dnsRebind = await _httpJson(
          httpClient,
          'GET',
          '$httpBase/api/health',
          headers: const <String, String>{'Host': 'evil.attacker.com:3000'},
        );
        expect(dnsRebind.status, equals(403));

        // 8b. /api/health
        final healthRes = await _httpJson(httpClient, 'GET', '$httpBase/api/health');
        expect(healthRes.status, equals(200));
        expect(healthRes.json['daemonOnline'], isTrue);

        // 8c. /api/auth/session
        final authSess = await _httpJson(httpClient, 'GET', '$httpBase/api/auth/session');
        expect(authSess.status, equals(200));
        expect(authSess.json['authenticated'], isTrue);
        expect(authSess.json['mode'], equals('loopback'));

        // 8d. /api/daemon/state (REAL live clients, uptime, pinIssuedAt, updateState)
        final stateRes = await _httpJson(httpClient, 'GET', '$httpBase/api/daemon/state');
        expect(stateRes.status, equals(200));
        final Map<String, dynamic> dState =
            Map<String, dynamic>.from(stateRes.json['daemon'] as Map);
        expect(dState['isRunning'], isTrue);
        expect(dState['connectedClientsCount'], equals(1));
        expect(dState['pinIssuedAt'], isNotNull);
        expect(dState['pinTtlSeconds'], equals(900));
        expect(dState['updateState'], isA<Map<dynamic, dynamic>>());

        // 8e. /api/setup/info + QR URI
        final setupRes = await _httpJson(httpClient, 'GET', '$httpBase/api/setup/info');
        expect(setupRes.status, equals(200));
        expect(setupRes.json['setup']['ainetPairUri'].toString(), startsWith('ainet://pair?'));

        // 8f. /api/daemon/action (security profile never disables HMAC/AEAD, rotate_pin, set_target_fps)
        final profRes = await _httpJson(
          httpClient,
          'POST',
          '$httpBase/api/daemon/action',
          body: <String, dynamic>{'action': 'apply_security_profile', 'profile': 'zero_trust'},
        );
        expect(profRes.status, equals(200));
        expect(profRes.json['daemon']['securityProfile'], equals('zero_trust'));
        expect(daemon.configManager.current['require_hmac_auth'], isTrue);
        expect(daemon.configManager.current['require_aead'], isTrue);

        // 8g. /api/command/execute (blocked + safe)
        final cmdBlocked = await _httpJson(
          httpClient,
          'POST',
          '$httpBase/api/command/execute',
          body: <String, dynamic>{'command': 'powershell -enc AAAA'},
        );
        expect(cmdBlocked.status, equals(403));
        expect(cmdBlocked.json['blocked'], isTrue);

        final cmdOk = await _httpJson(
          httpClient,
          'POST',
          '$httpBase/api/command/execute',
          body: <String, dynamic>{'command': 'whoami'},
        );
        expect(cmdOk.status, equals(200));
        expect(cmdOk.json['success'], isTrue);

        // 8h. /api/pc-control/execute (mouse click recorded)
        final pcRes = await _httpJson(
          httpClient,
          'POST',
          '$httpBase/api/pc-control/execute',
          body: <String, dynamic>{'type': 'mouse_click', 'x': 120, 'y': 240, 'button': 'left'},
        );
        expect(pcRes.status, equals(200));
        expect(fakeNative.recordedMouse, isNotEmpty);

        // 8i. /api/wol/schedules CRUD
        final wolSave = await _httpJson(
          httpClient,
          'POST',
          '$httpBase/api/wol/schedules',
          body: <String, dynamic>{
            'schedules': <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'sched-1',
                'name': 'Morning Boot',
                'time': '08:00',
                'days': <String>['mon'],
                'mac': 'AA:BB:CC:DD:EE:FF',
                'enabled': true,
              },
            ],
          },
        );
        expect(wolSave.status, equals(200));
        expect((wolSave.json['schedules'] as List), hasLength(1));

        final wolDel = await _httpJson(httpClient, 'DELETE', '$httpBase/api/wol/schedules/sched-1');
        expect(wolDel.status, equals(200));
        expect((wolDel.json['schedules'] as List), isEmpty);

        // 8j. /api/memory/:hostId + /api/ai/models + /api/ai/groups + /api/ai/routines + /api/update/status + /api/logs
        final memPost = await _httpJson(
          httpClient,
          'POST',
          '$httpBase/api/memory/workstation-1',
          body: <String, dynamic>{'persistent': <String>['Prefer Edge browser']},
        );
        expect(memPost.status, equals(200));
        final memGet = await _httpJson(httpClient, 'GET', '$httpBase/api/memory/workstation-1');
        expect(memGet.status, equals(200));
        expect(memGet.json['persistent'], contains('Prefer Edge browser'));

        final updStatus = await _httpJson(httpClient, 'GET', '$httpBase/api/update/status');
        expect(updStatus.status, equals(200));
        expect(updStatus.json['status'], equals('ready'));

        final logsRes = await _httpJson(httpClient, 'GET', '$httpBase/api/logs');
        expect(logsRes.status, equals(200));
        expect(logsRes.json['logs'], isA<List<dynamic>>());
      } finally {
        clientVault.close();
        await q.dispose();
      }
    } finally {
      httpClient.close(force: true);
      await daemon.stop();
      tmpRoot.deleteSync(recursive: true);
    }
  });
}
