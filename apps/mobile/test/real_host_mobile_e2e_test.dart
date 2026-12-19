import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ai_netcontroller/ai_netcontroller.dart';
import 'package:flutter_test/flutter_test.dart';

String? _resolveDartExecutable() {
  final String exeName = Platform.isWindows ? 'dart.exe' : 'dart';
  final String sep = Platform.pathSeparator;
  final String? flRoot = Platform.environment['FLUTTER_ROOT'];
  if (flRoot != null && flRoot.trim().isNotEmpty) {
    final File cand =
        File('$flRoot${sep}bin${sep}cache${sep}dart-sdk${sep}bin$sep$exeName');
    if (cand.existsSync()) return cand.path;
  }
  Directory cur = File(Platform.resolvedExecutable).parent;
  for (int i = 0; i < 8; i++) {
    final File cand = File('${cur.path}${sep}dart-sdk${sep}bin$sep$exeName');
    if (cand.existsSync()) return cand.path;
    final File binCand =
        File('${cur.path}${sep}bin${sep}cache${sep}dart-sdk${sep}bin$sep$exeName');
    if (binCand.existsSync()) return binCand.path;
    final Directory parent = cur.parent;
    if (parent.path == cur.path) break;
    cur = parent;
  }
  return 'dart';
}

Directory _findRepoRoot() {
  var dir = Directory.current;
  for (int i = 0; i < 6; i++) {
    final daemonEntry = File(
      '${dir.path}${Platform.pathSeparator}apps${Platform.pathSeparator}host${Platform.pathSeparator}daemon${Platform.pathSeparator}bin${Platform.pathSeparator}ainet_host.dart',
    );
    if (daemonEntry.existsSync()) return dir;
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  throw StateError('Repo root not found from ${Directory.current.path}');
}

bool _containsNalType(Uint8List annexB, int targetType, {required bool isHevc}) {
  int i = 0;
  while (i < annexB.length - 3) {
    int scLen = 0;
    if (annexB[i] == 0 && annexB[i + 1] == 0) {
      if (i + 3 < annexB.length && annexB[i + 2] == 0 && annexB[i + 3] == 1) {
        scLen = 4;
      } else if (annexB[i + 2] == 1) {
        scLen = 3;
      }
    }
    if (scLen > 0) {
      final int nalPos = i + scLen;
      if (nalPos < annexB.length) {
        final int fb = annexB[nalPos];
        final int nalType = isHevc ? ((fb >> 1) & 0x3F) : (fb & 0x1F);
        if (nalType == targetType) return true;
      }
      i += scLen;
      continue;
    }
    i++;
  }
  return false;
}

bool _containsHevcIrap(Uint8List annexB) {
  for (int t = 16; t <= 21; t++) {
    if (_containsNalType(annexB, t, isHevc: true)) return true;
  }
  return false;
}

void main() {
  test(
    'Real Windows ainet_native.dll Host <-> Mobile E2E: HEVC, H.264, and WIC 24bpp JPEG',
    () async {
      final repoRoot = _findRepoRoot();
      final dllFile = File(
        '${repoRoot.path}${Platform.pathSeparator}native${Platform.pathSeparator}win${Platform.pathSeparator}ainet_native${Platform.pathSeparator}build${Platform.pathSeparator}ainet_native.dll',
      );
      if (!Platform.isWindows || !dllFile.existsSync()) {
        return;
      }

      final tmpDir = Directory.systemTemp.createTempSync('ainet_mobile_real_e2e_');
      final cfgDir = Directory('${tmpDir.path}${Platform.pathSeparator}cfg')
        ..createSync(recursive: true);
      final installDir = Directory('${tmpDir.path}${Platform.pathSeparator}inst')
        ..createSync(recursive: true);

      // Reserve free ephemeral ports
      final wsProbe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final wsPort = wsProbe.port;
      await wsProbe.close();
      final httpProbe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final httpPort = httpProbe.port;
      await httpProbe.close();

      const String pin = '619420';
      const String token = 'ainet_real_mobile_e2e_tok';
      final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      File('${cfgDir.path}${Platform.pathSeparator}config.json').writeAsStringSync(
        jsonEncode(<String, dynamic>{
          'config_schema_version': 2,
          'pairing_pin': pin,
          'pin_issued_at': nowSec,
          'pin_ttl_seconds': 900,
          'pairing_token': token,
          'require_hitl_approval': false,
          'subnet_geofence_only': false,
        }),
      );

      final dartExe = _resolveDartExecutable() ?? 'dart';
      final proc = await Process.start(
        dartExe,
        <String>[
          'run',
          'apps/host/daemon/bin/ainet_host.dart',
          '--ws-host',
          '127.0.0.1',
          '--ws-port',
          '$wsPort',
          '--http-host',
          '127.0.0.1',
          '--http-port',
          '$httpPort',
          '--config-dir',
          cfgDir.path,
          '--install-dir',
          installDir.path,
          '--dll',
          dllFile.path,
          '--no-tray',
          '--no-discovery',
        ],
        workingDirectory: repoRoot.path,
      );

      final stdoutBuf = StringBuffer();
      final stderrBuf = StringBuffer();
      final stdoutSub = proc.stdout.transform(utf8.decoder).listen(stdoutBuf.write);
      final stderrSub = proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);

      HostConnectionClient? client;
      StreamSubscription<DecryptedVideoFrame>? frameSub;
      final http = HttpClient();

      Future<void> waitForHttp() async {
        for (int i = 0; i < 60; i++) {
          try {
            final req = await http.getUrl(Uri.parse('http://127.0.0.1:$httpPort/api/daemon/state'));
            final res = await req.close();
            if (res.statusCode == 200) {
              await res.drain<void>();
              return;
            }
            await res.drain<void>();
          } catch (_) {}
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        throw StateError('Daemon HTTP did not start.\nSTDOUT: $stdoutBuf\nSTDERR: $stderrBuf');
      }

      Future<Map<String, dynamic>> postAction(Map<String, dynamic> body) async {
        final req = await http.postUrl(Uri.parse('http://127.0.0.1:$httpPort/api/daemon/action'));
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
        final res = await req.close();
        final text = await utf8.decoder.bind(res).join();
        return jsonDecode(text) as Map<String, dynamic>;
      }

      try {
        await waitForHttp();
        final probe = await postAction(<String, dynamic>{'action': 'probe_encoders'});
        final probeData = (probe['probe'] as Map?) ?? const {};
        final bool h264Avail = probeData['h264Available'] == true;
        final bool hevcAvail = probeData['hevcAvailable'] == true;

        client = HostConnectionClient(
          hostIp: '127.0.0.1',
          port: wsPort,
          sharedSecret: token,
        );
        await client.ensureConnected(timeout: const Duration(seconds: 8));
        expect(client.isVaultEstablished, isTrue);

        DecryptedVideoFrame? hevcKey;
        DecryptedVideoFrame? h264Key;
        DecryptedVideoFrame? jpegFull;
        Completer<DecryptedVideoFrame>? hevcWait;
        Completer<DecryptedVideoFrame>? h264Wait;
        Completer<DecryptedVideoFrame>? jpegWait;

        frameSub = client.videoFrameStream.listen((DecryptedVideoFrame f) {
          client!.sendFrameAckV2(f.seq, queueDepth: 0, droppedDelta: 0);
          final hw = hevcWait;
          final h4w = h264Wait;
          final jw = jpegWait;
          if (f.codec == FrameCodec.hevcAnnexB && f.isKeyframe && hw != null && !hw.isCompleted) {
            hw.complete(f);
          } else if (f.codec == FrameCodec.h264AnnexB && f.isKeyframe && h4w != null && !h4w.isCompleted) {
            h4w.complete(f);
          } else if (f.codec == FrameCodec.jpeg && !f.isDirtyRects && jw != null && !jw.isCompleted) {
            jw.complete(f);
          }
        });

        // 1. Real HEVC HW encode (if host supports HEVC)
        if (hevcAvail) {
          hevcWait = Completer<DecryptedVideoFrame>();
          client.sendViewportConfig(
            width: 1280,
            height: 720,
            quality: 82,
            fps: 60,
            streamEnabled: true,
            codecs: const <String>['hevc', 'h264', 'jpeg'],
            codecPreference: 'hevc',
            chroma: 'auto',
            qualityMode: 'balanced',
          );
          client.requestKeyframe();
          hevcKey = await hevcWait.future.timeout(const Duration(seconds: 10));
          final bytes = hevcKey.parsed!.mediaBytes!;
          expect(_containsNalType(bytes, 32, isHevc: true), isTrue, reason: 'HEVC VPS missing');
          expect(_containsNalType(bytes, 33, isHevc: true), isTrue, reason: 'HEVC SPS missing');
          expect(_containsNalType(bytes, 34, isHevc: true), isTrue, reason: 'HEVC PPS missing');
          expect(_containsHevcIrap(bytes), isTrue, reason: 'HEVC IRAP slice missing');
        }

        // 2. Real H.264 HW encode (Intel QSV)
        if (h264Avail) {
          h264Wait = Completer<DecryptedVideoFrame>();
          client.sendViewportConfig(
            width: 1280,
            height: 720,
            quality: 82,
            fps: 60,
            streamEnabled: true,
            codecs: const <String>['h264', 'jpeg'],
            codecPreference: 'h264',
            chroma: 'auto',
            qualityMode: 'balanced',
          );
          client.requestKeyframe();
          h264Key = await h264Wait.future.timeout(const Duration(seconds: 10));
          final bytes = h264Key.parsed!.mediaBytes!;
          expect(_containsNalType(bytes, 7, isHevc: false), isTrue, reason: 'H.264 SPS missing');
          expect(_containsNalType(bytes, 8, isHevc: false), isTrue, reason: 'H.264 PPS missing');
          expect(_containsNalType(bytes, 5, isHevc: false), isTrue, reason: 'H.264 IDR slice missing');
        }

        // 3. Real WIC 24bpp JPEG encode & Flutter codec decode verification
        jpegWait = Completer<DecryptedVideoFrame>();
        client.sendViewportConfig(
          width: 1280,
          height: 720,
          quality: 80,
          fps: 30,
          streamEnabled: true,
          codecs: const <String>['jpeg'],
          codecPreference: 'jpeg',
          chroma: '444',
          qualityMode: 'sharp',
        );
        client.requestKeyframe();
        jpegFull = await jpegWait.future.timeout(const Duration(seconds: 10));
        final jpegBytes = jpegFull.fullStillImageBytes!;
        expect(isValidJpegBytes(jpegBytes), isTrue);
        final ui.Codec decodedCodec = await ui.instantiateImageCodec(jpegBytes);
        final ui.FrameInfo frameInfo = await decodedCodec.getNextFrame();
        expect(frameInfo.image.width, greaterThanOrEqualTo(160));
        expect(frameInfo.image.height, greaterThanOrEqualTo(90));
        frameInfo.image.dispose();
        decodedCodec.dispose();

        // 4. Clean pause
        expect(client.setStreamEnabled(false), isTrue);
      } finally {
        await frameSub?.cancel();
        client?.dispose();
        http.close(force: true);
        proc.kill();
        await proc.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => -1);
        await stdoutSub.cancel();
        await stderrSub.cancel();
        try {
          tmpDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}
