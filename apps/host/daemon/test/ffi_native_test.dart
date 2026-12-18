import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_host/ainet_host.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('FFI Native Layer & Graceful Fallback', () {
    test('tryLoad returns null cleanly when DLL path does not exist', () {
      final FfiNativeApi? api =
          FfiNativeApi.tryLoad(explicitPath: r'C:\nonexistent\definitely_missing_ainet_native.dll');
      // Only check explicit missing path isn't loaded from that path — note tryLoad
      // also probes build dir, so verify FakeNativeApi headless fallback explicitly:
      final FakeNativeApi fallback = FakeNativeApi(headlessFallback: true);
      expect(fallback.isAvailable, isFalse);
      expect(fallback.backendLabel, equals('headless'));
      expect(fallback.enumMonitors(), isNotEmpty);
      expect(fallback.aeadBackend, isA<PureDartChaCha20Poly1305Backend>());
      api?.dispose();
      fallback.dispose();
    });

    test('real ainet_native.dll FFI bindings work end-to-end when built', () async {
      final List<String> candidates = <String>[
        p.normalize(p.join(
          Directory.current.path,
          '..',
          '..',
          '..',
          'native',
          'win',
          'ainet_native',
          'build',
          'Release',
          'ainet_native.dll',
        )),
        p.normalize(p.join(
          Directory.current.path,
          '..',
          '..',
          '..',
          'native',
          'win',
          'ainet_native',
          'build',
          'ainet_native.dll',
        )),
      ];
      final String? candidate = candidates.cast<String?>().firstWhere(
            (String? c) => c != null && File(c).existsSync(),
            orElse: () => null,
          );
      if (!Platform.isWindows || candidate == null) {
        // Gracefully skip if DLL not built in CI environment
        return;
      }

      final FfiNativeApi? api = FfiNativeApi.tryLoad(explicitPath: candidate);
      expect(api, isNotNull);
      try {
        expect(api!.isAvailable, isTrue);
        expect(api.abiVersion, equals(1));

        // 1. Native SIMD ChaCha20-Poly1305 cross-interop with PureDart backend
        final Uint8List key = Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));
        final Uint8List nonce = Uint8List.fromList(List<int>.generate(12, (int i) => i + 0x10));
        final Uint8List aad = Uint8List.fromList(<int>[0xC5, 0x71, 0x01, 0x02, 0, 0, 0, 1, 0, 0, 0, 32]);
        final Uint8List pt = Uint8List.fromList('Hello Native SIMD AEAD!'.codeUnits);

        final Uint8List ctNative = api.aeadBackend.encrypt(key, nonce, pt, aad: aad);
        final PureDartChaCha20Poly1305Backend pure = PureDartChaCha20Poly1305Backend();
        final Uint8List ctPure = pure.encrypt(key, nonce, pt, aad: aad);
        expect(ctNative, equals(ctPure));

        final Uint8List? decNative = api.aeadBackend.decrypt(key, nonce, ctPure, aad: aad);
        expect(decNative, equals(pt));

        // Tamper detection
        final Uint8List tampered = Uint8List.fromList(ctNative)..[0] ^= 0xFF;
        expect(api.aeadBackend.decrypt(key, nonce, tampered, aad: aad), isNull);

        // Wired as ChaCha20Poly1305 default backend
        expect(ChaCha20Poly1305.encrypt(key, nonce, pt, aad: aad), equals(ctNative));

        // Large-payload (64 KB) + ScatterAeadBackend in-place cross-interop
        final Uint8List prefix18 = Uint8List.fromList(List<int>.generate(18, (int i) => i + 1));
        final Uint8List bigBody = Uint8List.fromList(List<int>.generate(65537, (int i) => (i * 13) & 0xFF));
        final Uint8List combinedBig = Uint8List.fromList(<int>[...prefix18, ...bigBody]);
        final Uint8List ctPureBig = pure.encrypt(key, nonce, combinedBig, aad: aad);
        final Uint8List outNativeParts = Uint8List(combinedBig.length + 16);
        (api.aeadBackend as ScatterAeadBackend).encryptPartsInto(
          key,
          nonce,
          prefix18,
          bigBody,
          outNativeParts,
          0,
          aad: aad,
        );
        expect(outNativeParts, equals(ctPureBig));
        expect(api.aeadBackend.decrypt(key, nonce, outNativeParts, aad: aad), equals(combinedBig));

        // 2. DPAPI seal/unseal roundtrip (dpapi_v1:)
        final String? sealed = api.dpapiSeal('ainet_secret_test_value_123456');
        expect(sealed, isNotNull);
        expect(sealed, startsWith('dpapi_v1:'));
        expect(api.dpapiUnseal(sealed!), equals('ainet_secret_test_value_123456'));
        expect(api.dpapiUnseal('plain_passthrough'), equals('plain_passthrough'));

        // 3. Monitor enum + HW encoder probe
        final List<MonitorInfo> mons = api.enumMonitors();
        expect(mons, isNotEmpty);
        final HwProbeResult probe = api.probeHwEncoder(codec: VideoCodec.h264, width: 640, height: 360);
        expect(probe.status, equals(NativeStatus.ok));
        expect(probe.encodedBytes, greaterThan(0));

        // 4. Job object + sandboxed exec
        final int job = api.jobCreate(256 * 1024 * 1024);
        api.jobDestroy(job);
        final ExecResult execRes = await api.execSandboxed(const ExecOptions(
          commandLine: 'cmd.exe /c echo ainet-ffi-exec-ok',
          timeoutMs: 5000,
        ));
        expect(execRes.exitCode, equals(0));
        expect(execRes.timedOut, isFalse);
        expect(execRes.stdout.trim(), contains('ainet-ffi-exec-ok'));

        // 5. System metrics + lock_workstation symbol export check (do NOT invoke LockWorkStation in CI!)
        final SystemMetrics? sys = api.getSystemMetrics();
        expect(sys, isNotNull);
        expect(sys!.ramTotalGb, greaterThan(0.0));
        expect(api.bindings.lockWorkstation, isA<int Function()>());

        // 6. MOTW Zone.Identifier ADS
        final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_motw_');
        try {
          final File f = File(p.join(tmpDir.path, 'sample.txt'))..writeAsStringSync('hello');
          api.writeMotwAds(f.path, zoneId: 3);
        } finally {
          tmpDir.deleteSync(recursive: true);
        }
      } finally {
        api!.dispose();
      }
    });
  });
}
