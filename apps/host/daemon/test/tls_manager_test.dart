import 'dart:convert';
import 'dart:io';

import 'package:ainet_host/src/tls/tls_manager.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:test/test.dart';

void main() {
  group('TlsManager (pure-Dart ECDSA P-256)', () {
    test('generates valid SAN ECDSA P-256 cert/key accepted by dart:io SecurityContext and TLS handshake', () async {
      final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_tls_test_');
      try {
        final ({SecurityContext context, TlsCertMaterial material}) built =
            await TlsManager.buildServerSecurityContext(
          certDir: tmpDir,
          extraIps: const <String>['127.0.0.1'],
          hostnameOverride: 'test-host',
        );

        expect(built.material.fingerprintSha256Hex, hasLength(64));
        expect(built.material.sanIps, contains('127.0.0.1'));
        expect(built.material.daysRemaining, greaterThanOrEqualTo(360));

        // Ensure second call reuses the exact same certificate (no unnecessary regen)
        final TlsCertMaterial reused = await TlsManager.ensureCertificate(
          certDir: tmpDir,
          extraIps: const <String>['127.0.0.1'],
          hostnameOverride: 'test-host',
        );
        expect(reused.fingerprintSha256Hex, equals(built.material.fingerprintSha256Hex));

        // Bind a real TLS server and verify a real TLS client handshake + pin match
        final HttpServer server = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          built.context,
        );
        server.listen((HttpRequest req) async {
          req.response
            ..statusCode = HttpStatus.ok
            ..write('tls-ok');
          await req.response.close();
        });

        final HttpClient client = HttpClient();
        String? seenFp;
        client.badCertificateCallback = (X509Certificate cert, String host, int port) {
          seenFp = crypto_pkg.sha256.convert(cert.der).toString();
          return seenFp == built.material.fingerprintSha256Hex;
        };

        try {
          final HttpClientRequest req =
              await client.getUrl(Uri.parse('https://127.0.0.1:${server.port}/ping'));
          final HttpClientResponse res = await req.close();
          final String body = await utf8.decodeStream(res);
          expect(res.statusCode, equals(200));
          expect(body, equals('tls-ok'));
          expect(seenFp, equals(built.material.fingerprintSha256Hex));
        } finally {
          client.close(force: true);
          await server.close(force: true);
        }
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });
  });
}
