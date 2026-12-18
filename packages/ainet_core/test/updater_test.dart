import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/updater.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:test/test.dart';

class _FakeUpdateTransport implements UpdateTransport {
  final Map<String, ({Uint8List bytes, int statusCode})> responses;
  final Map<String, Uint8List> files;

  _FakeUpdateTransport({
    required this.responses,
    this.files = const <String, Uint8List>{},
  });

  @override
  Future<({Uint8List bytes, int statusCode})> getBytes(Uri uri) async {
    final hit = responses[uri.toString()];
    if (hit != null) return hit;
    return (bytes: Uint8List(0), statusCode: 404);
  }

  @override
  Future<void> downloadToFile({
    required Uri uri,
    required File partFile,
    int? expectedTotalBytes,
    void Function(int received, int total)? onProgress,
  }) async {
    final Uint8List? payload = files[uri.toString()];
    if (payload == null) {
      throw HttpException('404', uri: uri);
    }
    partFile.parent.createSync(recursive: true);
    partFile.writeAsBytesSync(payload, flush: true);
    onProgress?.call(payload.length, payload.length);
  }
}

void main() {
  group('SemVer 2.0.0 Comparator', () {
    test('orders stable, prerelease numeric, and prerelease alpha tags per SemVer 2.0.0', () {
      expect(compareSemver('0.130.0', '0.120.0'), 1);
      expect(compareSemver('0.130.0', '0.130.0-beta.2'), 1);
      expect(compareSemver('0.130.0-beta.2', '0.130.0-beta.1'), 1);
      expect(compareSemver('0.130.0-beta.10', '0.130.0-beta.2'), 1);
      expect(compareSemver('0.130.0-alpha', '0.130.0-1'), 1);
      expect(compareSemver('v0.130.0+build1', '0.130.0+build2'), 0);
    });
  });

  group('MultiMirrorReleaseFetcher & SHA-256 Verification', () {
    test('falls over bad mirror/signature to verified mirror and checks SHA-256', () async {
      final Uint8List artifactBytes =
          Uint8List.fromList(utf8.encode('PORTABLE_ZIP_PAYLOAD_DATA'));
      final String shaHex = crypto_pkg.sha256.convert(artifactBytes).toString();

      // Ed25519 keypair from Python interop vector
      const String pubKeyB64 = 'P3cI1fXMK8YztZ0rOi7ZLnR5IgxvCK3iCL682FgKuTs=';
      // Compute manifest matching sig below (from our Python signing test)
      final Map<String, dynamic> manifestMap = <String, dynamic>{
        'schemaVersion': 2,
        'version': '0.130.0',
        'channel': 'beta',
        'artifacts': <Map<String, dynamic>>[
          <String, dynamic>{'filename': 'app.apk', 'sizeBytes': 123},
        ],
      };
      // Wait — test full fetch fallback with the exact signed manifest vector:
      const String sigB64 =
          'SdCIlsHQ2i4z4CV089noE1FrIfuGhIvOqmzPyMSwROGRZB0L+0oij8QA/pBT6ZFOz5pcdfWw/gIn1b8G1Jv3Dw==';

      final _FakeUpdateTransport transport = _FakeUpdateTransport(
        responses: <String, ({Uint8List bytes, int statusCode})>{
          'https://bad-mirror.example/RELEASE_MANIFEST.json': (
            bytes: Uint8List.fromList(utf8.encode(jsonEncode(manifestMap))),
            statusCode: 200,
          ),
          'https://bad-mirror.example/RELEASE_MANIFEST.json.sig': (
            bytes: Uint8List.fromList(utf8.encode('AAAA')), // forged sig
            statusCode: 200,
          ),
          'https://good-mirror.example/RELEASE_MANIFEST.json': (
            bytes: Uint8List.fromList(utf8.encode(jsonEncode(manifestMap))),
            statusCode: 200,
          ),
          'https://good-mirror.example/RELEASE_MANIFEST.json.sig': (
            bytes: Uint8List.fromList(utf8.encode(sigB64)),
            statusCode: 200,
          ),
        },
        files: <String, Uint8List>{
          'https://good-mirror.example/AI_NetController_HostAgent_v0.130.0_win64_portable.zip':
              artifactBytes,
        },
      );

      final MultiMirrorReleaseFetcher fetcher = MultiMirrorReleaseFetcher(
        transport: transport,
        publicKeyB64: pubKeyB64,
      );

      final fetched = await fetcher.fetchVerifiedManifest(<ReleaseMirrorTarget>[
        ReleaseMirrorTarget(
          name: 'bad',
          manifestUri:
              Uri.parse('https://bad-mirror.example/RELEASE_MANIFEST.json'),
          sigUri:
              Uri.parse('https://bad-mirror.example/RELEASE_MANIFEST.json.sig'),
        ),
        ReleaseMirrorTarget(
          name: 'good',
          manifestUri:
              Uri.parse('https://good-mirror.example/RELEASE_MANIFEST.json'),
          sigUri:
              Uri.parse('https://good-mirror.example/RELEASE_MANIFEST.json.sig'),
        ),
      ]);
      expect(fetched.manifest.sourceMirror, 'good');
      expect(fetched.manifest.version, '0.130.0');

      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_updater_test_');
      try {
        final ReleaseArtifact art = ReleaseArtifact(
          filename: 'AI_NetController_HostAgent_v0.130.0_win64_portable.zip',
          kind: 'zip',
          abi: 'x86_64',
          platform: 'windows',
          sizeBytes: artifactBytes.length,
          sizeFormatted: '25 B',
          sha256: shaHex,
          downloadUrl:
              'https://good-mirror.example/AI_NetController_HostAgent_v0.130.0_win64_portable.zip',
        );
        final File dest = File('${tmp.path}${Platform.pathSeparator}dl.zip');
        await fetcher.downloadAndVerifyArtifact(
          manifest: fetched.manifest,
          artifact: art,
          destination: dest,
        );
        expect(dest.existsSync(), isTrue);
        expect(await verifyFileSha256(dest, shaHex), isTrue);
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });

  group('HostConfigStore Schema-v2 Migration & _extra Preservation', () {
    test('migrates v1 config, creates .pre-<ver>.bak, and preserves _extra keys', () {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_cfg_test_');
      try {
        final File cfgFile =
            File('${tmp.path}${Platform.pathSeparator}config.json');
        cfgFile.writeAsStringSync(
          jsonEncode(<String, dynamic>{
            'version': '0.120.0',
            'port': 8779,
            'pairing_token': 'ainet_${'ab' * 24}',
            'pairing_pin': '246810',
            'future_codec_flag': <String, bool>{'hevc': true},
          }),
        );

        final HostConfigStore store = HostConfigStore(cfgFile);
        final Map<String, dynamic> loaded = store.loadOrInitialize();

        expect(loaded['config_schema_version'], 2);
        expect(loaded['version'], HostConfigStore.defaultAppVersion);
        expect(loaded['port'], 8779);
        expect(loaded['require_hmac_auth'], isTrue);
        expect(loaded['require_aead'], isTrue);
        expect(loaded['require_tls'], isFalse);
        expect(
          (loaded['_extra'] as Map)['future_codec_flag'],
          equals(<String, bool>{'hevc': true}),
        );

        final File bakFile = File('${cfgFile.path}.pre-0.120.0.bak');
        expect(bakFile.existsSync(), isTrue);

        // Save & reload preserves _extra
        store.save(loaded);
        final Map<String, dynamic> reloaded = store.loadOrInitialize();
        expect(
          (reloaded['_extra'] as Map)['future_codec_flag'],
          equals(<String, bool>{'hevc': true}),
        );
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
