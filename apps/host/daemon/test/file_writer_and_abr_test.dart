import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/protocol.dart';
import 'package:ainet_host/ainet_host.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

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

Uint8List _buildSimpleCmd(int cmd, int id) {
  final Uint8List out = Uint8List(5);
  out[0] = cmd;
  ByteData.sublistView(out).setUint32(1, id, Endian.big);
  return out;
}

void main() {
  group('HostFileWriter (OP_FILE_TRANSFER)', () {
    test('completes chunked transfer, verifies SHA-256, writes MOTW, and blocks dangerous .exe', () async {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_fw_');
      try {
        final FakeNativeApi native = FakeNativeApi();
        final HostFileWriter writer = HostFileWriter(
          downloadDir: tmpDir,
          nativeApi: native,
        );

        // Dangerous executable blocked
        final String dummySha = 'a' * 64;
        final Uint8List exeAck = await writer.handlePayload(
          _buildInitPayload(1, 10, dummySha, '../../evil.exe'),
        );
        expect(exeAck[4], equals(FileTransferStatus.errTraversal));

        // Valid transfer with path traversal prefix stripped safely
        final List<int> content = utf8.encode('Hello AI NetController file transfer!');
        final String sha = crypto_pkg.sha256.convert(content).toString();

        final Uint8List initAck = await writer.handlePayload(
          _buildInitPayload(42, content.length, sha, r'..\..\report.txt'),
        );
        expect(initAck[4], equals(FileTransferStatus.ok));

        final Uint8List chunk1 = await writer.handlePayload(
          _buildChunkPayload(42, 0, content.sublist(0, 10)),
        );
        expect(chunk1[4], equals(FileTransferStatus.progress));

        final Uint8List chunk2 = await writer.handlePayload(
          _buildChunkPayload(42, 10, content.sublist(10)),
        );
        expect(chunk2[4], equals(FileTransferStatus.progress));

        final Uint8List finAck = await writer.handlePayload(
          _buildSimpleCmd(FileTransferCmd.finish, 42),
        );
        expect(finAck[4], equals(FileTransferStatus.completed));

        final File saved = File(p.join(tmpDir.path, 'report.txt'));
        expect(saved.existsSync(), isTrue);
        expect(saved.readAsBytesSync(), equals(content));
        expect(
          native.recordedMotwPaths.map(p.canonicalize),
          contains(p.canonicalize(saved.path)),
        );

        // Checksum mismatch rejected and temp file removed
        final Uint8List badInit = await writer.handlePayload(
          _buildInitPayload(43, content.length, '0' * 64, 'bad.txt'),
        );
        expect(badInit[4], equals(FileTransferStatus.ok));
        await writer.handlePayload(_buildChunkPayload(43, 0, content));
        final Uint8List badFin = await writer.handlePayload(
          _buildSimpleCmd(FileTransferCmd.finish, 43),
        );
        expect(badFin[4], equals(FileTransferStatus.errChecksum));
        expect(File(p.join(tmpDir.path, 'bad.txt')).existsSync(), isFalse);
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });
  });

  group('StreamAbrManager & HitlManager & DiscoveryService', () {
    test('ABR isolates snapshot-only client and reacts to ACK congestion', () {
      final StreamAbrManager abr = StreamAbrManager();
      abr.applyViewportCaps(
        'live-1',
        normalizeClientCaps(<String, dynamic>{
          'cap_v': 2,
          'frame_envelope': true,
          'codecs': <String>['h264', 'jpeg'],
          'width': 1920,
          'height': 1080,
          'fps': 60,
          'quality': 80,
          'stream_enabled': true,
        }),
      );
      abr.applyViewportCaps(
        'snap-2',
        normalizeClientCaps(<String, dynamic>{
          'width': 320,
          'height': 180,
          'stream_enabled': false,
          'snapshot': true,
        }),
      );

      final EffectiveStreamTarget target = abr.computeEffectiveTarget(
        const <String>['live-1', 'snap-2'],
        h264Available: true,
      );
      expect(target.activeClientCount, equals(1));
      expect(target.width, equals(1920));
      expect(target.codecId, equals(FrameCodec.h264AnnexB));

      final ClientCongestionController ctrl = abr.getController('live-1');
      ctrl.onFrameDispatched(1, nowSec: 1.0);
      ctrl.onFrameAck(
        const FrameAckV2(ackSeq: 1, decodeTimeUs: 5000, queueDepth: 0, isV2: true),
        nowSec: 1.01,
      );
      expect(ctrl.ackedSeqHwm, equals(1));
      expect(ctrl.unackedCount, equals(0));
    });

    test('HitlManager enforces privilege separation from pairing token', () async {
      final HitlManager hitl = HitlManager(hitlSecret: 'host_only_secret_xyz');
      final PendingHitlRequest req = hitl.createChallenge(
        command: 'shutdown /r /t 0',
        reason: 'Critical command',
        sessionId: '127.0.0.1:5000',
      );
      expect(hitl.listPendingJson(), hasLength(1));

      // Attempt self-approval with pairing token signature -> rejected!
      final String badSig = crypto_pkg.Hmac(
        crypto_pkg.sha256,
        utf8.encode('client_pairing_token'),
      )
          .convert(utf8.encode('${req.approvalId}:${req.challengeNonce}:${req.command}'))
          .toString();
      final String? err1 = hitl.resolveRemote(
        approvalId: req.approvalId,
        approved: true,
        providedSignatureHex: badSig,
        securityProfile: 'balanced',
        sessionId: '127.0.0.1:5000',
      );
      expect(err1, isNotNull);

      // Zero-trust blocks all remote approval even with valid HITL key
      final String validSig = crypto_pkg.Hmac(
        crypto_pkg.sha256,
        utf8.encode('host_only_secret_xyz'),
      )
          .convert(utf8.encode('${req.approvalId}:${req.challengeNonce}:${req.command}'))
          .toString();
      final String? err2 = hitl.resolveRemote(
        approvalId: req.approvalId,
        approved: true,
        providedSignatureHex: validSig,
        securityProfile: 'zero_trust',
        sessionId: '127.0.0.1:5000',
      );
      expect(err2, isNotNull);

      // Local operator resolution succeeds cleanly
      expect(hitl.resolveLocal(req.approvalId, approved: true), isTrue);
      expect(await req.completer.future, isTrue);
      expect(hitl.resolveLocal(req.approvalId, approved: true), isFalse);
    });

    test('DiscoveryService responds to UDP CST_DISCOVER_V1 and encodes mDNS packet', () async {
      final DiscoveryService disc = DiscoveryService(
        metadataProvider: () => const DiscoveryMetadata(
          hostname: 'test-pc',
          osName: 'Windows',
          version: '0.130.0',
          wsPort: 8765,
          localIp: '127.0.0.1',
          tlsEnabled: true,
          tlsFingerprint: 'abcd',
        ),
        isIpBlacklisted: (_) => false,
        udpBindHost: '127.0.0.1',
        udpPort: 0,
        enableUdp: true,
        enableMdns: false,
      );
      await disc.start();
      try {
        expect(disc.boundUdpPort, isNotNull);
        final RawDatagramSocket client =
            await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
        try {
          client.send(
            ascii.encode(kDiscoveryProtocolToken),
            InternetAddress.loopbackIPv4,
            disc.boundUdpPort!,
          );
          final Datagram? resp = await client
              .where((RawSocketEvent e) => e == RawSocketEvent.read)
              .map((_) => client.receive())
              .firstWhere((Datagram? d) => d != null)
              .timeout(const Duration(seconds: 2));
          final Map<String, dynamic> body =
              Map<String, dynamic>.from(jsonDecode(utf8.decode(resp!.data)) as Map);
          expect(body['protocol'], equals(kDiscoveryProtocolToken));
          expect(body['hostname'], equals('test-pc'));
          expect(body['ws_port'], equals(8765));
          expect(body['tls'], isTrue);
        } finally {
          client.close();
        }

        // Verify mDNS packet contains PTR + SRV + TXT + A (ANCOUNT=4)
        final Uint8List mdns = DiscoveryService.buildMdnsResponsePacket(
          const DiscoveryMetadata(
            hostname: 'test-pc',
            osName: 'Windows',
            version: '0.130.0',
            wsPort: 8765,
            localIp: '192.168.1.50',
            tlsEnabled: false,
          ),
        );
        expect(ByteData.sublistView(mdns).getUint16(6, Endian.big), equals(4));
        expect(String.fromCharCodes(mdns), contains('_cst-agent'));
      } finally {
        await disc.stop();
      }
    });
  });
}
