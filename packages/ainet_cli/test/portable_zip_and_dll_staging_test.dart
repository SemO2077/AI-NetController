import 'dart:io';

import 'package:ainet_cli/ainet_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('DLL staging, portable ZIP assembly, and expanded sync-version', () {
    test('buildHostNative stages ainet_native.dll into daemon/build and releases/<tag>', () async {
      if (!Platform.isWindows) return;
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_cli_stage_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final Directory nativeDir = Directory(p.join(tmp.path, 'native', 'win', 'ainet_native'))
        ..createSync(recursive: true);
      File(p.join(nativeDir.path, 'CMakeLists.txt')).writeAsStringSync('project(ainet_native VERSION 0.140.0)');
      final Directory nativeBuild = Directory(p.join(nativeDir.path, 'build'))
        ..createSync(recursive: true);
      File(p.join(nativeBuild.path, 'ainet_native.dll')).writeAsBytesSync(<int>[1, 2, 3, 4]);

      final Directory shimDir = Directory(p.join(tmp.path, 'native', 'win', 'launcher_shim'))
        ..createSync(recursive: true);
      File(p.join(shimDir.path, 'CMakeLists.txt')).writeAsStringSync('project(shim VERSION 0.140.0)');
      final Directory shimBuild = Directory(p.join(shimDir.path, 'build'))
        ..createSync(recursive: true);
      File(p.join(shimBuild.path, 'AI_NetController.exe')).writeAsBytesSync(<int>[5, 6, 7]);

      await buildHostNative(
        repoRoot: tmp,
        relTag: 'v0.140.0',
        runner: (
          String exe,
          List<String> args, {
          String? workingDirectory,
          Map<String, String>? environment,
          bool runInShell = false,
        }) async => ProcessResult(1, 0, 'ok', ''),
        out: StringBuffer(),
      );

      expect(
        File(p.join(tmp.path, 'apps', 'host', 'daemon', 'build', 'ainet_native.dll')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(tmp.path, 'public', 'releases', 'v0.140.0', 'ainet_native.dll')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(tmp.path, 'public', 'releases', 'v0.140.0', 'AI_NetController_Launcher_v0.140.0_win64.exe')).existsSync(),
        isTrue,
      );
    });

    test('assemblePortableZip bundles host, DLL, desktop UI, launcher shim, web/, and PATCH_NOTES.md', () async {
      if (!Platform.isWindows) return;
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_cli_zip_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final Directory daemonBuild = Directory(p.join(tmp.path, 'apps', 'host', 'daemon', 'build'))
        ..createSync(recursive: true);
      File(p.join(daemonBuild.path, 'ainet_host.exe')).writeAsStringSync('host-exe');

      final Directory dllBuild = Directory(p.join(tmp.path, 'native', 'win', 'ainet_native', 'build'))
        ..createSync(recursive: true);
      File(p.join(dllBuild.path, 'ainet_native.dll')).writeAsStringSync('native-dll');

      final Directory shimBuild = Directory(p.join(tmp.path, 'native', 'win', 'launcher_shim', 'build'))
        ..createSync(recursive: true);
      File(p.join(shimBuild.path, 'AI_NetController.exe')).writeAsStringSync('shim-exe');

      final Directory uiRunner = Directory(
        p.join(tmp.path, 'apps', 'host', 'desktop_ui', 'build', 'windows', 'x64', 'runner', 'Release'),
      )..createSync(recursive: true);
      File(p.join(uiRunner.path, 'ainet_host_ui.exe')).writeAsStringSync('ui-exe');
      File(p.join(uiRunner.path, 'flutter_windows.dll')).writeAsStringSync('flutter-dll');
      final Directory uiData = Directory(p.join(uiRunner.path, 'data'))..createSync();
      File(p.join(uiData.path, 'app.so')).writeAsStringSync('app-so');

      final Directory webDist = Directory(p.join(tmp.path, 'apps', 'web', 'dist'))
        ..createSync(recursive: true);
      File(p.join(webDist.path, 'index.html')).writeAsStringSync('<html></html>');

      File(p.join(tmp.path, 'PATCH_NOTES.md')).writeAsStringSync('# Notes');

      final File? zip = await assemblePortableZip(
        repoRoot: tmp,
        relTag: 'v0.140.0',
        out: StringBuffer(),
      );
      expect(zip, isNotNull);
      expect(zip!.existsSync(), isTrue);

      final ProcessResult listing = await Process.run(
        'tar',
        <String>['-tf', zip.path],
      );
      expect(listing.exitCode, equals(0), reason: '${listing.stderr}');
      final String entries = listing.stdout.toString().replaceAll('\\', '/');
      expect(entries, contains('ainet_host.exe'));
      expect(entries, contains('ainet_native.dll'));
      expect(entries, contains('ainet_host_ui.exe'));
      expect(entries, contains('flutter_windows.dll'));
      expect(entries, contains('data/app.so'));
      expect(entries, contains('AI_NetController.exe'));
      expect(entries, contains('web/index.html'));
      expect(entries, contains('PATCH_NOTES.md'));
    });

    test('syncAllVersions updates daemon, desktop_ui, ainet_core, ainet_cli, and native CMakeLists', () {
      final Directory repoRoot = resolveRepoRoot();
      final Directory tmp = Directory.systemTemp.createTempSync('ainet_sync_all_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      const List<String> files = <String>[
        'VERSION.json',
        'package.json',
        'package-lock.json',
        'apps/mobile/pubspec.yaml',
        'apps/web/src/constants/version.ts',
        'apps/mobile/lib/constants/version.dart',
        'apps/host/daemon/pubspec.yaml',
        'apps/host/desktop_ui/pubspec.yaml',
        'packages/ainet_core/pubspec.yaml',
        'packages/ainet_cli/pubspec.yaml',
        'native/win/ainet_native/CMakeLists.txt',
        'native/win/launcher_shim/CMakeLists.txt',
      ];
      for (final String rel in files) {
        final File src = File(p.join(repoRoot.path, rel));
        final File dst = File(p.join(tmp.path, rel));
        dst.parent.createSync(recursive: true);
        dst.writeAsBytesSync(src.readAsBytesSync());
      }

      final Map<String, dynamic> bumped = loadVersionManifest(tmp);
      bumped['semver'] = '0.150.1';
      bumped['androidVersionCode'] = 150001;
      bumped['label'] = '0.150.01-beta';
      File(p.join(tmp.path, 'VERSION.json')).writeAsStringSync('${prettyJsonEncode(bumped)}\n');

      final SyncVersionResult res = syncAllVersions(tmp, checkOnly: false, out: StringBuffer(), err: StringBuffer());
      expect(res.ok, isTrue);
      expect(res.totalTargets, equals(11));
      expect(res.changedOrDrifted.length, equals(11));

      expect(File(p.join(tmp.path, 'apps/host/daemon/pubspec.yaml')).readAsStringSync(), contains('version: 0.150.1'));
      expect(File(p.join(tmp.path, 'apps/host/desktop_ui/pubspec.yaml')).readAsStringSync(), contains('version: 0.150.1+150001'));
      expect(File(p.join(tmp.path, 'packages/ainet_core/pubspec.yaml')).readAsStringSync(), contains('version: 0.150.1'));
      expect(File(p.join(tmp.path, 'packages/ainet_cli/pubspec.yaml')).readAsStringSync(), contains('version: 0.150.1'));
      expect(File(p.join(tmp.path, 'native/win/ainet_native/CMakeLists.txt')).readAsStringSync(), contains('project(ainet_native VERSION 0.150.1 LANGUAGES CXX)'));
      expect(File(p.join(tmp.path, 'native/win/launcher_shim/CMakeLists.txt')).readAsStringSync(), contains('project(ai_netcontroller_launcher_shim VERSION 0.150.1 LANGUAGES CXX)'));
    });
  });
}
