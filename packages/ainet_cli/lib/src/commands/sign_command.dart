import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../common.dart';
import '../ed25519_signer.dart';
import 'manifest_command.dart';

const String kAndroidKeyAlias = 'ainet_release';
const String kWindowsSubjectCn = 'AI NetController';
const String kDefaultTimestampUrl = 'http://timestamp.digicert.com';
const Set<String> kSignableExtensions = <String>{'.exe', '.dll', '.pyd', '.msix'};

/// Generates a URL-safe random secret matching Python `secrets.token_urlsafe(24)`.
String generateRandomSecret({int numBytes = 24}) {
  final Random rng = Random.secure();
  final Uint8List bytes = Uint8List(numBytes);
  for (int i = 0; i < numBytes; i++) {
    bytes[i] = rng.nextInt(256);
  }
  return base64UrlEncode(bytes).replaceAll('=', '');
}

/// Locates `openssl` binary on PATH or standard Git-for-Windows locations.
String? findOpenSsl() {
  final String? direct = which('openssl');
  if (direct != null) return direct;
  if (Platform.isWindows) {
    final String pf = Platform.environment['ProgramFiles'] ?? r'C:\Program Files';
    for (final String rel in <String>[
      r'Git\ucrt64\bin\openssl.exe',
      r'Git\usr\bin\openssl.exe',
      r'Git\mingw64\bin\openssl.exe',
      r'OpenSSL-Win64\bin\openssl.exe',
    ]) {
      final File f = File(p.join(pf, rel));
      if (f.existsSync()) return f.path;
    }
  }
  return null;
}

/// Locates JDK `keytool` binary on PATH, JAVA_HOME, or common JDK/Android Studio installs.
String? findKeytool({Map<String, String>? environment}) {
  final Map<String, String> env = environment ?? Platform.environment;
  final String exe = Platform.isWindows ? 'keytool.exe' : 'keytool';
  final String javaHome = (env['JAVA_HOME'] ?? '').trim();
  if (javaHome.isNotEmpty) {
    final File f = File(p.join(javaHome, 'bin', exe));
    if (f.existsSync()) return f.path;
  }
  final String? direct = which('keytool');
  if (direct != null) return direct;
  if (Platform.isWindows) {
    final String localApp = env['LOCALAPPDATA'] ?? '';
    for (final String base in <String>[
      r'C:\Program Files\Android\Android Studio\jbr',
      if (localApp.isNotEmpty) p.join(localApp, 'Programs', 'Temurin-21'),
      if (localApp.isNotEmpty) p.join(localApp, 'Programs', 'Temurin-17'),
      r'C:\Program Files\Eclipse Adoptium\jdk-21',
    ]) {
      final File f = File(p.join(base, 'bin', exe));
      if (f.existsSync()) return f.path;
    }
  }
  return null;
}

/// Locates Windows SDK x64 executable (e.g., `signtool.exe`, `makeappx.exe`).
String? findWindowsSdkTool(String toolName) {
  final String? direct = which(toolName);
  if (direct != null) return direct;
  if (!Platform.isWindows) return null;

  final String pfX86 =
      Platform.environment['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)';
  final Directory sdkBin = Directory(p.join(pfX86, 'Windows Kits', '10', 'bin'));
  if (!sdkBin.existsSync()) return null;

  final List<File> candidates = <File>[];
  for (final FileSystemEntity entity in sdkBin.listSync(recursive: true)) {
    if (entity is File &&
        p.basename(entity.path).toLowerCase() == toolName.toLowerCase()) {
      final List<String> parts =
          p.split(entity.path).map((String s) => s.toLowerCase()).toList();
      if (parts.contains('x64')) {
        candidates.add(entity);
      }
    }
  }
  candidates.sort(
    (File a, File b) => compareVersionTuples(
      parseVersionTuple(b.path),
      parseVersionTuple(a.path),
    ),
  );
  return candidates.isNotEmpty ? candidates.first.path : null;
}

/// Extracts SHA-256 certificate fingerprint (lowercase 64 hex) from a PKCS#12 file
/// using `openssl` or `keytool`.
Future<String?> _extractP12CertSha256(
  File p12Path,
  String password, {
  String? openSslBin,
  String? keytoolBin,
}) async {
  if (openSslBin != null) {
    final ProcessResult res = await Process.run(openSslBin, <String>[
      'pkcs12',
      '-in',
      p12Path.path,
      '-clcerts',
      '-nokeys',
      '-passin',
      'pass:$password',
    ]);
    if (res.exitCode == 0) {
      final String pem = res.stdout.toString();
      final Process x509 = await Process.start(openSslBin, <String>[
        'x509',
        '-noout',
        '-fingerprint',
        '-sha256',
      ]);
      x509.stdin.write(pem);
      await x509.stdin.close();
      final String outStr = await utf8.decodeStream(x509.stdout);
      final int code = await x509.exitCode;
      if (code == 0) {
        final RegExpMatch? m = RegExp(
          r'sha-?256\s+fingerprint\s*=\s*([0-9A-Fa-f:]+)',
          caseSensitive: false,
        ).firstMatch(outStr);
        if (m != null) {
          return m.group(1)!.replaceAll(':', '').toLowerCase();
        }
      }
    }
  }

  if (keytoolBin != null) {
    final ProcessResult res = await Process.run(keytoolBin, <String>[
      '-list',
      '-v',
      '-storetype',
      'PKCS12',
      '-keystore',
      p12Path.path,
      '-storepass',
      password,
    ]);
    if (res.exitCode == 0) {
      final RegExpMatch? m = RegExp(
        r'SHA256:\s*([0-9A-Fa-f:]+)',
      ).firstMatch(res.stdout.toString());
      if (m != null) {
        return m.group(1)!.replaceAll(':', '').toLowerCase();
      }
    }
  }
  return null;
}

/// Generates a self-signed RSA PKCS#12 keystore via `openssl` (preferred),
/// `keytool` (for Android keystore), or PowerShell `New-SelfSignedCertificate`
/// (for Windows Authenticode PFX).
///
/// Dart's standard library does not include X.509 certificate / PKCS#12 ASN.1
/// builders, so key generation delegates cleanly to platform PKI tools.
Future<String> _generatePkcs12Keystore({
  required File targetPath,
  required String alias,
  required String password,
  required int keyBits,
  required int validityDays,
  required bool codeSigning,
  String? openSslBin,
  String? keytoolBin,
}) async {
  // 1. Prefer OpenSSL: works consistently across Windows (Git OpenSSL), Linux, macOS
  //    and supports both Android (RSA-4096) and Authenticode Code Signing EKU (RSA-3072).
  if (openSslBin != null) {
    final Directory tmpDir = Directory.systemTemp.createTempSync('ainet_pki_');
    try {
      final File keyFile = File(p.join(tmpDir.path, 'key.pem'));
      final File certFile = File(p.join(tmpDir.path, 'cert.pem'));
      final File extFile = File(p.join(tmpDir.path, 'ext.cnf'));
      final StringBuffer extBuf = StringBuffer()
        ..writeln('[req]')
        ..writeln('distinguished_name = dn')
        ..writeln('x509_extensions = v3_ext')
        ..writeln('prompt = no')
        ..writeln('[dn]')
        ..writeln('CN = $kWindowsSubjectCn')
        ..writeln('O = AI_NetController')
        ..writeln('C = BG')
        ..writeln('[v3_ext]')
        ..writeln('basicConstraints = critical, CA:FALSE')
        ..writeln('subjectKeyIdentifier = hash')
        ..writeln('keyUsage = critical, digitalSignature');
      if (codeSigning) {
        extBuf.writeln('extendedKeyUsage = codeSigning');
      }
      extFile.writeAsStringSync(extBuf.toString());

      final ProcessResult reqRes = await Process.run(openSslBin, <String>[
        'req',
        '-x509',
        '-newkey',
        'rsa:$keyBits',
        '-keyout',
        keyFile.path,
        '-out',
        certFile.path,
        '-days',
        '$validityDays',
        '-nodes',
        '-sha256',
        '-config',
        extFile.path,
      ]);
      if (reqRes.exitCode != 0) {
        throw StateError(
          'openssl req failed (exit ${reqRes.exitCode}): ${reqRes.stderr}',
        );
      }

      final File tmpP12 = File(p.join(tmpDir.path, 'out.p12'));
      final ProcessResult p12Res = await Process.run(openSslBin, <String>[
        'pkcs12',
        '-export',
        '-inkey',
        keyFile.path,
        '-in',
        certFile.path,
        '-name',
        alias,
        '-out',
        tmpP12.path,
        '-passout',
        'pass:$password',
      ]);
      if (p12Res.exitCode != 0) {
        throw StateError(
          'openssl pkcs12 export failed (exit ${p12Res.exitCode}): ${p12Res.stderr}',
        );
      }

      atomicWriteBytesSync(targetPath, tmpP12.readAsBytesSync());
      await hardenPathAcl(targetPath.path, isDirectory: false);

      final ProcessResult fpRes = await Process.run(openSslBin, <String>[
        'x509',
        '-in',
        certFile.path,
        '-noout',
        '-fingerprint',
        '-sha256',
      ]);
      final RegExpMatch? m = RegExp(
        r'sha-?256\s+fingerprint\s*=\s*([0-9A-Fa-f:]+)',
        caseSensitive: false,
      ).firstMatch(fpRes.stdout.toString());
      if (m == null) {
        throw StateError(
          'Failed to extract SHA-256 fingerprint from generated cert (stdout=${fpRes.stdout}, stderr=${fpRes.stderr}).',
        );
      }
      return m.group(1)!.replaceAll(':', '').toLowerCase();
    } finally {
      if (tmpDir.existsSync()) {
        tmpDir.deleteSync(recursive: true);
      }
    }
  }

  // 2. Fallback: JDK `keytool` (supports RSA-4096 PKCS12 and EKU extension).
  if (keytoolBin != null) {
    if (targetPath.existsSync()) targetPath.deleteSync();
    final List<String> args = <String>[
      '-genkeypair',
      '-v',
      '-storetype',
      'PKCS12',
      '-keystore',
      targetPath.path,
      '-alias',
      alias,
      '-keyalg',
      'RSA',
      '-keysize',
      '$keyBits',
      '-sigalg',
      'SHA256withRSA',
      '-validity',
      '$validityDays',
      '-dname',
      'CN=$kWindowsSubjectCn, O=AI_NetController, C=BG',
      '-storepass',
      password,
      '-keypass',
      password,
      '-ext',
      'BasicConstraints:critical=ca:false',
      '-ext',
      'KeyUsage:critical=digitalSignature',
      if (codeSigning) ...<String>['-ext', 'ExtendedKeyUsage=codeSigning'],
    ];
    final ProcessResult res = await Process.run(keytoolBin, args);
    if (res.exitCode != 0) {
      throw StateError(
        'keytool -genkeypair failed (exit ${res.exitCode}): ${res.stderr}',
      );
    }
    await hardenPathAcl(targetPath.path, isDirectory: false);
    final String? sha = await _extractP12CertSha256(
      targetPath,
      password,
      keytoolBin: keytoolBin,
    );
    if (sha == null) {
      throw StateError('Unable to extract SHA-256 fingerprint via keytool.');
    }
    return sha;
  }

  throw StateError(
    'Neither openssl nor JDK keytool was found on PATH. '
    'Install Git for Windows (bundles openssl), OpenSSL, or JDK 17+ to generate PKCS#12 keystores.',
  );
}

/// Ensures the Ed25519 keypair exists in pure Dart (PKCS#8 PEM + raw base64 pubkey).
Future<({File privPath, File pubPath, String pubB64})> ensureEd25519Keypair(
  Directory keysDir, {
  bool force = false,
}) async {
  final File privPath = File(p.join(keysDir.path, 'release_manifest_ed25519.key'));
  final File pubPath = File(p.join(keysDir.path, 'release_manifest_ed25519.pub'));

  final Uint8List seed;
  if (privPath.existsSync() && !force) {
    seed = Ed25519Signer.parsePrivateKeyBytes(privPath.readAsBytesSync());
  } else {
    seed = Ed25519Signer.generateSeed();
    final String pem = Ed25519Signer.encodePkcs8Pem(seed);
    atomicWriteTextSync(privPath, pem);
    await hardenPathAcl(privPath.path, isDirectory: false);
  }

  final Uint8List pubBytes = Ed25519Signer.publicKeyFromSeed(seed);
  final String pubB64 = base64Encode(pubBytes);
  atomicWriteTextSync(pubPath, '$pubB64\n');
  return (privPath: privPath, pubPath: pubPath, pubB64: pubB64);
}

/// Idempotently initializes persistent local signing keys outside git,
/// mirroring `scripts/setup_signing_keys.py`.
Future<Map<String, String>> setupSigningKeys({
  required Directory repoRoot,
  Directory? keysDirOverride,
  bool force = false,
  bool updateVersionJson = true,
  bool ed25519Only = false,
  Map<String, String>? environment,
}) async {
  final Directory targetDir =
      (keysDirOverride ?? getKeysDir(environment: environment)).absolute;
  targetDir.createSync(recursive: true);
  await hardenPathAcl(targetDir.path, isDirectory: true);

  final Map<String, String> existingEnv = loadKeysEnv(targetDir);
  final String? openSsl = findOpenSsl();
  final String? keytool = findKeytool(environment: environment);

  // 1. Ed25519 manifest signing keypair (100% pure Dart, zero external deps).
  final ({File privPath, File pubPath, String pubB64}) ed =
      await ensureEd25519Keypair(targetDir, force: force);

  // 2. Android PKCS#12 keystore (RSA-4096, 30 years).
  final File androidKs = File(p.join(targetDir.path, 'android_release.p12'));
  final String androidAlias =
      (existingEnv['AI_ANDROID_KEY_ALIAS'] ?? '').trim().isNotEmpty
          ? existingEnv['AI_ANDROID_KEY_ALIAS']!.trim()
          : kAndroidKeyAlias;
  String androidPass = (existingEnv['AI_ANDROID_KEYSTORE_PASS'] ?? '').trim();
  String androidCertSha256 =
      (existingEnv['AI_ANDROID_CERT_SHA256'] ?? '').trim().toLowerCase();

  if (!ed25519Only) {
    bool reusedAndroid = false;
    if (androidKs.existsSync() && androidPass.isNotEmpty && !force) {
      final String? sha = await _extractP12CertSha256(
        androidKs,
        androidPass,
        openSslBin: openSsl,
        keytoolBin: keytool,
      );
      if (sha != null) {
        androidCertSha256 = sha;
        reusedAndroid = true;
      }
    }
    if (!reusedAndroid) {
      androidPass = generateRandomSecret();
      androidCertSha256 = await _generatePkcs12Keystore(
        targetPath: androidKs,
        alias: androidAlias,
        password: androidPass,
        keyBits: 4096,
        validityDays: 365 * 30,
        codeSigning: false,
        openSslBin: openSsl,
        keytoolBin: keytool,
      );
    }
  }

  // 3. Windows Code Signing PFX (RSA-3072, 10 years, Code Signing EKU).
  final File winPfx = File(p.join(targetDir.path, 'windows_dev_codesign.pfx'));
  String winPfxPass = (existingEnv['AI_CODESIGN_PFX_PASSWORD'] ?? '').trim();
  if (!ed25519Only) {
    bool reusedWin = false;
    if (winPfx.existsSync() && winPfxPass.isNotEmpty && !force) {
      final String? sha = await _extractP12CertSha256(
        winPfx,
        winPfxPass,
        openSslBin: openSsl,
        keytoolBin: keytool,
      );
      if (sha != null) {
        reusedWin = true;
      }
    }
    if (!reusedWin) {
      winPfxPass = generateRandomSecret();
      await _generatePkcs12Keystore(
        targetPath: winPfx,
        alias: kWindowsSubjectCn,
        password: winPfxPass,
        keyBits: 3072,
        validityDays: 365 * 10,
        codeSigning: true,
        openSslBin: openSsl,
        keytoolBin: keytool,
      );
    }
  }

  final File envPath = File(p.join(targetDir.path, 'keys.env'));
  final List<String> lines = <String>[
    '# AI NetController persistent local signing configuration (DO NOT COMMIT)',
    'AI_ANDROID_KEYSTORE=${androidKs.path}',
    'AI_ANDROID_KEYSTORE_PASS=$androidPass',
    'AI_ANDROID_KEY_ALIAS=$androidAlias',
    'AI_ANDROID_KEY_PASS=$androidPass',
    'AI_ANDROID_CERT_SHA256=$androidCertSha256',
    'AI_CODESIGN_PFX=${winPfx.path}',
    'AI_CODESIGN_PFX_PASSWORD=$winPfxPass',
    'AI_MANIFEST_ED25519_KEY=${ed.privPath.path}',
    'AI_MANIFEST_ED25519_PUBKEY_B64=${ed.pubB64}',
  ];
  atomicWriteTextSync(envPath, '${lines.join('\n')}\n');
  await hardenPathAcl(envPath.path, isDirectory: false);

  if (updateVersionJson) {
    final File versionFile = File(p.join(repoRoot.path, 'VERSION.json'));
    if (versionFile.existsSync()) {
      final Map<String, dynamic> data = loadVersionManifest(repoRoot);
      if (data['releaseManifestEd25519PubkeyB64'] != ed.pubB64) {
        data['releaseManifestEd25519PubkeyB64'] = ed.pubB64;
        atomicWriteTextSync(
          versionFile,
          '${prettyJsonEncode(data, sortKeys: false, ensureAscii: true)}\n',
        );
      }
    }
  }

  return <String, String>{
    'keysDir': targetDir.path,
    'keysEnv': envPath.path,
    'androidKeystore': androidKs.path,
    'androidCertSha256': androidCertSha256,
    'windowsPfx': winPfx.path,
    'ed25519Key': ed.privPath.path,
    'ed25519PubFile': ed.pubPath.path,
    'ed25519PubkeyB64': ed.pubB64,
  };
}

List<File> _collectSignableFiles(FileSystemEntity target) {
  if (!target.existsSync()) {
    throw FileSystemException('Target path not found', target.path);
  }
  if (target is Directory) {
    final List<File> out = <File>[];
    for (final FileSystemEntity e in target.listSync(recursive: true)) {
      if (e is File &&
          kSignableExtensions.contains(p.extension(e.path).toLowerCase())) {
        out.add(e);
      }
    }
    out.sort((File a, File b) => a.path.compareTo(b.path));
    return out;
  }
  return <File>[File(target.path)];
}

Future<bool> _hasValidTrustedSignature(String signtool, File file) async {
  final ProcessResult res = await Process.run(signtool, <String>[
    'verify',
    '/pa',
    '/q',
    file.path,
  ]);
  return res.exitCode == 0;
}

Future<int> runDefenderScan(
  String targetPath, {
  StringSink? out,
  StringSink? err,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final StringSink stderrSink = err ?? stderr;
  if (!Platform.isWindows) {
    stdoutSink.writeln(
      '[INFO] Windows Defender CLI scan skipped on non-Windows host.',
    );
    return 0;
  }
  final String pf = Platform.environment['ProgramFiles'] ?? r'C:\Program Files';
  final File defenderCli = File(p.join(pf, 'Windows Defender', 'MpCmdRun.exe'));
  if (!defenderCli.existsSync()) {
    stdoutSink.writeln(
      '[INFO] Windows Defender CLI not found on this host; skipping local scan.',
    );
    return 0;
  }
  stdoutSink.writeln(
    '[3/3] Running Windows Defender Heuristic & Signature Scan on $targetPath...',
  );
  final ProcessResult res = await Process.run(defenderCli.path, <String>[
    '-Scan',
    '-ScanType',
    '3',
    '-File',
    p.normalize(File(targetPath).absolute.path),
  ]);
  if (res.exitCode == 0) {
    stdoutSink.writeln(
      '[PASS] Windows Defender verified $targetPath: CLEAN (0 threats).',
    );
  } else {
    stderrSink.writeln('[ERROR] Defender scan exited with code ${res.exitCode}.');
  }
  return res.exitCode;
}

/// Signs PE/MSIX binaries via Windows SDK `signtool.exe` (mirroring `agent/packaging.py`).
Future<int> signWindowsBinaries({
  required Directory repoRoot,
  required String targetPath,
  String thumbprint = '',
  File? pfxPath,
  String pfxPassword = '',
  String timestampUrl = kDefaultTimestampUrl,
  bool skipTimestamp = false,
  bool allowSelfSigned = false,
  bool force = false,
  bool skipDefender = false,
  StringSink? out,
  StringSink? err,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final StringSink stderrSink = err ?? stderr;
  if (!Platform.isWindows) {
    stderrSink.writeln('[ERROR] Authenticode signing is only supported on Windows.');
    return 1;
  }

  final FileSystemEntity entity = FileSystemEntity.isDirectorySync(targetPath)
      ? Directory(targetPath).absolute
      : File(targetPath).absolute;
  final List<File> filesToSign;
  try {
    filesToSign = _collectSignableFiles(entity);
  } catch (e) {
    stderrSink.writeln('[ERROR] $e');
    return 1;
  }
  if (filesToSign.isEmpty) {
    stderrSink.writeln(
      '[ERROR] No signable binaries (.exe, .dll, .pyd, .msix) found in ${entity.path}.',
    );
    return 1;
  }

  final String? signtool = findWindowsSdkTool('signtool.exe');
  if (signtool == null) {
    stderrSink.writeln(
      "[ERROR] Windows SDK 'signtool.exe' not found. Install Windows 10/11 SDK to sign binaries.",
    );
    return 1;
  }

  final String resolvedThumb =
      (thumbprint.trim().isNotEmpty
              ? thumbprint
              : (Platform.environment['AI_CODESIGN_THUMBPRINT'] ?? ''))
          .trim();
  if (resolvedThumb.isNotEmpty &&
      !RegExp(r'^[0-9a-fA-F]{40,64}$').hasMatch(resolvedThumb)) {
    stderrSink.writeln(
      '[ERROR] Invalid Authenticode thumbprint: expected 40-64 hex characters.',
    );
    return 1;
  }

  if (timestampUrl.isNotEmpty &&
      !timestampUrl.startsWith('http://') &&
      !timestampUrl.startsWith('https://')) {
    stderrSink.writeln(
      '[ERROR] Invalid --timestamp-url (must start with http:// or https://): $timestampUrl',
    );
    return 1;
  }

  final Directory keysDir = getKeysDir();
  final Map<String, String> keysEnv = loadKeysEnv(keysDir);

  final String envPfx = (Platform.environment['AI_CODESIGN_PFX'] ?? '').trim();
  File? activePfx = pfxPath ?? (envPfx.isNotEmpty ? File(envPfx) : null);
  if (activePfx != null && !activePfx.existsSync()) {
    stderrSink.writeln('[ERROR] Configured PFX certificate file not found: ${activePfx.path}');
    return 1;
  }

  String activePfxPwd = pfxPassword.trim().isNotEmpty
      ? pfxPassword.trim()
      : (Platform.environment['AI_CODESIGN_PFX_PASSWORD'] ?? '').trim().isNotEmpty
          ? Platform.environment['AI_CODESIGN_PFX_PASSWORD']!.trim()
          : (keysEnv['AI_CODESIGN_PFX_PASSWORD'] ?? '').trim();

  if (resolvedThumb.isEmpty && activePfx == null) {
    if (!allowSelfSigned) {
      stderrSink.writeln(
        '[ERROR] No Authenticode certificate configured. Set AI_CODESIGN_THUMBPRINT / '
        '--thumbprint / --pfx for production signing, or pass --allow-self-signed for local dev.',
      );
      return 1;
    }
    stdoutSink.writeln(
      '[WARN] --allow-self-signed active: reusing persistent local dev cert in ${keysDir.path}.',
    );
    final Map<String, String> info = await setupSigningKeys(
      repoRoot: repoRoot,
      keysDirOverride: keysDir,
      updateVersionJson: false,
    );
    activePfx = File(info['windowsPfx']!);
    activePfxPwd = loadKeysEnv(keysDir)['AI_CODESIGN_PFX_PASSWORD'] ?? '';
  }

  final bool useTimestamp = !skipTimestamp && timestampUrl.isNotEmpty;
  stdoutSink.writeln(
    '[1/3] Signing ${filesToSign.length} binary artifact(s) with SHA-256 Authenticode...',
  );

  int signedCount = 0;
  int cachedCount = 0;
  for (final File file in filesToSign) {
    if (!force && await _hasValidTrustedSignature(signtool, file)) {
      cachedCount++;
      continue;
    }

    final List<String> args = <String>[
      'sign',
      '/fd',
      'SHA256',
      if (resolvedThumb.isNotEmpty) ...<String>['/sha1', resolvedThumb]
      else if (activePfx != null) ...<String>[
        '/f',
        activePfx.path,
        if (activePfxPwd.isNotEmpty) ...<String>['/p', activePfxPwd],
      ],
      if (useTimestamp) ...<String>['/tr', timestampUrl, '/td', 'SHA256'],
      file.path,
    ];

    final ProcessResult res = await Process.run(signtool, args);
    if (res.exitCode != 0) {
      stderrSink.writeln(
        '[ERROR] signtool failed for ${p.basename(file.path)} (exit ${res.exitCode}): '
        '${res.stderr}${res.stdout}',
      );
      return res.exitCode;
    }
    signedCount++;
  }

  stdoutSink.writeln(
    '[2/3] Authenticode signing complete ($signedCount signed, $cachedCount already trusted).',
  );
  if (!skipDefender) {
    return runDefenderScan(entity.path, out: stdoutSink, err: stderrSink);
  }
  return 0;
}

class SignCommand extends Command<int> {
  SignCommand({this.out, this.err}) {
    argParser
      ..addFlag(
        'setup-keys',
        negatable: false,
        help:
            'Initialize persistent signing keys (Ed25519 + Android PKCS#12 + Windows PFX) outside git.',
      )
      ..addOption('keys-dir', help: 'Override target keys directory (with --setup-keys).')
      ..addFlag(
        'no-update-version-json',
        negatable: false,
        help: 'Do not update VERSION.json public key (with --setup-keys).',
      )
      ..addFlag(
        'ed25519-only',
        negatable: false,
        help: 'Only initialize the pure-Dart Ed25519 manifest keypair (skip PKCS#12).',
      )
      ..addOption(
        'manifest',
        help: 'Sign a RELEASE_MANIFEST.json file (or release tag) with Ed25519.',
      )
      ..addOption('ed25519-key', help: 'Path to Ed25519 private key.')
      ..addOption('thumbprint', defaultsTo: '', help: 'Authenticode certificate SHA-1/SHA-256 thumbprint.')
      ..addOption('pfx', help: 'Path to Authenticode .pfx certificate.')
      ..addOption('pfx-password', defaultsTo: '', help: 'Password for --pfx certificate.')
      ..addOption(
        'timestamp-url',
        defaultsTo: kDefaultTimestampUrl,
        help: 'RFC 3161 timestamp server URL.',
      )
      ..addFlag('skip-timestamp', negatable: false, help: 'Skip RFC 3161 timestamping.')
      ..addFlag(
        'allow-self-signed',
        negatable: false,
        help: 'Allow persistent local dev self-signed PFX for Windows Authenticode.',
      )
      ..addFlag('force', negatable: false, help: 'Force regeneration or re-signing.')
      ..addFlag('skip-defender', negatable: false, help: 'Skip Windows Defender scan.')
      ..addOption('root', help: 'Override repository root directory.');
  }

  final StringSink? out;
  final StringSink? err;

  @override
  String get name => 'sign';

  @override
  String get description =>
      'Initialize signing keys (--setup-keys), sign RELEASE_MANIFEST.json (--manifest), or Authenticode-sign Windows binaries.';

  @override
  Future<int> run() async {
    final StringSink stdoutSink = out ?? stdout;
    final StringSink stderrSink = err ?? stderr;
    try {
      final Directory repoRoot = resolveRepoRoot(argResults!['root'] as String?);
      final bool isSetupKeys = argResults!['setup-keys'] as bool;
      final String? manifestArg = argResults!['manifest'] as String?;

      if (isSetupKeys) {
        final String? keysDirArg = argResults!['keys-dir'] as String?;
        final Map<String, String> info = await setupSigningKeys(
          repoRoot: repoRoot,
          keysDirOverride: keysDirArg != null ? Directory(keysDirArg) : null,
          force: argResults!['force'] as bool,
          updateVersionJson: !(argResults!['no-update-version-json'] as bool),
          ed25519Only: argResults!['ed25519-only'] as bool,
        );
        stdoutSink.writeln('[OK] Persistent signing keys initialized outside git:');
        stdoutSink.writeln("  Keys Dir           : ${info['keysDir']}");
        stdoutSink.writeln("  keys.env           : ${info['keysEnv']}");
        stdoutSink.writeln("  Android Keystore   : ${info['androidKeystore']}");
        stdoutSink.writeln("  Android Cert SHA256: ${info['androidCertSha256']}");
        stdoutSink.writeln("  Windows Codesign   : ${info['windowsPfx']}");
        stdoutSink.writeln("  Ed25519 Private    : ${info['ed25519Key']}");
        stdoutSink.writeln("  Ed25519 Public B64 : ${info['ed25519PubkeyB64']}");
        return 0;
      }

      if (manifestArg != null && manifestArg.trim().isNotEmpty) {
        final File manifestFile;
        if (kSemverTagRe.hasMatch(manifestArg.trim())) {
          final Directory relDir = resolveReleaseDir(repoRoot, manifestArg.trim());
          manifestFile = File(p.join(relDir.path, 'RELEASE_MANIFEST.json'));
        } else {
          manifestFile = File(manifestArg.trim());
        }
        if (!manifestFile.existsSync()) {
          stderrSink.writeln('[ERROR] Manifest not found: ${manifestFile.path}');
          return 1;
        }
        final Object? decoded = jsonDecode(manifestFile.readAsStringSync());
        if (decoded is! Map) {
          stderrSink.writeln('[ERROR] Manifest must be a JSON object.');
          return 2;
        }
        final String? keyArg = argResults!['ed25519-key'] as String?;
        signManifestData(
          Map<String, dynamic>.from(decoded),
          File('${manifestFile.path}.sig'),
          repoRoot: repoRoot,
          ed25519KeyPath:
              (keyArg != null && keyArg.trim().isNotEmpty) ? File(keyArg) : null,
          requireSignature: true,
          out: stdoutSink,
        );
        return 0;
      }

      final List<String> rest = argResults!.rest;
      if (rest.isEmpty) {
        stderrSink.writeln(
          '[ERROR] Provide a PE/MSIX target path, --manifest <path|tag>, or --setup-keys.',
        );
        return 2;
      }
      final String? pfxArg = argResults!['pfx'] as String?;
      return await signWindowsBinaries(
        repoRoot: repoRoot,
        targetPath: rest.first,
        thumbprint: argResults!['thumbprint'] as String,
        pfxPath:
            (pfxArg != null && pfxArg.trim().isNotEmpty) ? File(pfxArg) : null,
        pfxPassword: argResults!['pfx-password'] as String,
        timestampUrl: argResults!['timestamp-url'] as String,
        skipTimestamp: argResults!['skip-timestamp'] as bool,
        allowSelfSigned: argResults!['allow-self-signed'] as bool,
        force: argResults!['force'] as bool,
        skipDefender: argResults!['skip-defender'] as bool,
        out: stdoutSink,
        err: stderrSink,
      );
    } catch (e) {
      stderrSink.writeln('[ERROR] $e');
      return 2;
    }
  }
}
