import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/ai.dart';
import 'package:ainet_core/protocol.dart';
import 'package:ainet_host/ainet_host.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _NullUnsealNativeApi extends FakeNativeApi {
  _NullUnsealNativeApi() : super(simulateDpapi: true);

  @override
  String? dpapiUnseal(String sealedOrPlain) {
    if (sealedOrPlain.startsWith('dpapi_v1:')) return null;
    return sealedOrPlain;
  }
}

Uint8List _buildInitPayload(int id, int size, String sha256Hex, String filename) {
  final List<int> shaBytes = ascii.encode(sha256Hex);
  final List<int> nameBytes = utf8.encode(filename);
  final Uint8List out = Uint8List(1 + 4 + 8 + 64 + nameBytes.length);
  final ByteData bd = ByteData.sublistView(out);
  out[0] = FileTransferCmd.init;
  bd.setUint32(1, id, Endian.big);
  bd.setUint32(5, (size >>> 32) & 0xFFFFFFFF, Endian.big);
  bd.setUint32(9, size & 0xFFFFFFFF, Endian.big);
  out.setRange(13, 77, shaBytes);
  out.setRange(77, out.length, nameBytes);
  return out;
}

Uint8List _buildChunkPayload(int id, int offset, List<int> data) {
  final Uint8List out = Uint8List(1 + 4 + 8 + data.length);
  final ByteData bd = ByteData.sublistView(out);
  out[0] = FileTransferCmd.chunk;
  bd.setUint32(1, id, Endian.big);
  bd.setUint32(5, (offset >>> 32) & 0xFFFFFFFF, Endian.big);
  bd.setUint32(9, offset & 0xFFFFFFFF, Endian.big);
  out.setRange(13, out.length, data);
  return out;
}

Uint8List _buildFinishPayload(int id) {
  final Uint8List out = Uint8List(5);
  out[0] = FileTransferCmd.finish;
  ByteData.sublistView(out).setUint32(1, id, Endian.big);
  return out;
}

void main() {
  group('Protocol, Input & ABR Regression Fixes', () {
    test('MouseInput defaults coordinates to INT32_MIN sentinel', () {
      const MouseInput click = MouseInput(
        action: MouseAction.click,
        button: MouseButton.left,
      );
      expect(MouseInput.kMouseNoCoord, equals(-2147483648));
      expect(click.x, equals(MouseInput.kMouseNoCoord));
      expect(click.y, equals(MouseInput.kMouseNoCoord));
    });

    test('dirty-rect JPEG header packs 12-byte DirtyRectTile unpackable by ainet_core', () {
      final Uint8List jpeg = Uint8List.fromList(<int>[0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9]);
      final FrameEnvelope env = FrameEnvelope(
        codecId: FrameCodec.jpeg,
        frameFlags: FrameFlags.dirtyRects,
        width: 1920,
        height: 1080,
        captureTsUs: 123456,
        rectCount: 1,
        quality: 80,
      );
      final Uint8List packet = Uint8List(kFrameEnvelopeHeaderSize + 12 + jpeg.length);
      env.writeHeaderTo(packet, 0);
      HostWsServer.writeDirtyRectTileHeader(
        packet,
        x: 120,
        y: 240,
        width: 640,
        height: 360,
        byteLength: jpeg.length,
        offset: kFrameEnvelopeHeaderSize,
      );
      packet.setRange(kFrameEnvelopeHeaderSize + 12, packet.length, jpeg);

      final ParsedFramePayload? parsed = parseFrameEnvelopePayload(packet);
      expect(parsed, isNotNull);
      expect(parsed!.envelope!.isDirtyRects, isTrue);
      expect(parsed.tiles, hasLength(1));
      expect(parsed.tiles!.first.x, equals(120));
      expect(parsed.tiles!.first.y, equals(240));
      expect(parsed.tiles!.first.width, equals(640));
      expect(parsed.tiles!.first.height, equals(360));
      expect(parsed.tiles!.first.data, orderedEquals(jpeg));
    });

    test('ClientCongestionController handles 31-bit sequence wraparound cleanly', () {
      final ClientCongestionController ctrl = ClientCongestionController();
      ctrl.onFrameDispatched(0x7FFFFFFE, nowSec: 1.0);
      ctrl.onFrameDispatched(1, nowSec: 1.01);
      expect(ctrl.lastSentSeq, equals(1));
      ctrl.onFrameAck(const FrameAckV2(ackSeq: 1), nowSec: 1.02);
      expect(ctrl.ackedSeqHwm, equals(1));
      expect(ctrl.unackedCount, equals(0));
    });

    test('HitlManager cancels timers and enforces maxPending cap', () async {
      final HitlManager hitl = HitlManager(
        hitlSecret: 'secret',
        defaultTimeout: const Duration(seconds: 60),
      );
      final List<PendingHitlRequest> created = <PendingHitlRequest>[];
      for (int i = 0; i < HitlManager.maxPending + 5; i++) {
        created.add(hitl.createChallenge(command: 'echo $i', reason: 'test'));
      }
      expect(hitl.listPendingJson().length, equals(HitlManager.maxPending));
      expect(created.first.completer.isCompleted, isTrue);
      expect(await created.first.completer.future, isFalse);
      hitl.cancelAll();
      expect(hitl.listPendingJson(), isEmpty);
    });
  });

  group('HostFileWriter Positioning & Streaming SHA-256', () {
    test('verifies sequential transfer via streaming SHA-256 and out-of-order writes via FileMode.write', () async {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_fw_reg_');
      try {
        final HostFileWriter writer = HostFileWriter(downloadDir: tmpDir);

        // Sequential transfer
        final List<int> seqBytes = List<int>.generate(128 * 1024, (int i) => (i * 13) & 0xFF);
        final String seqSha = crypto_pkg.sha256.convert(seqBytes).toString();
        expect(
          (await writer.handlePayload(_buildInitPayload(1, seqBytes.length, seqSha, 'seq.bin')))[4],
          equals(FileTransferStatus.ok),
        );
        expect(
          (await writer.handlePayload(_buildChunkPayload(1, 0, seqBytes.sublist(0, 65536))))[4],
          equals(FileTransferStatus.progress),
        );
        expect(
          (await writer.handlePayload(_buildChunkPayload(1, 65536, seqBytes.sublist(65536))))[4],
          equals(FileTransferStatus.progress),
        );
        expect(
          (await writer.handlePayload(_buildFinishPayload(1)))[4],
          equals(FileTransferStatus.completed),
        );
        expect(File(p.join(tmpDir.path, 'seq.bin')).readAsBytesSync(), orderedEquals(seqBytes));

        // Out-of-order transfer (second chunk arrives first at offset 16, then offset 0)
        final List<int> oooBytes = utf8.encode('0123456789ABCDEF-SECOND-HALF-BYTES');
        final String oooSha = crypto_pkg.sha256.convert(oooBytes).toString();
        expect(
          (await writer.handlePayload(_buildInitPayload(2, oooBytes.length, oooSha, 'ooo.txt')))[4],
          equals(FileTransferStatus.ok),
        );
        expect(
          (await writer.handlePayload(_buildChunkPayload(2, 16, oooBytes.sublist(16))))[4],
          equals(FileTransferStatus.progress),
        );
        expect(
          (await writer.handlePayload(_buildChunkPayload(2, 0, oooBytes.sublist(0, 16))))[4],
          equals(FileTransferStatus.progress),
        );
        expect(
          (await writer.handlePayload(_buildFinishPayload(2)))[4],
          equals(FileTransferStatus.completed),
        );
        expect(File(p.join(tmpDir.path, 'ooo.txt')).readAsBytesSync(), orderedEquals(oooBytes));
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });
  });

  group('DaemonConfig, AiHub, StaticFileServer & SelfUpdater Hardening', () {
    test('DaemonConfigManager currentView is unmodifiable and caches hot flags', () {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_cfg_reg_');
      try {
        final DaemonConfigManager mgr = DaemonConfigManager(
          appDataDir: tmpDir,
          nativeApi: FakeNativeApi(simulateDpapi: true),
        );
        mgr.loadOrInitialize();
        expect(
          () => mgr.currentView['paused'] = true,
          throwsUnsupportedError,
        );
        mgr.saveSync(<String, dynamic>{
          ...mgr.current,
          'paused': true,
          'view_only_mode': true,
          'clipboard_sync_allowed': false,
          'blacklisted_devices': <dynamic>[
            '10.1.1.5',
            <String, dynamic>{'ip': '10.1.1.6'},
          ],
        });
        expect(mgr.paused, isTrue);
        expect(mgr.viewOnlyMode, isTrue);
        expect(mgr.clipboardSyncAllowed, isFalse);
        expect(mgr.isIpBlacklisted('10.1.1.5'), isTrue);
        expect(mgr.isIpBlacklisted('10.1.1.6'), isTrue);
        expect(mgr.isIpBlacklisted('10.1.1.7'), isFalse);
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('AiHubService does not store dpapi_v1 ciphertext as live key on unseal failure', () {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_ai_reg_');
      try {
        File(p.join(tmpDir.path, 'ai_hub_state.json')).writeAsStringSync(
          jsonEncode(<String, dynamic>{
            'providers': <String, dynamic>{
              'openai': <String, dynamic>{
                'apiKey': 'dpapi_v1:unreadable_blob',
                'enabled': true,
              },
            },
          }),
        );
        final AiHubService hub = AiHubService(
          appDataDir: tmpDir,
          nativeApi: _NullUnsealNativeApi(),
          memoryStore: HostMemoryStore(File(p.join(tmpDir.path, 'mem.json'))),
        );
        expect(hub.getApiKeyForProvider(AiProviderId.openai), equals(''));
        final Map<String, dynamic> openai = hub.getPublicProviders().firstWhere(
              (Map<String, dynamic> p) => p['id'] == 'openai',
            );
        expect(openai['hasApiKey'], isFalse);
        hub.close();
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('StaticFileServer normalizes cache keys and returns 304 Not Modified on ETag match', () async {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_static_reg_');
      try {
        File(p.join(tmpDir.path, 'index.html')).writeAsStringSync('<h1>Hello</h1>');
        final StaticFileServer srv = StaticFileServer(rootDir: tmpDir);
        expect(srv.indexedAssetCount, equals(1));

        final HttpServer http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        http.listen((HttpRequest req) async {
          await srv.serve(req);
        });
        final HttpClient client = HttpClient();
        try {
          // Repeated normalized variants do not inflate _assets cache
          final HttpClientRequest r1 =
              await client.get('127.0.0.1', http.port, '/././index.html');
          final HttpClientResponse res1 = await r1.close();
          final String body1 = await utf8.decodeStream(res1);
          expect(res1.statusCode, equals(200));
          expect(body1, equals('<h1>Hello</h1>'));
          expect(srv.indexedAssetCount, equals(1));

          final String? etag = res1.headers.value('etag');
          expect(etag, isNotNull);

          // Conditional GET with matching ETag returns 304 Not Modified
          final HttpClientRequest r2 =
              await client.get('127.0.0.1', http.port, '/index.html');
          r2.headers.set('If-None-Match', etag!);
          final HttpClientResponse res2 = await r2.close();
          await res2.drain<void>();
          expect(res2.statusCode, equals(304));
        } finally {
          client.close(force: true);
          await http.close(force: true);
        }
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('SelfUpdater safeExtractZip blocks symlinks and entry-count bombs', () {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_zip_reg_');
      try {
        // 1. Real Unix symlink entry (CDH versionMadeBy=0x031E, externalAttr=0xA1FF0000)
        final Archive linkArchive = Archive();
        final List<int> targetBytes = utf8.encode('../outside');
        linkArchive.addFile(ArchiveFile('evil_link', targetBytes.length, targetBytes));
        final Uint8List zipBytes = Uint8List.fromList(ZipEncoder().encode(linkArchive)!);
        // Locate Central Directory File Header PK\x01\x02 and stamp Unix symlink mode
        for (int i = 0; i <= zipBytes.length - 46; i++) {
          if (zipBytes[i] == 0x50 &&
              zipBytes[i + 1] == 0x4B &&
              zipBytes[i + 2] == 0x01 &&
              zipBytes[i + 3] == 0x02) {
            zipBytes[i + 4] = 0x1E;
            zipBytes[i + 5] = 0x03; // Unix creator OS
            ByteData.sublistView(zipBytes).setUint32(i + 38, 0xA1FF0000, Endian.little);
            break;
          }
        }
        final File zipFile = File(p.join(tmpDir.path, 'bad_link.zip'));
        zipFile.writeAsBytesSync(zipBytes);
        expect(
          () => SelfUpdater.safeExtractZip(
            zipFile,
            Directory(p.join(tmpDir.path, 'out_link')),
          ),
          throwsFormatException,
        );

        // 2. Entry-count bomb (> maxZipEntries)
        final Archive manyArchive = Archive();
        for (int i = 0; i < SelfUpdater.maxZipEntries + 1; i++) {
          manyArchive.addFile(ArchiveFile('f_$i.txt', 0, const <int>[]));
        }
        final File manyZip = File(p.join(tmpDir.path, 'many.zip'));
        manyZip.writeAsBytesSync(ZipEncoder().encode(manyArchive)!);
        expect(
          () => SelfUpdater.safeExtractZip(
            manyZip,
            Directory(p.join(tmpDir.path, 'out_many')),
          ),
          throwsFormatException,
        );
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });
  });

  group('HTTP Security Hardening (resolve-choice & local shell_exec HITL)', () {
    test('rejects unverified resolve-choice executable and issues confirmationId on local shell HITL', () async {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_http_sec_');
      final FakeNativeApi fakeNative = FakeNativeApi(simulateDpapi: true);
      final HostDaemon daemon = HostDaemon(
        options: HostDaemonOptions(
          wsHost: '127.0.0.1',
          wsPort: 0,
          httpHost: '127.0.0.1',
          httpPort: 0,
          appDataDir: Directory(p.join(tmpDir.path, 'appdata')),
          installDir: Directory(p.join(tmpDir.path, 'install')),
          downloadDir: Directory(p.join(tmpDir.path, 'downloads')),
          enableDiscovery: false,
          enableMdns: false,
          enableTray: false,
          enableTelemetryLoop: false,
          enableStreamLoop: false,
          enableWolScheduler: false,
          enableRemoteReleaseFetch: false,
        ),
        nativeApiOverride: fakeNative,
      );
      await daemon.start();
      final HttpClient client = HttpClient();
      try {
        final String base = 'http://127.0.0.1:${daemon.httpServer.boundPort}';

        // 1. resolve-choice with unverified executable is rejected (403)
        final HttpClientRequest badReq =
            await client.postUrl(Uri.parse('$base/api/ai/resolve-choice'));
        badReq.headers.contentType = ContentType.json;
        badReq.write(jsonEncode(<String, dynamic>{
          'category': 'utility',
          'app': <String, dynamic>{
            'id': 'evil_unknown',
            'name': 'Evil',
            'executable': r'C:\NonExistentEvilDir\definitely_not_installed_payload.exe',
          },
        }));
        final HttpClientResponse badRes = await badReq.close();
        await badRes.drain<void>();
        expect(badRes.statusCode, equals(403));

        // 2. local shell_exec requiring HITL returns confirmationId in 403 payload
        final HttpClientRequest hitlReq =
            await client.postUrl(Uri.parse('$base/api/pc-control/execute'));
        hitlReq.headers.contentType = ContentType.json;
        hitlReq.write(jsonEncode(<String, dynamic>{
          'type': 'shell_exec',
          'command': 'shutdown /r /t 60',
        }));
        final HttpClientResponse hitlRes = await hitlReq.close();
        final Map<String, dynamic> hitlJson = Map<String, dynamic>.from(
          jsonDecode(await utf8.decodeStream(hitlRes)) as Map,
        );
        expect(hitlRes.statusCode, equals(403));
        expect(hitlJson['requiresConfirmation'], isTrue);
        expect((hitlJson['confirmationId'] ?? '').toString(), isNotEmpty);
      } finally {
        client.close(force: true);
        await daemon.stop();
        tmpDir.deleteSync(recursive: true);
      }
    });
  });
}
