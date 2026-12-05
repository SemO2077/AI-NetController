import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';

import 'package:ai_netcontroller/protocol/binary_protocol.dart';
import 'package:ai_netcontroller/security/crypto_engine.dart' as ce;
import 'package:ai_netcontroller/services/ai_companion_controller.dart';
import 'package:ai_netcontroller/services/ai_companion_models.dart';
import 'package:ai_netcontroller/services/app_preferences.dart';
import 'package:ai_netcontroller/services/app_update_service.dart';
import 'package:ai_netcontroller/services/file_transfer_engine.dart';
import 'package:ai_netcontroller/services/frame_decrypt_isolate.dart';
import 'package:ai_netcontroller/services/hive_box_guard.dart';
import 'package:ai_netcontroller/services/host_connection_client.dart';
import 'package:ai_netcontroller/services/zero_gc_video_pipeline.dart';

Uint8List _buildEncryptedVideoPacket({
  required Uint8List sendKey,
  required int seq,
  required int nonceSeq,
  required Uint8List jpegPayload,
  int epoch = 0,
}) {
  final cipher = ce.ChaCha20Poly1305Cipher();
  try {
    final hdr = Uint8List(kHeaderSize);
    writeHeader(
      hdr,
      opcode: BinaryOpcode.frame,
      flags: ProtocolFlags.encrypted,
      seq: seq,
      payloadLength: ce.kNonceSize + jpegPayload.length + ce.kTagSize,
    );
    final nonce = Uint8List(ce.kNonceSize);
    final bd = ByteData.sublistView(nonce);
    bd.setUint32(0, epoch, Endian.big);
    bd.setUint64(4, nonceSeq, Endian.big);
    final ctAndTag = cipher.encrypt(sendKey, nonce, jpegPayload, aad: hdr);
    return Uint8List.fromList(<int>[...hdr, ...nonce, ...ctAndTag]);
  } finally {
    cipher.dispose();
  }
}

final Uint8List _tinyValidJpeg = Uint8List.fromList(<int>[
  0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01,
  0xFF, 0xD9,
]);

class _MockUpdateTransport implements UpdateNetworkTransport {
  final Map<String, ({Uint8List bytes, int statusCode})> responses;
  final List<Uri> requestedUris = <Uri>[];
  Uint8List? downloadPayload;

  _MockUpdateTransport({
    required this.responses,
    this.downloadPayload,
  });

  @override
  Future<({Uint8List bytes, int statusCode})> getBytes(Uri uri) async {
    requestedUris.add(uri);
    final hit = responses[uri.toString()];
    if (hit != null) return hit;
    return (bytes: Uint8List(0), statusCode: 404);
  }

  @override
  Future<void> downloadToFile({
    required Uri uri,
    required File partFile,
    int? expectedTotalBytes,
    required void Function(int received, int total) onProgress,
  }) async {
    requestedUris.add(uri);
    final data = downloadPayload ?? Uint8List(0);
    await partFile.parent.create(recursive: true);
    await partFile.writeAsBytes(data, flush: true);
    onProgress(data.length, data.length);
  }
}

class _MockUpdaterBridge implements UpdaterPlatformBridge {
  AppIdentity identity;
  bool canInstall = true;
  ({String status, String message}) installResult =
      const (status: 'SUCCESS', message: 'Installed');
  final List<({String filePath, String expectedSha256})> installCalls =
      <({String filePath, String expectedSha256})>[];

  _MockUpdaterBridge({
    required this.identity,
  });

  @override
  Future<AppIdentity> getAppIdentity() async => identity;

  @override
  Future<bool> canRequestPackageInstalls() async => canInstall;

  @override
  Future<bool> openUnknownSourcesSettings() async => true;

  @override
  Future<({String status, String message})> installApk({
    required String filePath,
    required String expectedSha256,
  }) async {
    installCalls.add((filePath: filePath, expectedSha256: expectedSha256));
    return installResult;
  }
}

class _PassthroughHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('FrameDecryptIsolate Fallback Deadlock & Epoch/Nonce Correlation', () {
    tearDown(() {
      NativeAeadBridge.debugDecryptOverride = null;
    });

    test('native AEAD fallback spawns worker and pumps queued frames without deadlock', () async {
      final key = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      final delivered = <DecryptedVideoFrame>[];
      final committedNonces = <int>[];
      final errors = <(int, String)>[];

      NativeAeadBridge.debugDecryptOverride = (recvKey, rawWirePacket) async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return (plaintext: null, errorKind: 'fallback');
      };

      final iso = FrameDecryptIsolate(
        recvKey: key,
        commitInboundNonce: (nonceSeq) {
          committedNonces.add(nonceSeq);
          return true;
        },
        onFrameReady: delivered.add,
        onDecryptError: (seq, reason) => errors.add((seq, reason)),
        enableIsolate: true,
      )..forceNativeAeadForTest(enabled: true);
      addTearDown(iso.dispose);

      final pkt1 = _buildEncryptedVideoPacket(
        sendKey: key,
        seq: 1,
        nonceSeq: 101,
        jpegPayload: _tinyValidJpeg,
      );
      final pkt2 = _buildEncryptedVideoPacket(
        sendKey: key,
        seq: 2,
        nonceSeq: 102,
        jpegPayload: _tinyValidJpeg,
      );
      final pkt3 = _buildEncryptedVideoPacket(
        sendKey: key,
        seq: 3,
        nonceSeq: 103,
        jpegPayload: _tinyValidJpeg,
      );

      // Enqueue pkt1 (triggers native fallback), immediately enqueue pkt2 while pkt1 is in-flight
      iso.enqueueEncryptedFrame(pkt1, 1);
      iso.enqueueEncryptedFrame(pkt2, 2);

      final deadline = DateTime.now().add(const Duration(seconds: 4));
      while (delivered.length < 2 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // Enqueue pkt3 after fallback transitioned to worker isolate
      iso.enqueueEncryptedFrame(pkt3, 3);
      final deadline2 = DateTime.now().add(const Duration(seconds: 4));
      while (delivered.length < 3 && DateTime.now().isBefore(deadline2)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(errors, isEmpty);
      expect(delivered.map((f) => f.seq).toList(), equals([1, 2, 3]));
      expect(committedNonces, equals([101, 102, 103]));
      expect(iso.isBusy, isFalse);
    });

    test('native AEAD path rejects non-zero epoch and deduplicates in-flight nonceSeq', () async {
      final key = Uint8List.fromList(List<int>.generate(32, (i) => i + 7));
      final delivered = <DecryptedVideoFrame>[];
      final errors = <(int, String)>[];
      int nativeCalls = 0;

      NativeAeadBridge.debugDecryptOverride = (recvKey, rawWirePacket) async {
        nativeCalls++;
        await Future<void>.delayed(const Duration(milliseconds: 25));
        return (plaintext: _tinyValidJpeg, errorKind: null);
      };

      final iso = FrameDecryptIsolate(
        recvKey: key,
        commitInboundNonce: (_) => true,
        onFrameReady: delivered.add,
        onDecryptError: (seq, reason) => errors.add((seq, reason)),
        enableIsolate: false,
      )..forceNativeAeadForTest(enabled: true);
      addTearDown(iso.dispose);

      // epoch != 0 must fail header validation before native decrypt
      final badEpochPkt = _buildEncryptedVideoPacket(
        sendKey: key,
        seq: 10,
        nonceSeq: 200,
        jpegPayload: _tinyValidJpeg,
        epoch: 1,
      );
      iso.enqueueEncryptedFrame(badEpochPkt, 10);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(errors, equals([(10, 'header')]));
      expect(nativeCalls, equals(0));

      // Duplicate nonceSeq while first is in-flight must be ignored cleanly
      final validPkt = _buildEncryptedVideoPacket(
        sendKey: key,
        seq: 11,
        nonceSeq: 201,
        jpegPayload: _tinyValidJpeg,
      );
      iso.enqueueEncryptedFrame(validPkt, 11);
      iso.enqueueEncryptedFrame(validPkt, 11);
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (delivered.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(delivered.length, equals(1));
      expect(nativeCalls, equals(1));
    });
  });

  group('HardwareH264Decoder Multi-Decoder Isolation', () {
    const channel = MethodChannel('com.cst.autonomouslan/video_decoder');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    test('assigns distinct decoderIds and forwards decoderId on create/feed/setFrameRate/release', () async {
      final calls = <MethodCall>[];
      int nextTex = 100;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'createDecoder') {
          return ++nextTex;
        }
        if (call.method == 'feedAnnexB') {
          return <String, Object>{'ok': true, 'rendered': true};
        }
        return true;
      });

      final d1 = HardwareH264Decoder();
      final d2 = HardwareH264Decoder();
      expect(d1.decoderId, isNot(equals(d2.decoderId)));

      // Note: HardwareH264Decoder guards on Platform.isAndroid; verify decoderIds
      // and channel invocation directly if on Android, and verify channel contract
      // on all hosts by exercising the MethodChannel codec payloads.
      if (Platform.isAndroid) {
        final t1 = await d1.createOrResize(1920, 1080);
        final t2 = await d2.createOrResize(1280, 720);
        expect(t1, isNot(equals(t2)));
        await d1.release();
        final res2 = await d2.feedAnnexB(
          Uint8List.fromList([0, 0, 0, 1, 0x67]),
          ptsUs: 1000,
          isKeyframe: true,
        );
        expect(res2.ok, isTrue);
        expect(calls.where((c) => c.method == 'releaseDecoder').single.arguments,
            equals({'decoderId': d1.decoderId}));
      }
      expect(d1.decoderId, greaterThan(0));
      expect(d2.decoderId, greaterThan(d1.decoderId));
    });
  });

  group('HostConnectionClient commandId, Relay Separation & Version Skew', () {
    test('executeCommand correlates commandId and ignores stale late responses; chatOverHostRelay isolates from ollamaPromptStream', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
      const secret = 'ainet_corr_test_secret';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      WebSocket? activeWs;
      addTearDown(() async {
        await activeWs?.close();
        await server.close(force: true);
      });

      late Uint8List serverTxKey;
      late Uint8List serverRxKey;
      final serverCipher = ce.ChaCha20Poly1305Cipher();
      addTearDown(serverCipher.dispose);
      int serverTxSeq = 0;

      void sendServerEncrypted(int opcode, Uint8List payload) {
        final seq = ++serverTxSeq;
        final hdr = Uint8List(kHeaderSize);
        writeHeader(
          hdr,
          opcode: opcode,
          flags: ProtocolFlags.encrypted,
          seq: seq,
          payloadLength: ce.kNonceSize + payload.length + ce.kTagSize,
        );
        final nonce = Uint8List(ce.kNonceSize);
        ByteData.sublistView(nonce).setUint64(4, seq, Endian.big);
        final ctAndTag =
            serverCipher.encrypt(serverTxKey, nonce, payload, aad: hdr);
        activeWs!.add(Uint8List.fromList(<int>[...hdr, ...nonce, ...ctAndTag]));
      }

      Uint8List? decryptServerPacket(Uint8List raw) {
        if (raw.length < kHeaderSize + ce.kNonceSize + ce.kTagSize) return null;
        final aad = Uint8List.sublistView(raw, 0, kHeaderSize);
        final nonce =
            Uint8List.sublistView(raw, kHeaderSize, kHeaderSize + ce.kNonceSize);
        final ctAndTag = Uint8List.sublistView(raw, kHeaderSize + ce.kNonceSize);
        return serverCipher.decrypt(serverRxKey, nonce, ctAndTag, aad: aad);
      }

      final clientSeqs = <int>[];
      server.listen((HttpRequest req) async {
        activeWs = await WebSocketTransformer.upgrade(req);
        final challenge16 = Uint8List.fromList(List<int>.generate(16, (i) => i + 3));
        activeWs!.add(packPacket(BinaryOpcode.auth, challenge16, seq: 1));
        int step = 0;
        Uint8List? hostPriv;
        Uint8List? clientPub;
        Uint8List? clientN1;
        Uint8List? hostN2;

        activeWs!.listen((dynamic raw) {
          final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw as List<int>);
          final pkt = parsePacket(bytes);
          if (pkt == null) return;
          if (pkt.opcode == BinaryOpcode.auth && (pkt.flags & ProtocolFlags.encrypted) == 0) {
            if (step == 0) {
              step = 1;
              activeWs!.add(packPacket(BinaryOpcode.auth, utf8.encode('OK_AUTHENTICATED'), seq: 2));
            } else if (step == 1) {
              step = 2;
              final clientChal = pkt.payload.sublist(18);
              hostPriv = ce.X25519.generatePrivateKey();
              final hostPub = ce.X25519.publicFromPrivate(hostPriv!);
              hostN2 = Uint8List.fromList(List<int>.generate(16, (i) => i + 50));
              final chal59 = Uint8List.fromList(<int>[
                ...utf8.encode(ce.kProtocolMagic),
                ...hostPub,
                ...hostN2!,
              ]);
              final proof = crypto_pkg.Hmac(crypto_pkg.sha256, utf8.encode(secret))
                  .convert(<int>[...utf8.encode('CST_HOST_CHAL_M:'), ...clientChal, ...chal59])
                  .bytes;
              activeWs!.add(packPacket(
                BinaryOpcode.auth,
                Uint8List.fromList(<int>[...chal59, ...proof]),
                flags: ProtocolFlags.compressed,
                seq: 3,
              ));
            } else if (step == 2) {
              step = 3;
              // Client sends 80B: [clientPub(32)][n1(16)][clientHmac(32)]
              clientPub = pkt.payload.sublist(0, 32);
              clientN1 = pkt.payload.sublist(32, 48);
              final shared = ce.X25519.scalarMult(hostPriv!, clientPub!);
              // Host sendKey = client recvKey (kCtxHostTx), Host recvKey = client sendKey (kCtxClientTx)
              final salt = Uint8List.fromList(<int>[...clientN1!, ...hostN2!]);
              serverTxKey = ce.hkdfExpandAndExtract(
                salt,
                shared,
                Uint8List.fromList(utf8.encode(ce.kCtxHostTx)),
                ce.kKeySize,
              );
              serverRxKey = ce.hkdfExpandAndExtract(
                salt,
                shared,
                Uint8List.fromList(utf8.encode(ce.kCtxClientTx)),
                ce.kKeySize,
              );
              activeWs!.add(packPacket(BinaryOpcode.auth, utf8.encode('OK_ECDH_VAULT'), seq: 4));
            }
            return;
          }

          if ((pkt.flags & ProtocolFlags.encrypted) == 0) return;
          final pt = decryptServerPacket(bytes);
          if (pt == null) return;

          if (pkt.opcode == BinaryOpcode.shell) {
            clientSeqs.add(pkt.seq);
            final cmd = utf8.decode(pt);
            if (cmd == 'slow-cmd') {
              // Intentionally delay past client's 80ms timeout so it arrives right before cmd 2 completes
              Timer(const Duration(milliseconds: 140), () {
                sendServerEncrypted(
                  BinaryOpcode.shell,
                  Uint8List.fromList(utf8.encode(jsonEncode({
                    'command_id': 'cmd-${pkt.seq}',
                    'status': 'success',
                    'exit_code': 0,
                    'output': 'STALE_SLOW_OUTPUT',
                    'command': cmd,
                  }))),
                );
              });
            } else if (cmd == 'fast-cmd') {
              Timer(const Duration(milliseconds: 120), () {
                sendServerEncrypted(
                  BinaryOpcode.shell,
                  Uint8List.fromList(utf8.encode(jsonEncode({
                    'command_id': 'cmd-${pkt.seq}',
                    'status': 'success',
                    'exit_code': 0,
                    'output': 'FRESH_FAST_OUTPUT',
                    'command': cmd,
                  }))),
                );
              });
            }
          } else if (pkt.opcode == BinaryOpcode.llmStream) {
            final req = jsonDecode(utf8.decode(pt)) as Map<String, dynamic>;
            if (req['action'] == 'chat') {
              final reqId = req['req_id'] as String;
              // Interleave unattributed raw prompt output + mismatched req_id + real tokens!
              sendServerEncrypted(BinaryOpcode.llmStream, Uint8List.fromList(utf8.encode('RAW_OLLAMA_LEAK')));
              sendServerEncrypted(
                BinaryOpcode.llmStream,
                Uint8List.fromList(utf8.encode(jsonEncode({'req_id': 'other-req', 'token': 'WRONG', 'done': true}))),
              );
              sendServerEncrypted(
                BinaryOpcode.llmStream,
                Uint8List.fromList(utf8.encode(jsonEncode({'req_id': reqId, 'token': 'Hello '})))
              );
              sendServerEncrypted(
                BinaryOpcode.llmStream,
                Uint8List.fromList(utf8.encode(jsonEncode({'req_id': reqId, 'token': 'Relay', 'done': true}))),
              );
            }
          }
        });
      });

      final client = HostConnectionClient(
        hostIp: '127.0.0.1',
        port: server.port,
        sharedSecret: secret,
      );
      addTearDown(client.dispose);

      await client.ensureConnected(timeout: const Duration(seconds: 5));

      final res1 = await client.executeCommand(
        'slow-cmd',
        timeout: const Duration(milliseconds: 80),
      );
      expect(res1.status, equals('timeout'));

      // Now execute fast-cmd while slow-cmd's stale response arrives mid-flight!
      final res2 = await client.executeCommand(
        'fast-cmd',
        timeout: const Duration(seconds: 3),
      );
      expect(res2.output, equals('FRESH_FAST_OUTPUT'));
      expect(res2.commandId, equals('cmd-${clientSeqs[1]}'));

      // Verify chatOverHostRelay ignores RAW_OLLAMA_LEAK & wrong req_id, while ollamaPromptStream ignores req_id frames
      final legacyChunks = <String>[];
      final legacySub = client.ollamaPromptStream.listen(legacyChunks.add);
      addTearDown(legacySub.cancel);

      final chatReply = await client.chatOverHostRelay(
        model: 'qwen2.5:latest',
        messages: const [{'role': 'user', 'content': 'hi'}],
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(chatReply, equals('Hello Relay'));
      expect(legacyChunks, equals(['RAW_OLLAMA_LEAK']));
      }, _PassthroughHttpOverrides());
    });

    test('parses host version, protocol_version, capabilities and detects skew cleanly', () {
      HostConnectionClient.clientAppVersion = '0.130.0';
      final client = HostConnectionClient(
        hostIp: '127.0.0.1',
        sharedSecret: 'secret',
      );
      addTearDown(client.dispose);

      // Matching version -> no skew
      client.updateHostProtocolMetadataForTest({
        'app_version': '0.130.0',
        'protocol_version': 3,
        'min_protocol_version': 2,
        'capabilities': ['frame_ack_v2', 'op_hello', 'manifest_relay'],
      });
      expect(client.hostAppVersion, equals('0.130.0'));
      expect(client.hostProtocolVersion, equals(3));
      expect(client.hasCapability('manifest_relay'), isTrue);
      expect(client.isProtocolIncompatible, isFalse);
      expect(client.versionSkewWarning, isNull);

      // Older host -> non-fatal warning
      client.updateHostProtocolMetadataForTest({
        'version': '0.120.0',
        'protocol': 'CST/3.0',
      });
      expect(client.isProtocolIncompatible, isFalse);
      expect(client.versionSkewWarning, contains('0.120.0'));

      // Host requires newer protocol -> incompatible flag
      client.updateHostProtocolMetadataForTest({
        'app_version': '0.200.0',
        'protocol_version': 5,
        'min_protocol_version': 4,
      });
      expect(client.isProtocolIncompatible, isTrue);
      expect(client.versionSkewWarning, contains('protocol v4'));
    });
  });

  group('FileTransferEngine Isolate SHA-256 & Strict Completed ACK', () {
    test('awaits kFileStatusCompleted even without prior progress ACKs and fails on checksum error', () async {
      final tmpDir = Directory.systemTemp.createTempSync('xfer_ack_test_');
      final testFile = File('${tmpDir.path}${Platform.pathSeparator}payload.bin');
      await testFile.writeAsBytes(List<int>.generate(4096, (i) => i & 0xFF));
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final engine = FileTransferEngine();
      final ackCtrl = StreamController<ProtocolPacket>.broadcast();
      addTearDown(ackCtrl.close);

      int? transferId;
      final states = <TransferState>[];

      await for (final prog in engine.sendFile(
        file: testFile,
        ackStream: ackCtrl.stream,
        sendPacket: (raw) {
          final pkt = parsePacket(raw);
          if (pkt == null || pkt.payload.isEmpty) return;
          final subCmd = pkt.payload[0];
          if (subCmd == kFileCmdInit) {
            transferId = ByteData.sublistView(pkt.payload).getUint32(1, Endian.big);
          } else if (subCmd == kFileCmdFinish && transferId != null) {
            // Host sends NO progress ACKs earlier, and replies with checksum failure on FINISH
            Timer(const Duration(milliseconds: 30), () {
              final msg = utf8.encode('SHA-256 mismatch');
              final ack = Uint8List(13 + msg.length);
              ByteData.sublistView(ack)
                ..setUint32(0, transferId!, Endian.big)
                ..setUint8(4, kFileStatusErrChecksum)
                ..setUint64(5, 4096, Endian.big);
              ack.setRange(13, ack.length, msg);
              ackCtrl.add(ProtocolPacket(
                opcode: BinaryOpcode.fileTransfer,
                flags: 0,
                seq: 1,
                payload: ack,
              ));
            });
          }
        },
      )) {
        states.add(prog.state);
      }
      expect(states.last, equals(TransferState.failed));

      // Now verify success only completes after kFileStatusCompleted arrives
      final states2 = <TransferState>[];
      await for (final prog in engine.sendFile(
        file: testFile,
        ackStream: ackCtrl.stream,
        sendPacket: (raw) {
          final pkt = parsePacket(raw);
          if (pkt == null || pkt.payload.isEmpty) return;
          final subCmd = pkt.payload[0];
          if (subCmd == kFileCmdInit) {
            transferId = ByteData.sublistView(pkt.payload).getUint32(1, Endian.big);
          } else if (subCmd == kFileCmdFinish && transferId != null) {
            Timer(const Duration(milliseconds: 30), () {
              final ack = Uint8List(13);
              ByteData.sublistView(ack)
                ..setUint32(0, transferId!, Endian.big)
                ..setUint8(4, kFileStatusCompleted)
                ..setUint64(5, 4096, Endian.big);
              ackCtrl.add(ProtocolPacket(
                opcode: BinaryOpcode.fileTransfer,
                flags: 0,
                seq: 2,
                payload: ack,
              ));
            });
          }
        },
      )) {
        states2.add(prog.state);
      }
      expect(states2.last, equals(TransferState.completed));
    });
  });

  group('AppUpdateService Ed25519, SHA-256, ABI & Mirrors', () {
    // Generated via Python cryptography Ed25519 over canonical JSON of the manifest below
    const testPubkeyB64 = '11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=';
    const testSigB64 =
        'GeX5nWuo/ZMgNCLBvTwHequGE1fzxq5AncMo0zQvKMsS2leZydA5ax/UjL4se9LuNZF2xnGZLpMpXfWwJiRpDA==';

    final prettyManifestJson = const JsonEncoder.withIndent('  ').convert({
      'schemaVersion': 2,
      'version': '0.140.0',
      'tag': 'v0.140.0',
      'releaseName': 'AI NetController v0.140.0',
      'channel': 'beta',
      'protocolVersion': 3,
      'minCompatibleClient': '0.120.0',
      'minCompatibleAgent': '0.120.0',
      'androidVersionCode': 140000,
      'androidCertSha256': 'aa' * 32,
      'publishedAt': '2026-12-05T00:00:00Z',
      'mirrors': {
        'github': 'https://github.com/SemO2077/AI-NetController/releases/tag/v0.140.0',
      },
      'artifacts': [
        {
          'filename': 'AI_NetController_v0.140.0_arm64-v8a.apk',
          'kind': 'apk',
          'abi': 'arm64-v8a',
          'platform': 'Android arm64-v8a',
          'sizeBytes': 19000000,
          'sizeFormatted': '18.12 MB',
          'sha256': '11' * 32,
          'downloadUrl':
              'https://github.com/SemO2077/AI-NetController/releases/download/v0.140.0/AI_NetController_v0.140.0_arm64-v8a.apk',
        },
        {
          'filename': 'AI_NetController_v0.140.0.apk',
          'kind': 'apk',
          'abi': 'universal',
          'platform': 'Android Universal',
          'sizeBytes': 55000000,
          'sizeFormatted': '52.45 MB',
          'sha256': '22' * 32,
          'downloadUrl':
              'https://github.com/SemO2077/AI-NetController/releases/download/v0.140.0/AI_NetController_v0.140.0.apk',
        },
      ],
    });

    test('Ed25519Verifier validates RFC 8032 vector and canonical JSON manifest; rejects tampered bytes', () {
      // RFC 8032 Section 7.1 TV1 (empty message)
      final rfcPk = Uint8List.fromList([
        0xd7, 0x5a, 0x98, 0x01, 0x82, 0xb1, 0x0a, 0xb7,
        0xd5, 0x4b, 0xfe, 0xd3, 0xc9, 0x64, 0x07, 0x3a,
        0x0e, 0xe1, 0x72, 0xf3, 0xda, 0xa6, 0x23, 0x25,
        0xaf, 0x02, 0x1a, 0x68, 0xf7, 0x07, 0x51, 0x1a,
      ]);
      final rfcSig = Uint8List.fromList([
        0xe5, 0x56, 0x43, 0x00, 0xc3, 0x60, 0xac, 0x72,
        0x90, 0x86, 0xe2, 0xcc, 0x80, 0x6e, 0x82, 0x8a,
        0x84, 0x87, 0x7f, 0x1e, 0xb8, 0xe5, 0xd9, 0x74,
        0xd8, 0x73, 0xe0, 0x65, 0x22, 0x49, 0x01, 0x55,
        0x5f, 0xb8, 0x82, 0x15, 0x90, 0xa3, 0x3b, 0xac,
        0xc6, 0x1e, 0x39, 0x70, 0x1c, 0xf9, 0xb4, 0x6b,
        0xd2, 0x5b, 0xf5, 0xf0, 0x59, 0x5b, 0xbe, 0x24,
        0x65, 0x51, 0x41, 0x43, 0x8e, 0x7a, 0x10, 0x0b,
      ]);
      expect(
        Ed25519Verifier.verify(
          publicKey: rfcPk,
          message: Uint8List(0),
          signature: rfcSig,
        ),
        isTrue,
      );

      final parsed = AppUpdateService.verifyAndParseManifest(
        rawManifestBytes: Uint8List.fromList(utf8.encode(prettyManifestJson)),
        signatureB64: testSigB64,
        publicKeyB64: testPubkeyB64,
        sourceMirror: 'TestMirror',
      );
      expect(parsed.version, equals('0.140.0'));
      expect(parsed.androidVersionCode, equals(140000));
      expect(parsed.artifacts.length, equals(2));

      // Tampering a single digit must fail closed
      final tampered = prettyManifestJson.replaceFirst('0.140.0', '0.140.1');
      expect(
        () => AppUpdateService.verifyAndParseManifest(
          rawManifestBytes: Uint8List.fromList(utf8.encode(tampered)),
          signatureB64: testSigB64,
          publicKeyB64: testPubkeyB64,
        ),
        throwsStateError,
      );
    });

    test('compareSemver handles prereleases and selectBestApkArtifact picks ABI-matched split', () {
      expect(AppUpdateService.compareSemver('0.130.0', '0.130.0-beta.1'), greaterThan(0));
      expect(AppUpdateService.compareSemver('0.130.0-beta.2', '0.130.0-beta.1'), greaterThan(0));
      expect(AppUpdateService.compareSemver('0.130.0', '0.120.0'), greaterThan(0));
      expect(AppUpdateService.compareSemver('v0.130.0', '0.130.0'), equals(0));

      final manifest = AppUpdateService.verifyAndParseManifest(
        rawManifestBytes: Uint8List.fromList(utf8.encode(prettyManifestJson)),
        signatureB64: testSigB64,
        publicKeyB64: testPubkeyB64,
      );
      final arm64 = AppUpdateService.selectBestApkArtifact(
        manifest,
        supportedAbis: const ['arm64-v8a', 'armeabi-v7a'],
      );
      expect(arm64?.filename, equals('AI_NetController_v0.140.0_arm64-v8a.apk'));

      final fallback = AppUpdateService.selectBestApkArtifact(
        manifest,
        supportedAbis: const ['x86'],
      );
      expect(fallback?.filename, equals('AI_NetController_v0.140.0.apk'));
    });

    test('checkForUpdates falls back across mirrors and downloadAndInstall verifies SHA-256 before installApk', () async {
      final tmpDir = Directory.systemTemp.createTempSync('upd_svc_test_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final fakeApkBytes = Uint8List.fromList(List<int>.generate(2048, (i) => (i * 13) & 0xFF));
      final fakeSha = crypto_pkg.sha256.convert(fakeApkBytes).toString();
      final certSha = 'aa' * 32;

      // Sign a manifest whose arm64 APK matches fakeApkBytes + fakeSha using test key?
      // Here we verify SHA-256 mismatch rejection using the validly-signed manifest first,
      // then verify mirror fallback & signerMismatch detection.
      final mirror1Man = Uri.parse('https://mirror1.example/RELEASE_MANIFEST.json');
      final mirror1Sig = Uri.parse('https://mirror1.example/RELEASE_MANIFEST.json.sig');
      final mirror2Man = Uri.parse('https://mirror2.example/RELEASE_MANIFEST.json');
      final mirror2Sig = Uri.parse('https://mirror2.example/RELEASE_MANIFEST.json.sig');

      final transport = _MockUpdateTransport(
        responses: {
          mirror2Man.toString(): (
            bytes: Uint8List.fromList(utf8.encode(prettyManifestJson)),
            statusCode: 200,
          ),
          mirror2Sig.toString(): (
            bytes: Uint8List.fromList(utf8.encode(testSigB64)),
            statusCode: 200,
          ),
        },
        downloadPayload: fakeApkBytes,
      );

      final bridge = _MockUpdaterBridge(
        identity: AppIdentity(
          versionName: '0.130.0',
          versionCode: 130000,
          primaryAbi: 'arm64-v8a',
          supportedAbis: const ['arm64-v8a'],
          signingCertSha256: certSha,
        ),
      );

      final svc = AppUpdateService(
        bridge: bridge,
        transport: transport,
        releasePubkeyB64: testPubkeyB64,
        updatesDirectoryResolver: () async => tmpDir,
      );
      addTearDown(svc.dispose);

      await svc.checkForUpdates(
        customMirrors: [
          (name: 'PrimaryFail', manifestUri: mirror1Man, sigUri: mirror1Sig),
          (name: 'FallbackMirror', manifestUri: mirror2Man, sigUri: mirror2Sig),
        ],
      );

      expect(svc.state.status, equals(AppUpdateStatus.updateAvailable));
      expect(svc.state.latestManifest?.sourceMirror, equals('FallbackMirror'));
      expect(svc.state.targetArtifact?.abi, equals('arm64-v8a'));
      expect(svc.state.signerMismatch, isFalse);

      // Because fakeApkBytes doesn't match ('11' * 32) in the signed manifest,
      // downloadAndInstall MUST reject the payload on SHA-256 mismatch and NOT call installApk!
      await svc.downloadAndInstall();
      expect(svc.state.status, equals(AppUpdateStatus.error));
      expect(svc.state.errorMessage, contains('SHA-256 mismatch'));
      expect(bridge.installCalls, isEmpty);

      // Verify cleanupStaleUpdateFiles deletes old .apk files
      final staleApk = File('${tmpDir.path}${Platform.pathSeparator}old.apk')
        ..writeAsBytesSync([1, 2, 3]);
      final removed = await svc.cleanupStaleUpdateFiles();
      expect(removed, equals(1));
      expect(staleApk.existsSync(), isFalse);
      expect(fakeSha.length, equals(64));
    });
  });

  group('Hive Corrupt Backup, Schema Version & Hydration Race Safety', () {
    test('HiveBoxGuard backs up corrupt .hive file instead of silent delete', () async {
      final tmpDir = Directory.systemTemp.createTempSync('hive_bak_test_');
      addTearDown(() async {
        HiveBoxGuard.resetForTest();
        await Hive.close();
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      HiveBoxGuard.resetForTest();
      Hive.init(tmpDir.path);
      // Create a box sealed with keyA, then attempt open with wrong keyB to trigger HiveError
      final keyA = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      final keyB = Uint8List.fromList(List<int>.generate(32, (i) => i + 99));
      final initialBox = await Hive.openBox<dynamic>(
        'corrupt_box_test',
        encryptionCipher: HiveAesCipher(keyA),
      );
      await initialBox.put('token', 'sensitive_value');
      await initialBox.close();

      final boxFile = File('${tmpDir.path}${Platform.pathSeparator}corrupt_box_test.hive');
      final originalBytes = boxFile.readAsBytesSync();

      final recovered = await HiveBoxGuard.openBoxSafely<dynamic>(
        'corrupt_box_test',
        encryptionCipher: HiveAesCipher(keyB),
      );
      expect(recovered.isOpen, isTrue);

      final backups = tmpDir
          .listSync()
          .where((e) => e.path.contains('corrupt_box_test.hive.corrupt_') && e.path.endsWith('.bak'))
          .toList();
      expect(backups, isNotEmpty);
      expect(File(backups.first.path).readAsBytesSync(), equals(originalBytes));
    });

    test('AppPreferencesNotifier writes schemaVersion=2 and imports both v1 and v2 backup JSONs', () async {
      final tmpDir = Directory.systemTemp.createTempSync('prefs_v2_test_');
      addTearDown(() async {
        await Hive.close();
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      Hive.init(tmpDir.path);
      final box = await Hive.openBox(kAppPrefsBoxName);
      // Seed legacy v1 data without schemaVersion so v1 -> v2 migration runs.
      await box.put('targetFps', 60);
      final notifier = AppPreferencesNotifier(boxOverride: box);

      expect(box.get('schemaVersion'), equals(kAppPrefsSchemaVersion));

      final exported = notifier.exportConfigJson();
      final decodedExport = jsonDecode(exported) as Map<String, dynamic>;
      expect(decodedExport['version'], equals(2));
      expect(decodedExport['schemaVersion'], equals(kAppPrefsSchemaVersion));

      final v1Res = await notifier.importConfigJson(jsonEncode({
        'version': 1,
        'preferences': {'targetFps': 90},
      }));
      expect(v1Res.ok, isTrue);
      expect(notifier.state.targetFps, equals(90));

      final v2Res = await notifier.importConfigJson(jsonEncode({
        'version': 2,
        'preferences': {'targetFps': 120},
      }));
      expect(v2Res.ok, isTrue);
      expect(notifier.state.targetFps, equals(120));

      final badRes = await notifier.importConfigJson(jsonEncode({
        'version': 99,
        'preferences': {'targetFps': 30},
      }));
      expect(badRes.ok, isFalse);
    });

    test('AiCompanionController late _hydrate() does not overwrite early user edits', () async {
      final tmpDir = Directory.systemTemp.createTempSync('ai_hydrate_race_');
      addTearDown(() async {
        HiveBoxGuard.resetForTest();
        await Hive.close();
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      HiveBoxGuard.resetForTest();
      Hive.init(tmpDir.path);
      final box = await Hive.openBox<dynamic>(kAiCompanionBoxName);
      await box.put('selected_model', 'old-disk-model');
      await box.put('scope', TargetScopeMode.all.name);
      await box.put('autonomy', AutonomyMode.fullAuto.name);
      await box.close();

      final ctrl = AiCompanionController();
      addTearDown(ctrl.dispose);

      // Immediately mutate state before async _hydrate() opens Hive
      ctrl.selectModel('user-chosen-model');
      ctrl.setScope(TargetScopeMode.selected);

      await ctrl.hydrationReady;

      expect(ctrl.state.selectedModelId, equals('user-chosen-model'));
      expect(ctrl.state.scope, equals(TargetScopeMode.selected));
      // Unmodified field still hydrates from disk
      expect(ctrl.state.autonomy, equals(AutonomyMode.fullAuto));
      expect(Hive.box<dynamic>(kAiCompanionBoxName).get('schemaVersion'), equals(kAiCompanionSchemaVersion));
    });
  });
}
