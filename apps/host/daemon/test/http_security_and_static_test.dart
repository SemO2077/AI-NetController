import 'dart:convert';
import 'dart:io';

import 'package:ainet_host/ainet_host.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('HttpSecurity & StaticFileServer', () {
    test('isTrustedControlHostHeader blocks DNS rebinding and allows loopback', () {
      expect(isTrustedControlHostHeader('localhost:3000'), isTrue);
      expect(isTrustedControlHostHeader('127.0.0.1:3000'), isTrue);
      expect(isTrustedControlHostHeader('[::1]:3000'), isTrue);
      expect(isTrustedControlHostHeader('evil.attacker.com:3000'), isFalse);
      expect(isTrustedControlHostHeader('127.0.0.1.evil.com'), isFalse);
      expect(isTrustedControlHostHeader('localhost@evil.com'), isFalse);
      expect(isTrustedControlHostHeader(''), isFalse);
      expect(isTrustedControlHostHeader(null), isFalse);
    });

    test('StaticFileServer negotiates .br over .gz, handles plain fallback, and SPA routes', () async {
      final Directory dist = Directory.systemTemp.createTempSync('ainet_dist_');
      try {
        File(p.join(dist.path, 'index.html')).writeAsStringSync('<html>SPA</html>');
        File(p.join(dist.path, 'app.js')).writeAsStringSync('console.log("plain");');
        File(p.join(dist.path, 'app.js.gz')).writeAsBytesSync(<int>[1, 2, 3, 4]);
        File(p.join(dist.path, 'app.js.br')).writeAsBytesSync(<int>[9, 8, 7]);

        final StaticFileServer staticSrv = StaticFileServer(rootDir: dist);
        final HttpServer server =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((HttpRequest req) async {
          await staticSrv.serve(req);
        });

        final HttpClient client = HttpClient()..autoUncompress = false;
        try {
          // 1. Accept-Encoding: gzip, br -> serves .br
          final HttpClientRequest r1 =
              await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}/app.js'));
          r1.headers.set('Accept-Encoding', 'gzip, br');
          final HttpClientResponse res1 = await r1.close();
          final List<int> b1 = await res1.fold<List<int>>(<int>[], (a, c) => a..addAll(c));
          expect(res1.statusCode, equals(200));
          expect(res1.headers.value('content-encoding'), equals('br'));
          expect(b1, equals(<int>[9, 8, 7]));

          // 2. Accept-Encoding: gzip -> serves .gz
          final HttpClientRequest r2 =
              await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}/app.js'));
          r2.headers.set('Accept-Encoding', 'gzip');
          final HttpClientResponse res2 = await r2.close();
          final List<int> b2 = await res2.fold<List<int>>(<int>[], (a, c) => a..addAll(c));
          expect(res2.statusCode, equals(200));
          expect(res2.headers.value('content-encoding'), equals('gzip'));
          expect(b2, equals(<int>[1, 2, 3, 4]));

          // 3. Accept-Encoding: identity -> serves plain
          final HttpClientRequest r3 =
              await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}/app.js'));
          r3.headers.set('Accept-Encoding', 'identity');
          final HttpClientResponse res3 = await r3.close();
          final String b3 = await utf8.decodeStream(res3);
          expect(res3.statusCode, equals(200));
          expect(res3.headers.value('content-encoding'), isNull);
          expect(b3, equals('console.log("plain");'));

          // 4. SPA fallback
          final HttpClientRequest r4 = await client
              .getUrl(Uri.parse('http://127.0.0.1:${server.port}/dashboard/hosts'));
          final HttpClientResponse res4 = await r4.close();
          expect(await utf8.decodeStream(res4), equals('<html>SPA</html>'));
        } finally {
          client.close(force: true);
          await server.close(force: true);
        }
      } finally {
        dist.deleteSync(recursive: true);
      }
    });
  });
}
