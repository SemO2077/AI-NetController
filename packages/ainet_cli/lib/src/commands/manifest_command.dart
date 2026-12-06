import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/updater.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../common.dart';
import '../ed25519_signer.dart';

/// Finds Android SDK `apksigner` binary if installed.
String? findApksigner({Map<String, String>? environment}) {
  final Map<String, String> env = environment ?? Platform.environment;
  final String exeName = Platform.isWindows ? 'apksigner.bat' : 'apksigner';
  final String? direct = which(exeName);
  if (direct != null) return direct;

  final List<String> sdkCandidates = <String>[
    env['ANDROID_HOME'] ?? '',
    env['ANDROID_SDK_ROOT'] ?? '',
    if (Platform.isWindows && (env['LOCALAPPDATA'] ?? '').isNotEmpty)
      p.join(env['LOCALAPPDATA']!, 'Android', 'Sdk'),
    p.join(env['HOME'] ?? env['USERPROFILE'] ?? '', 'Android', 'Sdk'),
  ];

  for (final String sdk in sdkCandidates) {
    if (sdk.trim().isEmpty) continue;
    final Directory btRoot = Directory(p.join(sdk, 'build-tools'));
    if (!btRoot.existsSync()) continue;
    final List<Directory> versions = btRoot
        .listSync()
        .whereType<Directory>()
        .toList()
      ..sort(
        (Directory a, Directory b) => compareVersionTuples(
          parseVersionTuple(p.basename(b.path)),
          parseVersionTuple(p.basename(a.path)),
        ),
      );
    for (final Directory verDir in versions) {
      final File cand = File(p.join(verDir.path, exeName));
      if (cand.existsSync()) return cand.path;
    }
  }
  return null;
}

Future<String> extractApkCertSha256(
  File apkPath, {
  Map<String, String>? environment,
}) async {
  final String? apksigner = findApksigner(environment: environment);
  if (apksigner == null || !apkPath.existsSync()) return '';
  try {
    final ProcessResult res = await Process.run(
      apksigner,
      <String>['verify', '--print-certs', apkPath.path],
      runInShell: Platform.isWindows && apksigner.toLowerCase().endsWith('.bat'),
    );
    if (res.exitCode == 0) {
      final RegExpMatch? m = RegExp(
        r'certificate SHA-256 digest:\s*([0-9a-fA-F]{64})',
      ).firstMatch(res.stdout.toString());
      if (m != null) {
        return m.group(1)!.toLowerCase();
      }
    }
  } catch (_) {
    // Ignore apksigner failures when probing best-effort
  }
  return '';
}

Future<String> resolveAndroidCertSha256(
  Directory relDir,
  String relTag, {
  String explicitSha256 = '',
  Map<String, String>? environment,
}) async {
  if (explicitSha256.trim().isNotEmpty) {
    return explicitSha256.trim().toLowerCase();
  }
  final Map<String, String> env = environment ?? Platform.environment;
  final String envSha = (env['AI_ANDROID_CERT_SHA256'] ?? '').trim();
  if (envSha.isNotEmpty) {
    return envSha.toLowerCase();
  }

  for (final String candName in <String>[
    'AI_NetController_${relTag}_arm64-v8a.apk',
    'AI_NetController_$relTag.apk',
  ]) {
    final File cand = File(p.join(relDir.path, candName));
    if (cand.existsSync()) {
      final String extracted = await extractApkCertSha256(
        cand,
        environment: env,
      );
      if (extracted.isNotEmpty) return extracted;
    }
  }

  final Map<String, String> keysEnv = loadKeysEnv(
    getKeysDir(environment: env),
  );
  final String fromKeys = (keysEnv['AI_ANDROID_CERT_SHA256'] ?? '').trim();
  if (fromKeys.isNotEmpty) {
    return fromKeys.toLowerCase();
  }
  return '';
}

/// Loads an Ed25519 32-byte seed from explicit file, env vars, or `keys.env`.
Uint8List? loadEd25519PrivateSeed({
  File? explicitKeyPath,
  Map<String, String>? environment,
}) {
  if (explicitKeyPath != null) {
    return Ed25519Signer.parsePrivateKeyBytes(explicitKeyPath.readAsBytesSync());
  }

  final Map<String, String> env = environment ?? Platform.environment;
  final String keyB64 = (env['AI_MANIFEST_ED25519_KEY_B64'] ?? '').trim();
  if (keyB64.isNotEmpty) {
    return Ed25519Signer.parsePrivateKeyBytes(base64Decode(keyB64));
  }

  final String envPath = (env['AI_MANIFEST_ED25519_KEY'] ?? '').trim();
  if (envPath.isNotEmpty) {
    final File f = File(envPath);
    if (f.existsSync()) {
      return Ed25519Signer.parsePrivateKeyBytes(f.readAsBytesSync());
    }
  }

  final Directory keysDir = getKeysDir(environment: env);
  final Map<String, String> keysEnv = loadKeysEnv(keysDir);
  for (final String candStr in <String>[
    keysEnv['AI_MANIFEST_ED25519_KEY'] ?? '',
    p.join(keysDir.path, 'release_manifest_ed25519.key'),
  ]) {
    if (candStr.trim().isNotEmpty) {
      final File f = File(candStr);
      if (f.existsSync()) {
        return Ed25519Signer.parsePrivateKeyBytes(f.readAsBytesSync());
      }
    }
  }
  return null;
}

/// Signs [manifestData] using canonical JSON bytes and writes `RELEASE_MANIFEST.json.sig`.
String? signManifestData(
  Map<String, dynamic> manifestData,
  File sigPath, {
  required Directory repoRoot,
  File? ed25519KeyPath,
  bool requireSignature = false,
  Map<String, String>? environment,
  StringSink? out,
}) {
  final StringSink stdoutSink = out ?? stdout;
  final Uint8List? seed = loadEd25519PrivateSeed(
    explicitKeyPath: ed25519KeyPath,
    environment: environment,
  );
  if (seed == null) {
    const String msg =
        'Ed25519 manifest signing key not found; RELEASE_MANIFEST.json.sig was not written.';
    if (requireSignature) {
      throw StateError(msg);
    }
    stdoutSink.writeln('[WARN] $msg');
    return null;
  }

  final Uint8List payload = canonicalManifestBytes(manifestData);
  final Uint8List sigBytes = Ed25519Signer.sign(seed: seed, message: payload);
  final String sigB64 = base64Encode(sigBytes);

  final Map<String, dynamic> versionMeta = loadVersionManifest(repoRoot);
  String expectedPubB64 =
      (versionMeta['releaseManifestEd25519PubkeyB64'] ?? '').toString().trim();
  final Uint8List derivedPub = Ed25519Signer.publicKeyFromSeed(seed);
  final String derivedPubB64 = base64Encode(derivedPub);

  if (expectedPubB64.isNotEmpty) {
    final bool verified = verifyManifestSignature(
      payload,
      sigB64,
      expectedPubB64,
    );
    if (!verified) {
      throw StateError(
        'Generated Ed25519 signature did not verify against VERSION.json '
        'releaseManifestEd25519PubkeyB64 ($expectedPubB64 vs derived $derivedPubB64).',
      );
    }
  } else {
    expectedPubB64 = derivedPubB64;
  }

  atomicWriteTextSync(sigPath, '$sigB64\n');
  final String preview = expectedPubB64.length >= 12
      ? expectedPubB64.substring(0, 12)
      : expectedPubB64;
  stdoutSink.writeln(
    '[OK] Signed ${p.basename(sigPath.path)} with Ed25519 (pubkey=$preview...)',
  );
  return sigB64;
}

/// Regenerates `SHA256SUMS.txt`, schema-v2 `RELEASE_MANIFEST.json`, and `.sig`.
Future<Map<String, dynamic>> updateReleaseManifest({
  required Directory repoRoot,
  required String relTag,
  Directory? releaseDirOverride,
  String androidCertSha256 = '',
  File? ed25519KeyPath,
  bool requireSignature = false,
  String publishedAt = '',
  Map<String, String>? environment,
  StringSink? out,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final Map<String, String> env = environment ?? Platform.environment;
  final String validTag = validateReleaseTag(relTag);
  final Directory relDir =
      releaseDirOverride ?? resolveReleaseDir(repoRoot, validTag);
  relDir.createSync(recursive: true);

  final File arm64Apk = File(
    p.join(relDir.path, 'AI_NetController_${validTag}_arm64-v8a.apk'),
  );
  final File univApk = File(
    p.join(relDir.path, 'AI_NetController_$validTag.apk'),
  );
  if (arm64Apk.existsSync() && !univApk.existsSync()) {
    stdoutSink.writeln(
      '[WARN] Universal APK missing (${p.basename(univApk.path)}); '
      'not aliasing arm64-v8a split APK to avoid mislabeling ABI coverage.',
    );
  }

  final File patchNotesSrc = File(p.join(repoRoot.path, 'PATCH_NOTES.md'));
  final File patchNotesDst = File(p.join(relDir.path, 'PATCH_NOTES.md'));
  if (patchNotesSrc.existsSync() &&
      (validTag == getReleaseTag(repoRoot) || !patchNotesDst.existsSync())) {
    patchNotesSrc.copySync(patchNotesDst.path);
  }

  final Map<String, dynamic> versionMeta = loadVersionManifest(repoRoot);
  final String semver =
      validTag.startsWith('v') ? validTag.substring(1) : validTag;
  int verCode = versionNameAndCode(validTag).versionCode;
  if ((versionMeta['semver'] ?? '').toString().trim() == semver &&
      versionMeta['androidVersionCode'] != null) {
    verCode = int.parse(versionMeta['androidVersionCode'].toString());
  }

  final String githubRepo =
      (env['GITHUB_REPOSITORY'] ?? '').trim().isNotEmpty
          ? env['GITHUB_REPOSITORY']!.trim()
          : kDefaultGithubRepo;
  final String rawGitlabHost =
      (env['CI_SERVER_URL'] ?? '').trim().isNotEmpty
          ? env['CI_SERVER_URL']!.trim()
          : kDefaultGitlabHost;
  final String gitlabHost = rawGitlabHost.endsWith('/')
      ? rawGitlabHost.substring(0, rawGitlabHost.length - 1)
      : rawGitlabHost;
  final String gitlabProject =
      (env['CI_PROJECT_ID'] ?? '').trim().isNotEmpty
          ? env['CI_PROJECT_ID']!.trim()
          : kDefaultGitlabProject;

  final String encodedProject = urlQuoteStrict(gitlabProject);
  final String encodedTag = urlQuoteStrict(validTag);

  final String githubBase =
      'https://github.com/$githubRepo/releases/download/$encodedTag';
  final String gitlabBase =
      '$gitlabHost/api/v4/projects/$encodedProject/packages/generic/ainetcontroller/$encodedTag';
  final String localBase = '/releases/$validTag';

  final List<Map<String, dynamic>> artifacts = <Map<String, dynamic>>[];
  final List<String> sumsLines = <String>[];

  for (final ({String filename, String platform, String kind, String abi}) spec
      in artifactSpecsForTag(validTag)) {
    final File fpath = File(p.join(relDir.path, spec.filename));
    if (!fpath.existsSync()) continue;
    final int sizeBytes = fpath.lengthSync();
    final String digest = await sha256File(fpath);
    sumsLines.add('$digest  ${spec.filename}');
    final String encodedFname = urlQuoteStrict(spec.filename);
    artifacts.add(<String, dynamic>{
      'filename': spec.filename,
      'kind': spec.kind,
      'abi': spec.abi,
      'platform': spec.platform,
      'sizeBytes': sizeBytes,
      'sizeFormatted': formatSize(sizeBytes),
      'sha256': digest,
      'downloadUrl': '$localBase/${spec.filename}',
      'mirrors': <String, String>{
        'github': '$githubBase/$encodedFname',
        'gitlab': '$gitlabBase/$encodedFname',
        'local': '$localBase/${spec.filename}',
      },
    });
  }

  final File sumsPath = File(p.join(relDir.path, 'SHA256SUMS.txt'));
  atomicWriteTextSync(
    sumsPath,
    sumsLines.isEmpty ? '' : '${sumsLines.join('\n')}\n',
  );

  final String certSha256 = await resolveAndroidCertSha256(
    relDir,
    validTag,
    explicitSha256: androidCertSha256,
    environment: env,
  );

  final String defaultChannel =
      (semver.contains('beta') || semver.startsWith('0.')) ? 'beta' : 'stable';
  final String rawChannel = (versionMeta['channel'] ?? '').toString().trim();
  final int protocolVersion = versionMeta['protocolVersion'] != null
      ? int.parse(versionMeta['protocolVersion'].toString())
      : 3;

  final Map<String, dynamic> manifestData = <String, dynamic>{
    'schemaVersion': 2,
    'version': semver,
    'tag': validTag,
    'releaseName': 'AI NetController $validTag (${formatBetaLabel(validTag)})',
    'channel': rawChannel.isNotEmpty ? rawChannel : defaultChannel,
    'protocolVersion': protocolVersion,
    'minCompatibleClient':
        (versionMeta['minCompatibleClient'] ?? semver).toString(),
    'minCompatibleAgent':
        (versionMeta['minCompatibleAgent'] ?? semver).toString(),
    'androidVersionCode': verCode,
    'androidCertSha256': certSha256,
    'publishedAt': publishedAt.isNotEmpty
        ? publishedAt
        : DateTime.now().toUtc().toIso8601String(),
    'mirrors': <String, String>{
      'github': githubBase,
      'gitlab': gitlabBase,
      'local': localBase,
    },
    'artifacts': artifacts,
  };

  final File manifestPath = File(p.join(relDir.path, 'RELEASE_MANIFEST.json'));
  atomicWriteTextSync(
    manifestPath,
    '${prettyJsonEncode(manifestData, sortKeys: true, ensureAscii: true)}\n',
  );

  signManifestData(
    manifestData,
    File(p.join(relDir.path, 'RELEASE_MANIFEST.json.sig')),
    repoRoot: repoRoot,
    ed25519KeyPath: ed25519KeyPath,
    requireSignature: requireSignature,
    environment: env,
    out: stdoutSink,
  );

  stdoutSink.writeln('[SUCCESS] Checksums and schema-v2 manifest regenerated:');
  for (final Map<String, dynamic> a in artifacts) {
    final String sha = a['sha256'] as String;
    stdoutSink.writeln(
      "  ${a['filename']}: ${a['sizeFormatted']} [${a['abi']}] (SHA-256: ${sha.substring(0, 16)}...)",
    );
  }
  return manifestData;
}

class ManifestCommand extends Command<int> {
  ManifestCommand({this.out, this.err}) {
    argParser
      ..addOption('tag', help: 'Target release tag (defaults to VERSION.json).')
      ..addOption(
        'android-cert-sha256',
        defaultsTo: '',
        help: 'Override Android signing certificate SHA-256.',
      )
      ..addOption('ed25519-key', help: 'Path to Ed25519 private key.')
      ..addFlag(
        'require-signature',
        negatable: false,
        help: 'Fail closed if Ed25519 signing key is missing.',
      )
      ..addOption(
        'published-at',
        defaultsTo: '',
        help: 'Explicit ISO-8601 UTC publishedAt timestamp (for deterministic builds).',
      )
      ..addOption('root', help: 'Override repository root directory.');
  }

  final StringSink? out;
  final StringSink? err;

  @override
  String get name => 'manifest';

  @override
  String get description =>
      'Regenerate SHA256SUMS.txt, schema-v2 RELEASE_MANIFEST.json, and Ed25519 .sig.';

  @override
  Future<int> run() async {
    final StringSink stderrSink = err ?? stderr;
    try {
      final Directory repoRoot = resolveRepoRoot(argResults!['root'] as String?);
      final String? tagArg = argResults!['tag'] as String?;
      final String relTag =
          (tagArg != null && tagArg.trim().isNotEmpty)
              ? tagArg.trim()
              : getReleaseTag(repoRoot);
      final String? keyArg = argResults!['ed25519-key'] as String?;
      await updateReleaseManifest(
        repoRoot: repoRoot,
        relTag: relTag,
        androidCertSha256: argResults!['android-cert-sha256'] as String,
        ed25519KeyPath:
            (keyArg != null && keyArg.trim().isNotEmpty) ? File(keyArg) : null,
        requireSignature: argResults!['require-signature'] as bool,
        publishedAt: argResults!['published-at'] as String,
        out: out,
      );
      return 0;
    } catch (e) {
      stderrSink.writeln('[ERROR] $e');
      return 2;
    }
  }
}
