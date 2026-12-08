/// Executable entrypoint for `ainet_host.exe` (compiled via `dart compile exe`).
library;

import 'dart:async';
import 'dart:io';

import 'package:ainet_host/ainet_host.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> arguments) async {
  final ArgParser parser = ArgParser()
    ..addOption('ws-host', help: 'WebSocket bind host (default: config bind_host / 0.0.0.0)')
    ..addOption('ws-port', help: 'WebSocket port (default: config port / 8765)')
    ..addOption('http-host', defaultsTo: '127.0.0.1', help: 'HTTP control server bind host')
    ..addOption('http-port', defaultsTo: '3000', help: 'HTTP control server port')
    ..addFlag('allow-lan-web', defaultsTo: false, help: 'Bind HTTP control server on LAN (0.0.0.0)')
    ..addOption('web-dist', help: 'Path to built web console assets (apps/web/dist)')
    ..addOption('releases-dir', help: 'Path to local releases directory (public/releases)')
    ..addOption('config-dir', help: 'Override AppData config directory')
    ..addOption('install-dir', help: 'Override A/B updater install root directory')
    ..addOption('health-file', help: 'Startup health JSON path for launcher_shim')
    ..addOption('dll', help: 'Explicit path to ainet_native.dll')
    ..addFlag('headless', defaultsTo: false, help: 'Run without native DLL/tray (headless/CI mode)')
    ..addFlag('no-tray', defaultsTo: false, help: 'Disable Windows system tray icon')
    ..addFlag('no-mdns', defaultsTo: false, help: 'Disable mDNS advertisement')
    ..addFlag('no-discovery', defaultsTo: false, help: 'Disable UDP 8766 & mDNS discovery')
    ..addFlag('version', abbr: 'v', negatable: false, help: 'Print version and exit')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show CLI usage');

  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('Argument error: ${e.message}');
    stderr.writeln(parser.usage);
    exit(2);
  }

  if (args.flag('help')) {
    stdout.writeln('AI NetController Unified Host Daemon (ainet_host v$kDefaultAppVersion)');
    stdout.writeln(parser.usage);
    return;
  }

  if (args.flag('version')) {
    stdout.writeln(kDefaultAppVersion);
    return;
  }

  final int? wsPort = args.option('ws-port') != null
      ? int.tryParse(args.option('ws-port')!)
      : null;
  final int httpPort =
      int.tryParse(args.option('http-port') ?? '3000') ?? 3000;
  final bool allowLanWeb =
      args.flag('allow-lan-web') || Platform.environment['ALLOW_LAN_WEB'] == 'true';

  final String? webDistArg = args.option('web-dist') ?? Platform.environment['AINET_WEB_DIST'];
  Directory? webDistDir;
  if (webDistArg != null && webDistArg.trim().isNotEmpty) {
    webDistDir = Directory(webDistArg.trim());
  } else {
    final Directory defaultDist =
        Directory(p.join(Directory.current.path, 'apps', 'web', 'dist'));
    if (defaultDist.existsSync()) webDistDir = defaultDist;
  }

  final String? relArg = args.option('releases-dir');
  Directory? releasesDir;
  if (relArg != null && relArg.trim().isNotEmpty) {
    releasesDir = Directory(relArg.trim());
  } else {
    final Directory defaultRel =
        Directory(p.join(Directory.current.path, 'public', 'releases'));
    if (defaultRel.existsSync()) releasesDir = defaultRel;
  }

  final Completer<int> exitCompleter = Completer<int>();
  void requestExit(int code) {
    if (!exitCompleter.isCompleted) exitCompleter.complete(code);
  }

  final HostDaemon daemon = HostDaemon(
    options: HostDaemonOptions(
      wsHost: args.option('ws-host'),
      wsPort: wsPort,
      httpHost: args.option('http-host') ?? '127.0.0.1',
      httpPort: httpPort,
      allowLanWeb: allowLanWeb,
      webDistDir: webDistDir,
      releasesDir: releasesDir,
      repoRootDir: Directory.current,
      appDataDir: args.option('config-dir') != null
          ? Directory(args.option('config-dir')!)
          : null,
      installDir: args.option('install-dir') != null
          ? Directory(args.option('install-dir')!)
          : null,
      healthFilePath: args.option('health-file'),
      nativeDllPath: args.option('dll'),
      headless: args.flag('headless'),
      enableDiscovery: !args.flag('no-discovery'),
      enableMdns: !args.flag('no-mdns'),
      enableTray: !args.flag('no-tray'),
    ),
    onRequestExit: requestExit,
  );

  await daemon.start();
  stdout.writeln(
    '[ainet_host v$kDefaultAppVersion] WS :${daemon.wsServer.boundPort} | '
    'HTTP http://${allowLanWeb ? "0.0.0.0" : (args.option("http-host") ?? "127.0.0.1")}:${daemon.httpServer.boundPort} | '
    'native=${daemon.nativeApi.backendLabel}',
  );

  final StreamSubscription<ProcessSignal> sigIntSub =
      ProcessSignal.sigint.watch().listen((_) => requestExit(0));
  StreamSubscription<ProcessSignal>? sigTermSub;
  if (!Platform.isWindows) {
    sigTermSub = ProcessSignal.sigterm.watch().listen((_) => requestExit(0));
  }

  final int finalExitCode = await exitCompleter.future;
  await sigIntSub.cancel();
  await sigTermSub?.cancel();
  await daemon.stop();
  exit(finalExitCode);
}
