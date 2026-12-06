import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/updater.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../common.dart';
import 'sync_version_command.dart';

/// Structured outcome of release/repository verification.
class VerifyResult {
  const VerifyResult({
    required this.ok,
    required this.checks,
    required this.errors,
  });

  final bool ok;
  final List<String> checks;
  final List<String> errors;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'ok': ok,
    'checks': checks,
    'errors': errors,
  };
}

/// Verifies version sync, Ed25519 manifest signature (`ainet_core`),
/// `SHA256SUMS.txt`, and artifact digests.
Future<VerifyResult> verifyReleaseAndRepo({
  required Directory repoRoot,
  String? tag,
  File? manifestFileOverride,
  String? pubkeyB64Override,
  bool checkVersionSync = true,
  bool checkManifest = true,
  bool checkChecksums = true,
  StringSink? out,
  StringSink? err,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final StringSink stderrSink = err ?? stderr;
  final List<String> checks = <String>[];
  final List<String> errors = <String>[];

  if (checkVersionSync) {
    try {
      final SyncVersionResult syncRes = syncAllVersions(
        repoRoot,
        checkOnly: true,
        out: StringBuffer(),
        err: StringBuffer(),
      );
      if (syncRes.ok) {
        checks.add(
          'version-sync: OK (${syncRes.totalTargets} files match ${syncRes.semver})',
        );
      } else {
        errors.add(
          'version-sync drift: ${syncRes.changedOrDrifted.join(', ')}',
        );
      }
    } catch (e) {
      errors.add('version-sync error: $e');
    }
  }

  if (checkManifest) {
    final String relTag =
        (tag != null && tag.trim().isNotEmpty)
            ? tag.trim()
            : getReleaseTag(repoRoot);
    final File manifestFile = manifestFileOverride ??
        File(
          p.join(resolveReleaseDir(repoRoot, relTag).path, 'RELEASE_MANIFEST.json'),
        );
    final Directory relDir = manifestFile.parent;

    if (!manifestFile.existsSync()) {
      if (manifestFileOverride != null || tag != null) {
        errors.add('Manifest not found: ${manifestFile.path}');
      } else {
        checks.add(
          'manifest: SKIP (no RELEASE_MANIFEST.json staged for $relTag)',
        );
      }
    } else {
      final File sigFile = File('${manifestFile.path}.sig');
      final Map<String, dynamic> versionMeta = loadVersionManifest(repoRoot);
      final String pubkeyB64 = (pubkeyB64Override != null &&
              pubkeyB64Override.trim().isNotEmpty)
          ? pubkeyB64Override.trim()
          : (versionMeta['releaseManifestEd25519PubkeyB64'] ?? '')
                  .toString()
                  .trim()
                  .isNotEmpty
              ? (versionMeta['releaseManifestEd25519PubkeyB64'] ?? '')
                  .toString()
                  .trim()
              : kDefaultReleaseManifestEd25519PubkeyB64;

      if (!sigFile.existsSync()) {
        errors.add('Missing Ed25519 signature file: ${sigFile.path}');
      } else {
        try {
          final Uint8List rawBytes = manifestFile.readAsBytesSync();
          final String sigB64 = sigFile.readAsStringSync().trim();
          final ReleaseManifest parsed = verifyAndParseManifest(
            rawManifestBytes: rawBytes,
            signatureB64: sigB64,
            publicKeyB64: pubkeyB64,
            sourceMirror: 'local',
          );
          checks.add(
            'manifest-signature: OK (schema v${parsed.schemaVersion}, tag ${parsed.tag}, ${parsed.artifacts.length} artifacts)',
          );

          if (checkChecksums) {
            final List<String> presentNames = <String>[];
            for (final ReleaseArtifact art in parsed.artifacts) {
              final File artFile = File(p.join(relDir.path, art.filename));
              if (!artFile.existsSync()) {
                errors.add('Manifest artifact missing on disk: ${art.filename}');
                continue;
              }
              presentNames.add(art.filename);
              final bool digestOk = await verifyFileSha256(artFile, art.sha256);
              if (!digestOk) {
                errors.add(
                  'Artifact SHA-256 mismatch against manifest: ${art.filename}',
                );
              }
            }
            if (presentNames.isNotEmpty) {
              final ({bool ok, List<String> errors}) sumsRes =
                  await verifyReleaseChecksums(relDir, presentNames);
              if (!sumsRes.ok) {
                errors.addAll(sumsRes.errors);
              } else {
                checks.add(
                  'checksums: OK (${presentNames.length} artifacts verified against manifest & SHA256SUMS.txt)',
                );
              }
            }
          }
        } catch (e) {
          errors.add('manifest verification failed: $e');
        }
      }
    }
  }

  for (final String c in checks) {
    stdoutSink.writeln('[PASS] $c');
  }
  for (final String e in errors) {
    stderrSink.writeln('[FAIL] $e');
  }
  return VerifyResult(
    ok: errors.isEmpty,
    checks: checks,
    errors: errors,
  );
}

class VerifyCommand extends Command<int> {
  VerifyCommand({this.out, this.err}) {
    argParser
      ..addOption('tag', help: 'Target release tag to verify.')
      ..addOption('manifest', help: 'Explicit path to RELEASE_MANIFEST.json.')
      ..addOption('pubkey', help: 'Override Ed25519 base64 public key.')
      ..addFlag(
        'skip-version-sync',
        negatable: false,
        help: 'Skip VERSION.json drift check.',
      )
      ..addFlag(
        'skip-manifest',
        negatable: false,
        help: 'Skip RELEASE_MANIFEST.json signature verification.',
      )
      ..addFlag(
        'skip-checksums',
        negatable: false,
        help: 'Skip artifact SHA-256 verification.',
      )
      ..addFlag('json', negatable: false, help: 'Emit JSON summary to stdout.')
      ..addOption('root', help: 'Override repository root directory.');
  }

  final StringSink? out;
  final StringSink? err;

  @override
  String get name => 'verify';

  @override
  String get description =>
      'Verify VERSION.json sync, schema-v2 manifest Ed25519 signature, and artifact SHA-256 checksums.';

  @override
  Future<int> run() async {
    final StringSink stdoutSink = out ?? stdout;
    final StringSink stderrSink = err ?? stderr;
    try {
      final Directory repoRoot = resolveRepoRoot(argResults!['root'] as String?);
      final String? manifestArg = argResults!['manifest'] as String?;
      final bool asJson = argResults!['json'] as bool;
      final StringBuffer capturedOut = StringBuffer();
      final VerifyResult result = await verifyReleaseAndRepo(
        repoRoot: repoRoot,
        tag: argResults!['tag'] as String?,
        manifestFileOverride:
            (manifestArg != null && manifestArg.trim().isNotEmpty)
                ? File(manifestArg)
                : null,
        pubkeyB64Override: argResults!['pubkey'] as String?,
        checkVersionSync: !(argResults!['skip-version-sync'] as bool),
        checkManifest: !(argResults!['skip-manifest'] as bool),
        checkChecksums: !(argResults!['skip-checksums'] as bool),
        out: asJson ? capturedOut : stdoutSink,
        err: asJson ? capturedOut : stderrSink,
      );
      if (asJson) {
        stdoutSink.writeln(jsonEncode(result.toJson()));
      }
      return result.ok ? 0 : 1;
    } catch (e) {
      stderrSink.writeln('[ERROR] $e');
      return 2;
    }
  }
}
