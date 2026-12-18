import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../common.dart';

const Set<String> kAllowedGithubReleaseSuffixes = <String>{
  '.exe',
  '.apk',
  '.zip',
  '.msix',
  '.txt',
  '.json',
  '.sig',
};

const Set<String> kAllowedGitlabReleaseSuffixes = <String>{
  '.exe',
  '.dll',
  '.apk',
  '.zip',
  '.msix',
  '.txt',
  '.json',
  '.sig',
  '.md',
};

/// Resolves a GitHub token from env vars (`GITHUB_TOKEN`, `GH_TOKEN`) or `git credential fill`.
Future<String?> resolveGithubToken({
  Map<String, String>? environment,
  bool allowGitCredentialHelper = true,
}) async {
  final Map<String, String> env = environment ?? Platform.environment;
  for (final String k in <String>['GITHUB_TOKEN', 'GH_TOKEN']) {
    final String v = (env[k] ?? '').trim();
    if (v.isNotEmpty) return v;
  }
  if (!allowGitCredentialHelper) return null;
  try {
    final Process proc = await Process.start('git', <String>['credential', 'fill']);
    proc.stdin.write('protocol=https\nhost=github.com\n\n');
    await proc.stdin.close();
    final String out = await utf8.decodeStream(proc.stdout);
    final int code = await proc.exitCode;
    if (code == 0) {
      for (final String line in out.split(RegExp(r'\r?\n'))) {
        if (line.startsWith('password=')) {
          final String val = line.substring('password='.length).trim();
          if (val.isNotEmpty) return val;
        }
      }
    }
  } catch (_) {}
  return null;
}

/// Resolves a GitLab token and appropriate auth header (`PRIVATE-TOKEN`, `JOB-TOKEN`, or `Bearer`).
Future<({String? token, Map<String, String> headers, String source})>
resolveGitlabAuth({
  String host = kDefaultGitlabHost,
  Map<String, String>? environment,
  bool allowGitCredentialHelper = true,
}) async {
  final Map<String, String> env = environment ?? Platform.environment;
  for (final String k in <String>['GITLAB_TOKEN', 'GL_TOKEN']) {
    final String v = (env[k] ?? '').trim();
    if (v.isNotEmpty) {
      return (token: v, headers: <String, String>{'PRIVATE-TOKEN': v}, source: k);
    }
  }
  final String jobTok = (env['CI_JOB_TOKEN'] ?? '').trim();
  if (jobTok.isNotEmpty) {
    return (
      token: jobTok,
      headers: <String, String>{'JOB-TOKEN': jobTok},
      source: 'CI_JOB_TOKEN',
    );
  }
  if (!allowGitCredentialHelper) {
    return (token: null, headers: <String, String>{}, source: '');
  }
  final String parsedHost = Uri.tryParse(host)?.host ?? 'gitlab.com';
  try {
    final Process proc = await Process.start('git', <String>['credential', 'fill']);
    proc.stdin.write('protocol=https\nhost=$parsedHost\n\n');
    await proc.stdin.close();
    final String out = await utf8.decodeStream(proc.stdout);
    final int code = await proc.exitCode;
    if (code == 0) {
      final Map<String, String> cred = <String, String>{};
      for (final String line in out.split(RegExp(r'\r?\n'))) {
        final int eq = line.indexOf('=');
        if (eq > 0) {
          cred[line.substring(0, eq).trim()] = line.substring(eq + 1).trim();
        }
      }
      final String pwd = cred['password'] ?? '';
      final String user = cred['username'] ?? '';
      if (pwd.isNotEmpty) {
        if (user.toLowerCase() == 'oauth2') {
          return (
            token: pwd,
            headers: <String, String>{'Authorization': 'Bearer $pwd'},
            source: 'credential_oauth2',
          );
        }
        return (
          token: pwd,
          headers: <String, String>{'PRIVATE-TOKEN': pwd},
          source: 'credential',
        );
      }
    }
  } catch (_) {}
  return (token: null, headers: <String, String>{}, source: '');
}

void _validatePublishUrl(
  String url, {
  Set<String>? allowedHosts,
  bool allowLoopbackHttp = false,
}) {
  final Uri? uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) {
    throw ArgumentError('Invalid URL: $url');
  }
  final bool isLoopback =
      uri.host == '127.0.0.1' || uri.host == 'localhost' || uri.host == '::1';
  if (allowLoopbackHttp && isLoopback && uri.scheme.toLowerCase() == 'http') {
    return;
  }
  validateHttpsUrl(url, allowedHosts: allowedHosts);
}

Future<http.Response> _sendJsonRequest(
  http.Client client, {
  required String method,
  required String url,
  required Map<String, String> headers,
  Map<String, dynamic>? body,
  Set<String>? allowedHosts,
  bool allowLoopbackHttp = false,
}) async {
  _validatePublishUrl(
    url,
    allowedHosts: allowedHosts,
    allowLoopbackHttp: allowLoopbackHttp,
  );
  final http.Request req = http.Request(method, Uri.parse(url));
  req.headers.addAll(headers);
  if (body != null) {
    req.headers['Content-Type'] = 'application/json';
    req.bodyBytes = utf8.encode(jsonEncode(body));
  }
  final http.StreamedResponse streamed = await client.send(req);
  return http.Response.fromStream(streamed);
}

/// Streams a file directly to [url] with explicit `Content-Length` without buffering it in RAM.
Future<http.Response> _streamUploadFile(
  http.Client client, {
  required String method,
  required String url,
  required Map<String, String> headers,
  required File file,
  String contentType = 'application/octet-stream',
  Set<String>? allowedHosts,
  bool allowLoopbackHttp = false,
}) async {
  _validatePublishUrl(
    url,
    allowedHosts: allowedHosts,
    allowLoopbackHttp: allowLoopbackHttp,
  );
  final int fileSize = file.lengthSync();
  final http.StreamedRequest req = http.StreamedRequest(method, Uri.parse(url));
  req.headers.addAll(headers);
  req.headers['Content-Type'] = contentType;
  req.contentLength = fileSize;

  final Future<http.StreamedResponse> responseFuture = client.send(req);
  try {
    await for (final List<int> chunk in file.openRead()) {
      req.sink.add(chunk);
    }
  } finally {
    await req.sink.close();
  }
  final http.StreamedResponse streamed = await responseFuture;
  return http.Response.fromStream(streamed);
}

/// Publishes SHA-256 verified release artifacts to GitHub Releases.
Future<int> publishGithubRelease({
  required Directory repoRoot,
  required String tag,
  String repo = kDefaultGithubRepo,
  String? titleOverride,
  bool prereleaseFlag = false,
  bool skipChecksumVerify = false,
  bool dryRun = false,
  Directory? releaseDirOverride,
  String? tokenOverride,
  String? apiBaseOverride,
  bool allowLoopbackHttp = false,
  bool preferGhCli = true,
  http.Client? httpClient,
  Map<String, String>? environment,
  StringSink? out,
  StringSink? err,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final StringSink stderrSink = err ?? stderr;
  if (!kGithubRepoRe.hasMatch(repo)) {
    stderrSink.writeln('[ERROR] Invalid GitHub repository slug: $repo');
    return 2;
  }

  final String targetTag;
  final Directory releaseDir;
  try {
    targetTag = validateReleaseTag(tag);
    releaseDir = releaseDirOverride ?? resolveReleaseDir(repoRoot, targetTag);
  } catch (e) {
    stderrSink.writeln('[ERROR] $e');
    return 2;
  }

  if (!releaseDir.existsSync()) {
    stderrSink.writeln('[!] Release directory not found: ${releaseDir.path}');
    return 1;
  }

  final String releaseTitle = (titleOverride != null && titleOverride.trim().isNotEmpty)
      ? titleOverride.trim()
      : 'AI NetController $targetTag (${formatBetaLabel(targetTag)})';
  final bool isPrerelease = prereleaseFlag ||
      releaseTitle.toLowerCase().contains('beta') ||
      targetTag.startsWith('v0.');

  final List<File> artifacts = releaseDir
      .listSync()
      .whereType<File>()
      .where(
        (File f) => kAllowedGithubReleaseSuffixes.contains(
          p.extension(f.path).toLowerCase(),
        ),
      )
      .toList()
    ..sort((File a, File b) => p.basename(a.path).compareTo(p.basename(b.path)));

  if (artifacts.isEmpty) {
    stderrSink.writeln('[!] No release artifacts found in ${releaseDir.path}');
    return 1;
  }

  if (!skipChecksumVerify) {
    final ({bool ok, List<String> errors}) chk = await verifyReleaseChecksums(
      releaseDir,
      artifacts.map((File f) => p.basename(f.path)).toList(),
    );
    if (!chk.ok) {
      stderrSink.writeln(
        '[ERROR] Release SHA-256 verification failed before publishing:',
      );
      for (final String e in chk.errors) {
        stderrSink.writeln('  - $e');
      }
      return 1;
    }
  }

  stdoutSink.writeln(
    '[*] Preparing GitHub Release for $targetTag (Repo: $repo)...',
  );
  stdoutSink.writeln(
    '[*] Verified ${artifacts.length} release artifacts in ${releaseDir.path}',
  );

  File notesFile = File(p.join(repoRoot.path, 'PATCH_NOTES.md'));
  if (!notesFile.existsSync()) {
    notesFile = File(p.join(releaseDir.path, 'PATCH_NOTES.md'));
  }
  final String notesBody = notesFile.existsSync()
      ? notesFile.readAsStringSync()
      : '# $releaseTitle\n\nAI NetController $targetTag binaries and checksums.';

  if (dryRun) {
    stdoutSink.writeln(
      '[DRY-RUN] Release Title: $releaseTitle (prerelease=$isPrerelease)',
    );
    for (final File f in artifacts) {
      stdoutSink.writeln(
        '[DRY-RUN] Artifact: ${p.basename(f.path)} (${f.lengthSync()} bytes)',
      );
    }
    return 0;
  }

  // Try `gh` CLI first when allowed and no API override is set
  if (preferGhCli && apiBaseOverride == null) {
    final String? ghBin = which('gh');
    if (ghBin != null) {
      stdoutSink.writeln('[*] Using GitHub CLI (gh) to create/update release...');
      final ProcessResult existsRes = await Process.run(ghBin, <String>[
        'release',
        'view',
        targetTag,
        '--repo',
        repo,
      ]);
      if (existsRes.exitCode == 0) {
        final ProcessResult editRes = await Process.run(ghBin, <String>[
          'release',
          'edit',
          targetTag,
          '--repo',
          repo,
          '--title',
          releaseTitle,
          '--prerelease=${isPrerelease ? 'true' : 'false'}',
          if (notesFile.existsSync()) ...<String>['--notes-file', notesFile.path],
        ]);
        final ProcessResult upRes = await Process.run(ghBin, <String>[
          'release',
          'upload',
          targetTag,
          ...artifacts.map((File f) => f.path),
          '--repo',
          repo,
          '--clobber',
        ]);
        if (editRes.exitCode == 0 && upRes.exitCode == 0) {
          stdoutSink.writeln(
            '[SUCCESS] GitHub Release updated: https://github.com/$repo/releases/tag/$targetTag',
          );
          return 0;
        }
      } else {
        final ProcessResult createRes = await Process.run(ghBin, <String>[
          'release',
          'create',
          targetTag,
          ...artifacts.map((File f) => f.path),
          '--repo',
          repo,
          '--title',
          releaseTitle,
          if (isPrerelease) '--prerelease',
          if (notesFile.existsSync()) ...<String>['--notes-file', notesFile.path],
        ]);
        if (createRes.exitCode == 0) {
          stdoutSink.writeln(
            '[SUCCESS] GitHub Release created: https://github.com/$repo/releases/tag/$targetTag',
          );
          return 0;
        }
      }
      stdoutSink.writeln(
        '[WARN] gh CLI returned non-zero, falling back to GitHub REST API...',
      );
    }
  }

  final String? token = tokenOverride ??
      await resolveGithubToken(
        environment: environment,
        allowGitCredentialHelper: apiBaseOverride == null,
      );
  if (token == null || token.trim().isEmpty) {
    stderrSink.writeln(
      '[!] No GitHub access token found in GITHUB_TOKEN/GH_TOKEN or git credential manager.',
    );
    return 1;
  }

  final String apiBase = apiBaseOverride ?? 'https://api.github.com/repos/$repo';
  final Set<String> allowedHosts = <String>{'api.github.com', 'uploads.github.com'};
  final String version = getReleaseTag(repoRoot).replaceFirst(RegExp(r'^v'), '');
  final Map<String, String> headers = <String, String>{
    'Accept': 'application/vnd.github+json',
    'Authorization': 'Bearer $token',
    'User-Agent': 'AINetController-Release-Publisher/$version',
    'X-GitHub-Api-Version': '2022-11-28',
  };

  final http.Client client = httpClient ?? http.Client();
  try {
    final String tagEncoded = urlQuoteStrict(targetTag);
    final http.Response checkResp = await _sendJsonRequest(
      client,
      method: 'GET',
      url: '$apiBase/releases/tags/$tagEncoded',
      headers: headers,
      allowedHosts: allowedHosts,
      allowLoopbackHttp: allowLoopbackHttp,
    );

    Map<String, dynamic> releaseObj;
    if (checkResp.statusCode == 200) {
      final Map<String, dynamic> existing =
          Map<String, dynamic>.from(jsonDecode(checkResp.body) as Map);
      stdoutSink.writeln(
        "[*] Existing GitHub Release #${existing['id']} found for $targetTag; updating...",
      );
      final http.Response patchResp = await _sendJsonRequest(
        client,
        method: 'PATCH',
        url: "$apiBase/releases/${existing['id']}",
        headers: headers,
        body: <String, dynamic>{
          'tag_name': targetTag,
          'name': releaseTitle,
          'body': notesBody,
          'draft': false,
          'prerelease': isPrerelease,
        },
        allowedHosts: allowedHosts,
        allowLoopbackHttp: allowLoopbackHttp,
      );
      if (patchResp.statusCode < 200 || patchResp.statusCode >= 300) {
        stderrSink.writeln(
          '[ERROR] Failed to update GitHub release: ${patchResp.statusCode} ${patchResp.body}',
        );
        return 1;
      }
      releaseObj = Map<String, dynamic>.from(jsonDecode(patchResp.body) as Map);
    } else if (checkResp.statusCode == 404) {
      stdoutSink.writeln('[*] Creating new GitHub Release for $targetTag...');
      final http.Response createResp = await _sendJsonRequest(
        client,
        method: 'POST',
        url: '$apiBase/releases',
        headers: headers,
        body: <String, dynamic>{
          'tag_name': targetTag,
          'name': releaseTitle,
          'body': notesBody,
          'draft': false,
          'prerelease': isPrerelease,
        },
        allowedHosts: allowedHosts,
        allowLoopbackHttp: allowLoopbackHttp,
      );
      if (createResp.statusCode < 200 || createResp.statusCode >= 300) {
        stderrSink.writeln(
          '[ERROR] Failed to create GitHub release: ${createResp.statusCode} ${createResp.body}',
        );
        return 1;
      }
      releaseObj = Map<String, dynamic>.from(jsonDecode(createResp.body) as Map);
    } else {
      stderrSink.writeln(
        '[ERROR] GitHub API failed checking release $targetTag: ${checkResp.statusCode} ${checkResp.body}',
      );
      return 1;
    }

    final Map<String, int> existingAssets = <String, int>{};
    final Object? assetsList = releaseObj['assets'];
    if (assetsList is List) {
      for (final Object? item in assetsList) {
        if (item is Map && item['name'] != null && item['id'] is int) {
          existingAssets[item['name'].toString()] = item['id'] as int;
        }
      }
    }

    final String rawUploadUrl = (releaseObj['upload_url'] ?? '').toString();
    final String uploadBase = rawUploadUrl.split('{').first;
    _validatePublishUrl(
      uploadBase,
      allowedHosts: <String>{'uploads.github.com'},
      allowLoopbackHttp: allowLoopbackHttp,
    );

    for (final File artifact in artifacts) {
      final String fname = p.basename(artifact.path);
      if (existingAssets.containsKey(fname)) {
        final int assetId = existingAssets[fname]!;
        stdoutSink.writeln('[*] Replacing existing asset $fname (id=$assetId)...');
        await _sendJsonRequest(
          client,
          method: 'DELETE',
          url: '$apiBase/releases/assets/$assetId',
          headers: headers,
          allowedHosts: allowedHosts,
          allowLoopbackHttp: allowLoopbackHttp,
        );
      }
      final double sizeMb = artifact.lengthSync() / (1024 * 1024);
      stdoutSink.writeln(
        '[*] Streaming upload $fname (${sizeMb.toStringAsFixed(2)} MB)...',
      );
      final String uploadUrl = '$uploadBase?name=${urlQuoteStrict(fname)}';
      final http.Response upResp = await _streamUploadFile(
        client,
        method: 'POST',
        url: uploadUrl,
        headers: headers,
        file: artifact,
        allowedHosts: <String>{'uploads.github.com'},
        allowLoopbackHttp: allowLoopbackHttp,
      );
      if (upResp.statusCode < 200 || upResp.statusCode >= 300) {
        stderrSink.writeln(
          '[ERROR] Failed uploading $fname: ${upResp.statusCode} ${upResp.body}',
        );
        return 1;
      }
      final Map<String, dynamic> uploaded = upResp.body.isNotEmpty
          ? Map<String, dynamic>.from(jsonDecode(upResp.body) as Map)
          : <String, dynamic>{};
      stdoutSink.writeln(
        "    [OK] Uploaded -> ${uploaded['browser_download_url'] ?? fname}",
      );
    }

    stdoutSink.writeln(
      "[SUCCESS] GitHub Release published: ${releaseObj['html_url'] ?? targetTag}",
    );
    return 0;
  } catch (e) {
    stderrSink.writeln('[ERROR] GitHub release publication failed: $e');
    return 1;
  } finally {
    if (httpClient == null) client.close();
  }
}

/// Publishes SHA-256 verified release artifacts symmetrically to GitLab Generic Packages + Releases.
Future<int> publishGitlabRelease({
  required Directory repoRoot,
  required String tag,
  String project = kDefaultGitlabProject,
  String host = kDefaultGitlabHost,
  String? titleOverride,
  bool packagesOnly = false,
  bool skipChecksumVerify = false,
  bool dryRun = false,
  Directory? releaseDirOverride,
  String? tokenOverride,
  bool allowLoopbackHttp = false,
  bool preferGlabCli = true,
  http.Client? httpClient,
  Map<String, String>? environment,
  StringSink? out,
  StringSink? err,
}) async {
  final StringSink stdoutSink = out ?? stdout;
  final StringSink stderrSink = err ?? stderr;

  final String validatedHost;
  final String targetTag;
  final Directory assetsDir;
  try {
    _validatePublishUrl(host, allowLoopbackHttp: allowLoopbackHttp);
    validatedHost = host.endsWith('/') ? host.substring(0, host.length - 1) : host;
    targetTag = validateReleaseTag(tag);
    assetsDir = releaseDirOverride ?? resolveReleaseDir(repoRoot, targetTag);
  } catch (e) {
    stderrSink.writeln('[ERROR] $e');
    return 2;
  }

  final String releaseTitle = (titleOverride != null && titleOverride.trim().isNotEmpty)
      ? titleOverride.trim()
      : 'AI NetController $targetTag (${formatBetaLabel(targetTag)})';

  if (project.trim().isEmpty && !dryRun) {
    stderrSink.writeln(
      '[!] No GitLab project specified. Pass --project <project_id> or set CI_PROJECT_ID.',
    );
    return 1;
  }

  final String encodedProject =
      project.trim().isNotEmpty ? urlQuoteStrict(project.trim()) : 'unknown';
  final String apiBase = '$validatedHost/api/v4/projects/$encodedProject';

  stdoutSink.writeln(
    '[*] Preparing GitLab Release for $targetTag on $validatedHost (Project: $project)...',
  );

  if (!assetsDir.existsSync()) {
    stderrSink.writeln('[!] Local assets directory ${assetsDir.path} not found.');
    return 1;
  }

  File patchNotesPath = File(p.join(repoRoot.path, 'PATCH_NOTES.md'));
  if (!patchNotesPath.existsSync()) {
    patchNotesPath = File(p.join(assetsDir.path, 'PATCH_NOTES.md'));
  }
  final String notesBody = patchNotesPath.existsSync()
      ? patchNotesPath.readAsStringSync()
      : '# $releaseTitle\n\nAI NetController $targetTag binaries and checksums.';

  final List<String> priorityOrder = <String>[
    'AI_NetController_HostAgent_${targetTag}_win64.exe',
    'AI_NetController_HostAgent_${targetTag}_win64_portable.zip',
    'AI_NetController_Launcher_${targetTag}_win64.exe',
    'ainet_native.dll',
    'AI_NetController_$targetTag.apk',
    'AI_NetController_${targetTag}_arm64-v8a.apk',
    'SHA256SUMS.txt',
    'RELEASE_MANIFEST.json',
    'RELEASE_MANIFEST.json.sig',
    'PATCH_NOTES.md',
  ];

  final List<String> filesToUpload = <String>[
    for (final String name in priorityOrder)
      if (File(p.join(assetsDir.path, name)).existsSync()) name,
  ];

  final List<File> allFiles = assetsDir.listSync().whereType<File>().toList()
    ..sort((File a, File b) => p.basename(a.path).compareTo(p.basename(b.path)));
  for (final File f in allFiles) {
    final String name = p.basename(f.path);
    if (kAllowedGitlabReleaseSuffixes.contains(p.extension(name).toLowerCase()) &&
        !filesToUpload.contains(name)) {
      filesToUpload.add(name);
    }
  }

  if (filesToUpload.isEmpty) {
    stderrSink.writeln('[!] No release artifacts found in ${assetsDir.path}');
    return 1;
  }

  if (!skipChecksumVerify) {
    final ({bool ok, List<String> errors}) chk = await verifyReleaseChecksums(
      assetsDir,
      filesToUpload,
    );
    if (!chk.ok) {
      stderrSink.writeln(
        '[ERROR] Release SHA-256 verification failed before publishing:',
      );
      for (final String e in chk.errors) {
        stderrSink.writeln('  - $e');
      }
      return 1;
    }
  }

  if (dryRun) {
    stdoutSink.writeln(
      '[DRY-RUN] Release Title: $releaseTitle (packages_only=$packagesOnly)',
    );
    stdoutSink.writeln('[DRY-RUN] Target tag: $targetTag');
    stdoutSink.writeln('[DRY-RUN] Release notes size: ${notesBody.length} chars');
    for (final String fname in filesToUpload) {
      final File f = File(p.join(assetsDir.path, fname));
      stdoutSink.writeln('[DRY-RUN] Artifact: $fname (${f.lengthSync()} bytes)');
    }
    return 0;
  }

  final ({String? token, Map<String, String> headers, String source}) auth =
      tokenOverride != null
          ? (
              token: tokenOverride,
              headers: <String, String>{'PRIVATE-TOKEN': tokenOverride},
              source: 'override',
            )
          : await resolveGitlabAuth(
              host: validatedHost,
              environment: environment,
              allowGitCredentialHelper: !allowLoopbackHttp,
            );

  if (auth.token == null || auth.token!.isEmpty) {
    stderrSink.writeln(
      '[!] No GitLab access token found in GITLAB_TOKEN/GL_TOKEN/CI_JOB_TOKEN or git credential manager.',
    );
    return 1;
  }

  if (preferGlabCli &&
      !allowLoopbackHttp &&
      !packagesOnly &&
      (auth.source == 'GITLAB_TOKEN' ||
          auth.source == 'GL_TOKEN' ||
          auth.source == 'credential')) {
    final String? glabBin = which('glab');
    if (glabBin != null) {
      stdoutSink.writeln('[*] Using GitLab CLI (glab) to create release...');
      final String glabRepo = project.contains('/')
          ? project
          : ((environment ?? Platform.environment)['CI_PROJECT_PATH'] ??
              'ryu-group7483245/ai-netcontroller');
      final ProcessResult res = await Process.run(
        glabBin,
        <String>[
          'release',
          'create',
          targetTag,
          ...filesToUpload.map((String f) => p.join(assetsDir.path, f)),
          '--repo',
          glabRepo,
          '--name',
          releaseTitle,
          if (patchNotesPath.existsSync()) ...<String>[
            '--notes-file',
            patchNotesPath.path,
          ],
        ],
        environment: <String, String>{
          ...(environment ?? Platform.environment),
          'GITLAB_TOKEN': auth.token!,
        },
      );
      if (res.exitCode == 0) {
        stdoutSink.writeln(
          '[SUCCESS] GitLab Release created via glab for $targetTag',
        );
        return 0;
      }
      stdoutSink.writeln(
        '[WARN] glab CLI returned non-zero, falling back to GitLab REST API...',
      );
    }
  }

  final String version = getReleaseTag(repoRoot).replaceFirst(RegExp(r'^v'), '');
  final Map<String, String> headers = <String, String>{
    ...auth.headers,
    'User-Agent': 'AINetController-GitLab-Release-Bot/$version',
  };

  final Map<String, String> labels = <String, String>{
    'AI_NetController_HostAgent_${targetTag}_win64.exe':
        'Windows Host Agent (Standalone .EXE)',
    'AI_NetController_HostAgent_${targetTag}_win64_portable.zip':
        'Windows Host Agent (Portable .ZIP)',
    'AI_NetController_Launcher_${targetTag}_win64.exe':
        'Windows Launcher Shim (.EXE)',
    'ainet_native.dll': 'Windows Native Capture/Crypto Library (.DLL)',
    'AI_NetController_$targetTag.apk': 'Android Universal Companion (.APK)',
    'AI_NetController_${targetTag}_arm64-v8a.apk':
        'Android arm64-v8a Companion (.APK)',
    'SHA256SUMS.txt': 'SHA-256 Checksums',
    'RELEASE_MANIFEST.json': 'Release Manifest (JSON)',
    'RELEASE_MANIFEST.json.sig': 'Release Manifest Signature (Ed25519)',
    'PATCH_NOTES.md': 'Patch Notes (Markdown)',
  };

  final String encodedTag = urlQuoteStrict(targetTag);
  final List<Map<String, String>> uploadedLinks = <Map<String, String>>[];
  final List<String> failedUploads = <String>[];

  final http.Client client = httpClient ?? http.Client();
  try {
    for (final String fname in filesToUpload) {
      final File fpath = File(p.join(assetsDir.path, fname));
      final double sizeMb = fpath.lengthSync() / (1024 * 1024);
      stdoutSink.writeln(
        '[*] Streaming $fname (${sizeMb.toStringAsFixed(2)} MB) to GitLab Generic Packages...',
      );
      final String encodedFname = urlQuoteStrict(fname);
      final String packageUrl =
          '$apiBase/packages/generic/ainetcontroller/$encodedTag/$encodedFname';
      try {
        final http.Response resp = await _streamUploadFile(
          client,
          method: 'PUT',
          url: packageUrl,
          headers: headers,
          file: fpath,
          allowLoopbackHttp: allowLoopbackHttp,
        );
        if (resp.statusCode == 200 || resp.statusCode == 201) {
          stdoutSink.writeln('    [OK] Uploaded $fname');
          final String linkType =
              (fname.endsWith('.exe') ||
                      fname.endsWith('.zip') ||
                      fname.endsWith('.apk') ||
                      fname.endsWith('.msix'))
                  ? 'package'
                  : 'other';
          uploadedLinks.add(<String, String>{
            'name': labels[fname] ?? fname,
            'url': packageUrl,
            'link_type': linkType,
            'direct_asset_path': '/downloads/$fname',
          });
        } else {
          stderrSink.writeln(
            '    [ERROR] Package upload failed for $fname: HTTP ${resp.statusCode} ${resp.body}',
          );
          failedUploads.add(fname);
        }
      } catch (e) {
        stderrSink.writeln('    [ERROR] Network error uploading $fname: $e');
        failedUploads.add(fname);
      }
    }

    if (failedUploads.isNotEmpty) {
      stderrSink.writeln(
        '[!] Failed to upload ${failedUploads.length} artifact(s) to GitLab Generic Packages: ${failedUploads.join(', ')}',
      );
      return 1;
    }

    if (packagesOnly) {
      stdoutSink.writeln(
        '[SUCCESS] Uploaded ${uploadedLinks.length} artifact(s) to GitLab Generic Packages for $targetTag.',
      );
      return 0;
    }

    final List<String> tableLines = <String>[
      '',
      '---',
      '## Release Downloads & Direct Artifacts',
      '',
      '| Artifact | Type | Direct Download |',
      '| :--- | :--- | :--- |',
      for (final Map<String, String> item in uploadedLinks)
        "| **${item['name']}** | `${item['link_type']}` | [Download](${item['url']}) |",
    ];
    final String fullDescription = '$notesBody\n${tableLines.join('\n')}\n';

    stdoutSink.writeln('[*] Registering GitLab Release for tag $targetTag...');
    final http.Response createResp = await _sendJsonRequest(
      client,
      method: 'POST',
      url: '$apiBase/releases',
      headers: headers,
      body: <String, dynamic>{
        'name': releaseTitle,
        'tag_name': targetTag,
        'description': fullDescription,
        'assets': uploadedLinks.isNotEmpty
            ? <String, dynamic>{'links': uploadedLinks}
            : <String, dynamic>{},
      },
      allowLoopbackHttp: allowLoopbackHttp,
    );

    if (createResp.statusCode >= 200 && createResp.statusCode < 300) {
      final Map<String, dynamic> data = createResp.body.isNotEmpty
          ? Map<String, dynamic>.from(jsonDecode(createResp.body) as Map)
          : <String, dynamic>{};
      final String projectPath = project.contains('/')
          ? project
          : ((environment ?? Platform.environment)['CI_PROJECT_PATH'] ??
              'ryu-group7483245/ai-netcontroller');
      final Object? linksObj = data['_links'];
      final String relUrl = (linksObj is Map && linksObj['self'] != null)
          ? linksObj['self'].toString()
          : '$validatedHost/$projectPath/-/releases/$targetTag';
      stdoutSink.writeln('\n[SUCCESS] GitLab Release successfully created!');
      stdoutSink.writeln('  - Release URL: $relUrl');
      stdoutSink.writeln('  - Tag: $targetTag');
      stdoutSink.writeln('  - Total Assets Linked: ${uploadedLinks.length}');
      return 0;
    }

    if (createResp.statusCode == 409) {
      stdoutSink.writeln(
        '[*] Release $targetTag already exists. Updating metadata and asset links...',
      );
      final http.Response updResp = await _sendJsonRequest(
        client,
        method: 'PUT',
        url: '$apiBase/releases/$encodedTag',
        headers: headers,
        body: <String, dynamic>{
          'name': releaseTitle,
          'description': fullDescription,
        },
        allowLoopbackHttp: allowLoopbackHttp,
      );
      if (updResp.statusCode < 200 || updResp.statusCode >= 300) {
        stderrSink.writeln(
          '[ERROR] Failed to update GitLab release: ${updResp.statusCode} ${updResp.body}',
        );
        return 1;
      }

      final String linksEndpoint = '$apiBase/releases/$encodedTag/assets/links';
      final Map<String, int> existingByName = <String, int>{};
      final http.Response listResp = await _sendJsonRequest(
        client,
        method: 'GET',
        url: linksEndpoint,
        headers: headers,
        allowLoopbackHttp: allowLoopbackHttp,
      );
      if (listResp.statusCode == 200 && listResp.body.isNotEmpty) {
        final Object? decoded = jsonDecode(listResp.body);
        if (decoded is List) {
          for (final Object? item in decoded) {
            if (item is Map && item['name'] != null && item['id'] is int) {
              existingByName[item['name'].toString()] = item['id'] as int;
            }
          }
        }
      }

      for (final Map<String, String> item in uploadedLinks) {
        final int? existingId = existingByName[item['name']];
        if (existingId != null) {
          await _sendJsonRequest(
            client,
            method: 'DELETE',
            url: '$linksEndpoint/$existingId',
            headers: headers,
            allowLoopbackHttp: allowLoopbackHttp,
          );
        }
        await _sendJsonRequest(
          client,
          method: 'POST',
          url: linksEndpoint,
          headers: headers,
          body: item,
          allowLoopbackHttp: allowLoopbackHttp,
        );
      }
      stdoutSink.writeln(
        '[SUCCESS] GitLab Release updated for $targetTag (${uploadedLinks.length} asset links synced)',
      );
      return 0;
    }

    stderrSink.writeln(
      '[ERROR] Failed to create GitLab release: ${createResp.statusCode} - ${createResp.body}',
    );
    return 1;
  } catch (e) {
    stderrSink.writeln('[ERROR] GitLab API network error: $e');
    return 1;
  } finally {
    if (httpClient == null) client.close();
  }
}

class PublishCommand extends Command<int> {
  PublishCommand({this.out, this.err}) {
    argParser
      ..addOption(
        'platform',
        defaultsTo: 'github',
        allowed: <String>['github', 'gitlab', 'all', 'both'],
        help: 'Target release platform (github, gitlab, all, both).',
      )
      ..addOption('tag', help: 'Target release tag (defaults to VERSION.json).')
      ..addOption('title', help: 'Release title override.')
      ..addOption(
        'repo',
        defaultsTo:
            Platform.environment['GITHUB_REPOSITORY'] ?? kDefaultGithubRepo,
        help: 'GitHub repository slug (owner/name).',
      )
      ..addFlag('prerelease', negatable: false, help: 'Mark GitHub release as prerelease.')
      ..addOption(
        'project',
        defaultsTo: Platform.environment['CI_PROJECT_ID'] ?? kDefaultGitlabProject,
        help: 'GitLab project ID or namespace/path.',
      )
      ..addOption(
        'project-id',
        hide: true,
        help: 'Alias for --project.',
      )
      ..addOption(
        'host',
        defaultsTo: Platform.environment['CI_SERVER_URL'] ?? kDefaultGitlabHost,
        help: 'GitLab HTTPS host base URL.',
      )
      ..addFlag(
        'packages-only',
        negatable: false,
        help: 'GitLab: upload Generic Packages without creating/updating release entry.',
      )
      ..addFlag(
        'skip-checksum-verify',
        negatable: false,
        help: 'Skip pre-upload SHA256SUMS.txt validation.',
      )
      ..addFlag('dry-run', negatable: false, help: 'Simulate publication without network I/O.')
      ..addOption('root', help: 'Override repository root directory.');
  }

  final StringSink? out;
  final StringSink? err;

  @override
  String get name => 'publish';

  @override
  String get description =>
      'Publish SHA-256 verified release artifacts symmetrically to GitHub and/or GitLab via streaming HTTP uploads.';

  @override
  Future<int> run() async {
    final StringSink stdoutSink = out ?? stdout;
    final StringSink stderrSink = err ?? stderr;
    final Directory repoRoot = resolveRepoRoot(argResults!['root'] as String?);
    final String? tagArg = argResults!['tag'] as String?;
    final String tag = (tagArg != null && tagArg.trim().isNotEmpty)
        ? tagArg.trim()
        : getReleaseTag(repoRoot);

    final String platform = (argResults!['platform'] as String).toLowerCase();
    final bool doGithub =
        platform == 'github' || platform == 'all' || platform == 'both';
    final bool doGitlab =
        platform == 'gitlab' || platform == 'all' || platform == 'both';

    int exitCode = 0;
    if (doGithub) {
      stdoutSink.writeln('[*] Dispatching release publisher for platform: github');
      final int rc = await publishGithubRelease(
        repoRoot: repoRoot,
        tag: tag,
        repo: argResults!['repo'] as String,
        titleOverride: argResults!['title'] as String?,
        prereleaseFlag: argResults!['prerelease'] as bool,
        skipChecksumVerify: argResults!['skip-checksum-verify'] as bool,
        dryRun: argResults!['dry-run'] as bool,
        out: stdoutSink,
        err: stderrSink,
      );
      if (rc != 0) {
        stderrSink.writeln('[!] Release publisher failed for platform github (exit $rc).');
        exitCode = rc;
      }
    }

    if (doGitlab) {
      stdoutSink.writeln('[*] Dispatching release publisher for platform: gitlab');
      final String? projectIdAlias = argResults!['project-id'] as String?;
      final String resolvedProject =
          (projectIdAlias != null && projectIdAlias.trim().isNotEmpty)
              ? projectIdAlias.trim()
              : argResults!['project'] as String;
      final int rc = await publishGitlabRelease(
        repoRoot: repoRoot,
        tag: tag,
        project: resolvedProject,
        host: argResults!['host'] as String,
        titleOverride: argResults!['title'] as String?,
        packagesOnly: argResults!['packages-only'] as bool,
        skipChecksumVerify: argResults!['skip-checksum-verify'] as bool,
        dryRun: argResults!['dry-run'] as bool,
        out: stdoutSink,
        err: stderrSink,
      );
      if (rc != 0) {
        stderrSink.writeln('[!] Release publisher failed for platform gitlab (exit $rc).');
        exitCode = rc;
      }
    }

    return exitCode;
  }
}
