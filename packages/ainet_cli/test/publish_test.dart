import 'dart:convert';
import 'dart:io';

import 'package:ainet_cli/ainet_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Future<Directory> _stageFakeRelease(
  Directory baseDir, {
  String tag = 'v0.130.0',
  bool writeSums = true,
  bool corruptSums = false,
}) async {
  File(p.join(baseDir.path, 'VERSION.json')).writeAsStringSync(
    '${prettyJsonEncode(<String, dynamic>{'semver': tag.substring(1), 'androidVersionCode': 130000})}\n',
  );
  File(p.join(baseDir.path, 'PATCH_NOTES.md'))
      .writeAsStringSync('# Release $tag\n\nNotes body.');
  final Directory relDir =
      Directory(p.join(baseDir.path, 'public', 'releases', tag))
        ..createSync(recursive: true);
  final File exe = File(
    p.join(relDir.path, 'AI_NetController_HostAgent_${tag}_win64.exe'),
  )..writeAsBytesSync(utf8.encode('FAKE_WIN64_EXE_STREAM_PAYLOAD_1234567890'));
  final File apk = File(
    p.join(relDir.path, 'AI_NetController_${tag}_arm64-v8a.apk'),
  )..writeAsBytesSync(utf8.encode('FAKE_ANDROID_APK_STREAM_PAYLOAD_ABCDEFGHIJ'));

  if (writeSums) {
    final String exeSha = corruptSums ? ('0' * 64) : await sha256File(exe);
    final String apkSha = await sha256File(apk);
    File(p.join(relDir.path, 'SHA256SUMS.txt')).writeAsStringSync(
      '$exeSha  ${p.basename(exe.path)}\n$apkSha  ${p.basename(apk.path)}\n',
    );
  }
  return relDir;
}

void main() {
  group('publish command — offline dry-run, fail-closed checksums, and loopback streaming HTTP', () {
    test('publish --platform all --dry-run succeeds for verified staged release', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_publish_dry_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      await _stageFakeRelease(tmp);

      final StringBuffer out = StringBuffer();
      final StringBuffer err = StringBuffer();
      final int code = await AinetCliRunner(out: out, err: err).run(<String>[
        'publish',
        '--platform',
        'all',
        '--tag',
        'v0.130.0',
        '--dry-run',
        '--root',
        tmp.path,
      ]);
      expect(code, 0, reason: '$err$out');
      expect(out.toString(), contains('Dispatching release publisher for platform: github'));
      expect(out.toString(), contains('Dispatching release publisher for platform: gitlab'));
      expect(out.toString(), contains('[DRY-RUN] Artifact: AI_NetController_HostAgent_v0.130.0_win64.exe'));
    });

    test('publish fails closed when SHA256SUMS.txt mismatches or is missing', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_publish_chk_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      await _stageFakeRelease(tmp, corruptSums: true);

      final StringBuffer err = StringBuffer();
      final int code = await AinetCliRunner(out: StringBuffer(), err: err)
          .run(<String>[
        'publish',
        '--platform',
        'github',
        '--tag',
        'v0.130.0',
        '--dry-run',
        '--root',
        tmp.path,
      ]);
      expect(code, 1);
      expect(err.toString(), contains('SHA-256 mismatch'));
    });

    test('GitHub streaming HTTP upload creates release and streams binary bytes accurately', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_gh_http_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      await _stageFakeRelease(tmp);

      final Map<String, List<int>> uploadedAssets = <String, List<int>>{};
      final List<String> requestLog = <String>[];

      final HttpServer server =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final String baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((HttpRequest req) async {
        requestLog.add('${req.method} ${req.uri.path}');
        final List<int> bodyBytes =
            await req.fold<List<int>>(<int>[], (List<int> a, List<int> b) {
          a.addAll(b);
          return a;
        });

        if (req.method == 'GET' && req.uri.path == '/releases/tags/v0.130.0') {
          req.response.statusCode = 404;
          req.response.write('{"message":"Not Found"}');
        } else if (req.method == 'POST' && req.uri.path == '/releases') {
          req.response.statusCode = 201;
          req.response.write(
            jsonEncode(<String, dynamic>{
              'id': 42,
              'html_url': 'https://github.com/SemO2077/AI-NetController/releases/tag/v0.130.0',
              'upload_url': '$baseUrl/upload{?name,label}',
              'assets': <Object>[],
            }),
          );
        } else if (req.method == 'POST' && req.uri.path == '/upload') {
          final String name = req.uri.queryParameters['name'] ?? 'unknown';
          uploadedAssets[name] = bodyBytes;
          req.response.statusCode = 201;
          req.response.write(
            jsonEncode(<String, dynamic>{
              'browser_download_url': '$baseUrl/download/$name',
            }),
          );
        } else {
          req.response.statusCode = 400;
        }
        await req.response.close();
      });

      final StringBuffer out = StringBuffer();
      final StringBuffer err = StringBuffer();
      final int code = await publishGithubRelease(
        repoRoot: tmp,
        tag: 'v0.130.0',
        tokenOverride: 'test_gh_token',
        apiBaseOverride: baseUrl,
        allowLoopbackHttp: true,
        preferGhCli: false,
        out: out,
        err: err,
      );

      expect(code, 0, reason: '$err$out');
      expect(requestLog, contains('GET /releases/tags/v0.130.0'));
      expect(requestLog, contains('POST /releases'));
      expect(
        utf8.decode(uploadedAssets['AI_NetController_HostAgent_v0.130.0_win64.exe']!),
        'FAKE_WIN64_EXE_STREAM_PAYLOAD_1234567890',
      );
      expect(
        utf8.decode(uploadedAssets['AI_NetController_v0.130.0_arm64-v8a.apk']!),
        'FAKE_ANDROID_APK_STREAM_PAYLOAD_ABCDEFGHIJ',
      );
      expect(uploadedAssets.containsKey('SHA256SUMS.txt'), isTrue);
    });

    test('GitLab streaming HTTP upload handles Generic Packages PUT and 409 release update', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_gl_http_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      await _stageFakeRelease(tmp);

      final Map<String, List<int>> uploadedPackages = <String, List<int>>{};
      final List<String> linkedNames = <String>[];
      bool updatedMetadata = false;
      bool deletedOldLink = false;

      final HttpServer server =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final String baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((HttpRequest req) async {
        final List<int> bodyBytes =
            await req.fold<List<int>>(<int>[], (List<int> a, List<int> b) {
          a.addAll(b);
          return a;
        });

        if (req.method == 'PUT' &&
            req.uri.path.startsWith('/api/v4/projects/88645417/packages/generic/ainetcontroller/v0.130.0/')) {
          final String fname = req.uri.pathSegments.last;
          uploadedPackages[fname] = bodyBytes;
          req.response.statusCode = 201;
          req.response.write('{"message":"201 Created"}');
        } else if (req.method == 'POST' &&
            req.uri.path == '/api/v4/projects/88645417/releases') {
          // Simulate existing release -> 409 conflict
          req.response.statusCode = 409;
          req.response.write('{"message":"Release already exists"}');
        } else if (req.method == 'PUT' &&
            req.uri.path == '/api/v4/projects/88645417/releases/v0.130.0') {
          updatedMetadata = true;
          req.response.statusCode = 200;
          req.response.write('{}');
        } else if (req.method == 'GET' &&
            req.uri.path == '/api/v4/projects/88645417/releases/v0.130.0/assets/links') {
          req.response.statusCode = 200;
          req.response.write(
            jsonEncode(<Map<String, dynamic>>[
              <String, dynamic>{
                'id': 99,
                'name': 'Windows Host Agent (Standalone .EXE)',
              },
            ]),
          );
        } else if (req.method == 'DELETE' &&
            req.uri.path == '/api/v4/projects/88645417/releases/v0.130.0/assets/links/99') {
          deletedOldLink = true;
          req.response.statusCode = 200;
          req.response.write('{}');
        } else if (req.method == 'POST' &&
            req.uri.path == '/api/v4/projects/88645417/releases/v0.130.0/assets/links') {
          final Map<String, dynamic> item =
              Map<String, dynamic>.from(jsonDecode(utf8.decode(bodyBytes)) as Map);
          linkedNames.add(item['name'].toString());
          req.response.statusCode = 201;
          req.response.write('{}');
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final StringBuffer out = StringBuffer();
      final StringBuffer err = StringBuffer();
      final int code = await publishGitlabRelease(
        repoRoot: tmp,
        tag: 'v0.130.0',
        host: baseUrl,
        tokenOverride: 'test_gl_token',
        allowLoopbackHttp: true,
        preferGlabCli: false,
        out: out,
        err: err,
      );

      expect(code, 0, reason: '$err$out');
      expect(updatedMetadata, isTrue);
      expect(deletedOldLink, isTrue);
      expect(
        utf8.decode(uploadedPackages['AI_NetController_HostAgent_v0.130.0_win64.exe']!),
        'FAKE_WIN64_EXE_STREAM_PAYLOAD_1234567890',
      );
      expect(linkedNames, contains('Windows Host Agent (Standalone .EXE)'));
      expect(linkedNames, contains('Android arm64-v8a Companion (.APK)'));
      expect(linkedNames, contains('SHA-256 Checksums'));
    });
  });
}
