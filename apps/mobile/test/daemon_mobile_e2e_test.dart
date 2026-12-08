import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_netcontroller/ai_netcontroller.dart';
import 'package:ai_netcontroller/main.dart' as app;

String? _resolveDartExecutable() {
  final String exeName = Platform.isWindows ? 'dart.exe' : 'dart';
  final String sep = Platform.pathSeparator;

  // 1. Check Flutter SDK cache Dart SDK relative to FLUTTER_ROOT or flutter_tester
  final String? flRoot = Platform.environment['FLUTTER_ROOT'];
  if (flRoot != null && flRoot.trim().isNotEmpty) {
    final File cand = File('$flRoot${sep}bin${sep}cache${sep}dart-sdk${sep}bin$sep$exeName');
    if (cand.existsSync()) return cand.path;
  }

  Directory cur = File(Platform.resolvedExecutable).parent;
  for (int i = 0; i < 8; i++) {
    final File cand = File('${cur.path}${sep}dart-sdk${sep}bin$sep$exeName');
    if (cand.existsSync()) return cand.path;
    final File binCand = File('${cur.path}${sep}bin${sep}cache${sep}dart-sdk${sep}bin$sep$exeName');
    if (binCand.existsSync()) return binCand.path;
    final Directory parent = cur.parent;
    if (parent.path == cur.path) break;
    cur = parent;
  }

  // 2. Scan PATH for direct binary executable
  final String pathEnv = Platform.environment['PATH'] ?? '';
  final String pathSep = Platform.isWindows ? ';' : ':';
  for (final String dir in pathEnv.split(pathSep)) {
    if (dir.trim().isEmpty) continue;
    final File direct = File('${dir.trim()}$sep$exeName');
    if (direct.existsSync()) return direct.path;
    final File cacheSdk = File('${dir.trim()}${sep}cache${sep}dart-sdk${sep}bin$sep$exeName');
    if (cacheSdk.existsSync()) return cacheSdk.path;
  }
  return null;
}

class _DaemonHarness {
  final Directory tmpDir;
  final Process process;
  final int port;
  final String psk;
  final String pin;
  final Stream<String> stdoutLines;
  final StringBuffer stderrBuffer;

  _DaemonHarness({
    required this.tmpDir,
    required this.process,
    required this.port,
    required this.psk,
    required this.pin,
    required this.stdoutLines,
    required this.stderrBuffer,
  });

  String get stderrText => stderrBuffer.toString();

  static Directory _findRepoRoot() {
    var dir = Directory.current;
    for (int i = 0; i < 6; i++) {
      final daemonEntry = File(
        '${dir.path}${Platform.pathSeparator}apps${Platform.pathSeparator}host${Platform.pathSeparator}daemon${Platform.pathSeparator}bin${Platform.pathSeparator}ainet_host.dart',
      );
      if (daemonEntry.existsSync()) {
        return dir;
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    throw StateError(
      'Could not locate repo root containing apps/host/daemon/bin/ainet_host.dart from ${Directory.current.path}',
    );
  }

  static Future<_DaemonHarness> start({
    String psk = 'flutter_e2e_test_secret_1234',
    String pin = '482910',
  }) async {
    final root = _findRepoRoot();
    final daemonDir = Directory(
      '${root.path}${Platform.pathSeparator}apps${Platform.pathSeparator}host${Platform.pathSeparator}daemon',
    );
    final tmpDir = Directory.systemTemp.createTempSync('ainet_mobile_e2e_');
    final configDir = Directory('${tmpDir.path}${Platform.pathSeparator}config')
      ..createSync(recursive: true);
    final installDir = Directory('${tmpDir.path}${Platform.pathSeparator}install')
      ..createSync(recursive: true);
    final healthFile = File('${tmpDir.path}${Platform.pathSeparator}health.json');

    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    File('${configDir.path}${Platform.pathSeparator}config.json').writeAsStringSync(
      jsonEncode(<String, dynamic>{
        'config_schema_version': 2,
        'version': '0.130.0',
        'pairing_pin': pin,
        'pin_issued_at': nowSec + 3600,
        'pin_ttl_seconds': 900,
        'pairing_token': 'ainet_mobile_e2e_paired_token',
        'subnet_geofence_only': false,
      }),
    );

    final String? resolvedDart = _resolveDartExecutable();
    final proc = await Process.start(
      resolvedDart ?? 'dart',
      <String>[
        'run',
        'bin/ainet_host.dart',
        '--headless',
        '--ws-host',
        '127.0.0.1',
        '--ws-port',
        '0',
        '--http-host',
        '127.0.0.1',
        '--http-port',
        '0',
        '--config-dir',
        configDir.path,
        '--install-dir',
        installDir.path,
        '--health-file',
        healthFile.path,
        '--no-tray',
        '--no-mdns',
        '--no-discovery',
      ],
      workingDirectory: daemonDir.path,
      environment: <String, String>{
        'AI_AGENT_SECRET': psk,
        'CST_AGENT_SECRET': psk,
      },
      runInShell: resolvedDart == null && Platform.isWindows,
    );

    final linesController = StreamController<String>.broadcast();
    final errBuffer = StringBuffer();
    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(
      linesController.add,
      onError: linesController.addError,
      onDone: linesController.close,
    );
    proc.stderr.transform(utf8.decoder).listen(errBuffer.write);

    final deadline = DateTime.now().add(const Duration(seconds: 25));
    Map<String, dynamic>? healthJson;
    while (DateTime.now().isBefore(deadline)) {
      if (healthFile.existsSync()) {
        try {
          final raw = healthFile.readAsStringSync().trim();
          if (raw.isNotEmpty) {
            final parsed = jsonDecode(raw) as Map<String, dynamic>;
            if (parsed['port'] is int && (parsed['port'] as int) > 0) {
              healthJson = parsed;
              break;
            }
          }
        } catch (_) {}
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    if (healthJson == null) {
      proc.kill();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      throw StateError(
        'Dart Host Daemon subprocess failed to write health file in time.\nstderr:\n$errBuffer',
      );
    }
    final port = (healthJson['port'] as num).toInt();

    return _DaemonHarness(
      tmpDir: tmpDir,
      process: proc,
      port: port,
      psk: psk,
      pin: pin,
      stdoutLines: linesController.stream,
      stderrBuffer: errBuffer,
    );
  }

  Future<void> dispose() async {
    process.kill();
    await process.exitCode.timeout(const Duration(seconds: 3), onTimeout: () => -1);
    if (tmpDir.existsSync()) {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides? previousHttpOverrides;
  _DaemonHarness? daemon;

  setUpAll(() async {
    previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    daemon = await _DaemonHarness.start();
  });

  tearDownAll(() async {
    await daemon?.dispose();
    HttpOverrides.global = previousHttpOverrides;
  });

  group('Mobile <-> Live PC Daemon End-to-End Integration', () {
    test('PIN PAIR exchange returns pairingToken and executes real OP_SHELL command', () async {
      final liveDaemon = daemon!;
      final pairResult = await HostConnectionClient.pairWithHostPin(
        ip: '127.0.0.1',
        port: liveDaemon.port,
        pin: liveDaemon.pin,
        deviceName: 'Flutter Test Mobile',
      );
      expect(
        pairResult,
        isNotNull,
        reason: 'Expected encrypted PAIR_INIT/PAIR_FINISH handshake to succeed.\nstderr:\n${liveDaemon.stderrText}',
      );
      expect(pairResult!.pairingToken, equals('ainet_mobile_e2e_paired_token'));

      final client = HostConnectionClient(
        hostIp: '127.0.0.1',
        port: liveDaemon.port,
        sharedSecret: pairResult.pairingToken,
      );
      try {
        await client.ensureConnected(timeout: const Duration(seconds: 7));
        expect(client.isAuthenticated, isTrue);
        expect(client.isVaultEstablished, isTrue);

        final shellRes = await client.executeCommand(
          'echo MOBILE_DAEMON_E2E_OK',
          timeout: const Duration(seconds: 6),
        );
        expect(shellRes.exitCode, equals(0));
        expect(shellRes.output, contains('MOBILE_DAEMON_E2E_OK'));
      } finally {
        client.dispose();
      }
    });

    testWidgets(
      'ViewportStreamWidget connects, authenticates, renders stream & hydrates FleetNotifier telemetry',
      (WidgetTester tester) async {
        // Test at a compact 390x844 phone viewport size to catch overflow issues too.
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final container = ProviderContainer();
        addTearDown(() {
          HostConnectionPool.instance.disposeAll();
          container.dispose();
        });

        final liveDaemon = daemon!;
        container.read(app.fleetProvider.notifier).addHost(
              app.HostState(
                id: 'PC-127-0-0-1',
                name: 'Host PC (Local)',
                ip: '127.0.0.1',
                wsPort: liveDaemon.port,
                mac: '00:00:00:00:00:00',
                isOnline: true,
                sharedSecret: liveDaemon.psk,
              ),
            );

        final receivedTelemetry = <Map<String, dynamic>>[];

        await tester.runAsync(() async {
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                home: Scaffold(
                  body: Consumer(
                    builder: (context, ref, _) {
                      final hosts = ref.watch(app.fleetProvider);
                      final host = hosts.first;
                      return Column(
                        children: [
                          ResponsiveDeviceCard(
                            id: host.id,
                            name: host.name,
                            ip: host.ip,
                            mac: host.mac,
                            isOnline: host.isOnline,
                            cpuUsage: host.cpuUsage,
                            ramUsage: host.ramUsage,
                          ),
                          SizedBox(
                            width: double.infinity,
                            height: 240,
                            child: ViewportStreamWidget(
                              hostIp: host.ip,
                              hostName: host.name,
                              wsPort: host.wsPort,
                              sharedSecret: host.sharedSecret,
                              onTelemetry: (data) {
                                receivedTelemetry.add(data);
                                ref
                                    .read(app.fleetProvider.notifier)
                                    .updateTelemetryByIp(host.ip, data);
                              },
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          );

          // Allow WebSocket handshake, JPEG frame, and OP_TELEMETRY arrival (telemetry interval = 2.0s)
          final deadline = DateTime.now().add(const Duration(seconds: 7));
          while (receivedTelemetry.isEmpty && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            await tester.pump();
          }

          // Scroll dock if needed and tap ESC to verify OP_INPUT dispatch to the live daemon
          final escButton = find.text('ESC');
          if (escButton.evaluate().isNotEmpty) {
            await tester.ensureVisible(escButton);
            await tester.pump();
            await tester.tap(escButton);
            await tester.pump();
          }

          // Also verify didUpdateWidget reconnects cleanly when sharedSecret changes
          container
              .read(app.fleetProvider.notifier)
              .setHostSecret('127.0.0.1', 'ainet_mobile_e2e_paired_token');
          await tester.pump();
          final reauthDeadline = DateTime.now().add(const Duration(seconds: 4));
          while (DateTime.now().isBefore(reauthDeadline) &&
              find.text('L-CLICK').evaluate().isEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            await tester.pump();
          }
        });

        await tester.pump();

        expect(
          receivedTelemetry,
          isNotEmpty,
          reason: 'Expected live OP_TELEMETRY from Dart Host Daemon.\nstderr:\n${liveDaemon.stderrText}',
        );
        final updatedHost = container.read(app.fleetProvider).first;
        expect(updatedHost.name, isNot(equals('Host PC (Local)')));
        expect(updatedHost.osName, isNotEmpty);
        expect(updatedHost.ramTotalGb, greaterThanOrEqualTo(0));
        expect(updatedHost.cpuCores, greaterThan(0));
        expect(find.text('L-CLICK'), findsOneWidget);
        expect(find.text(updatedHost.name), findsAtLeastNWidgets(1));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Full AINetControllerApp expanded dashboard shows live telemetry and runs OP_SHELL via Run button',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1100, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final liveDaemon = daemon!;
        final container = ProviderContainer();
        addTearDown(() {
          HostConnectionPool.instance.disposeAll();
          container.dispose();
        });

        container.read(app.fleetProvider.notifier).addHost(
              app.HostState(
                id: 'PC-127-0-0-1',
                name: 'Host PC (Local)',
                ip: '127.0.0.1',
                wsPort: liveDaemon.port,
                mac: '00:00:00:00:00:00',
                isOnline: true,
                sharedSecret: liveDaemon.psk,
              ),
            );
        container.read(app.selectedHostIdProvider.notifier).state = 'PC-127-0-0-1';

        await tester.runAsync(() async {
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: const app.AINetControllerApp(),
            ),
          );

          // Wait for inline ViewportStreamWidget to connect and populate live OS/CPU telemetry
          final deadline = DateTime.now().add(const Duration(seconds: 7));
          while (container.read(app.fleetProvider).first.osName.isEmpty &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            await tester.pump();
          }

          // Enter a real command and tap Run in the embedded terminal pane
          final cmdField = find.byType(TextField).first;
          await tester.enterText(cmdField, 'echo FULL_APP_UI_OK');
          await tester.pump();

          final runButton = find.text('Run');
          await tester.ensureVisible(runButton);
          await tester.tap(runButton);
          await tester.pump();

          final cmdDeadline = DateTime.now().add(const Duration(seconds: 6));
          while (find.textContaining('FULL_APP_UI_OK').evaluate().isEmpty &&
              DateTime.now().isBefore(cmdDeadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            await tester.pump();
          }
        });

        await tester.pump();
        final hydrated = container.read(app.fleetProvider).first;
        expect(
          hydrated.name,
          isNot(equals('Host PC (Local)')),
          reason: 'Expected hostname telemetry update from Dart Host Daemon.\nstderr:\n${liveDaemon.stderrText}',
        );
        expect(find.textContaining('OS: '), findsOneWidget);
        expect(find.textContaining('RAM: '), findsOneWidget);
        expect(find.text('Mode: Interactive'), findsOneWidget);
        expect(find.textContaining('FULL_APP_UI_OK'), findsAtLeastNWidgets(1));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
