import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ainet_host_ui/api/daemon_api.dart';
import 'package:ainet_host_ui/app.dart';
import 'package:ainet_host_ui/controller/host_controller.dart';
import 'package:ainet_host_ui/controller/host_preferences.dart';
import 'package:ainet_host_ui/main.dart';
import 'package:ainet_host_ui/models/models.dart';
import 'package:ainet_host_ui/theme/cyber_glass_theme.dart';
import 'package:ainet_host_ui/widgets/glass_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_daemon_api.dart';

class _TrackingFakeApi extends FakeDaemonApi {
  _TrackingFakeApi({
    super.baseUri,
    super.initialDaemon,
    this.hitlCallCounter,
    this.stateGate,
  });

  final void Function()? hitlCallCounter;
  final Completer<void>? stateGate;

  @override
  Future<DaemonState> getDaemonState() async {
    if (stateGate != null) {
      await stateGate!.future;
    }
    return super.getDaemonState();
  }

  @override
  Future<List<PendingApproval>> getPendingApprovals() async {
    hitlCallCounter?.call();
    return super.getPendingApprovals();
  }
}

class _PassthroughHttpOverrides extends HttpOverrides {}

class _OfflineFakeApi extends FakeDaemonApi {
  @override
  Future<DaemonState> getDaemonState() async {
    throw const DaemonApiException('Daemon unreachable at http://127.0.0.1:3000');
  }
}

void main() {
  test('parses real daemon schema: timestamp, device, pinIssuedAt 0/null, native, stream, monitors, pendingApprovals, sha256/changelog',
      () {
    final state = DaemonState.fromJson(<String, Object?>{
      'hostname': 'REAL-HOST',
      'isRunning': true,
      'pinIssuedAt': 0,
      'native': <String, Object?>{
        'available': false,
        'backendLabel': 'HEADLESS',
        'abiVersion': 1,
        'lastError': 'ainet_native.dll not found',
      },
      'stream': <String, Object?>{
        'active': true,
        'paused': false,
        'codec': 'hevc',
        'codecPolicy': 'hevc',
        'encoderName': 'AMF HEVC',
        'h264Available': true,
        'hevcAvailable': true,
        'hwAccel': true,
        'captureFps': 59.5,
        'targetFps': 60,
        'width': 2560,
        'height': 1440,
        'bitrateKbps': 15200,
        'droppedFrames': 3,
        'activeMonitorIndex': 1,
        'cursorEnabled': false,
        'monitors': <Object?>[
          <String, Object?>{
            'index': 0,
            'name': 'DISPLAY1',
            'width': 1920,
            'height': 1080,
            'left': 0,
            'top': 0,
            'isPrimary': true,
            'dpi': 96,
          },
          <String, Object?>{
            'index': 1,
            'name': 'DISPLAY2',
            'width': 2560,
            'height': 1440,
            'left': 1920,
            'top': 0,
            'isPrimary': false,
            'dpi': 120,
          },
        ],
      },
      'pendingApprovals': <Object?>[
        <String, Object?>{
          'approvalId': 'apr-folded-1',
          'command': 'ipconfig /flushdns',
          'reason': 'Network reset',
          'createdAt': 1700000000,
          'expiresAt': 1700000030,
        },
      ],
      'clients': <Object?>[
        <String, Object?>{
          'sessionId': 'sess-99',
          'device': 'Galaxy Tab S9',
          'ip': '192.168.1.77',
          'rttMs': 9.2,
          'decodeMs': 3.4,
          'renderFps': 60,
          'codec': 'hevc',
          'aead': true,
          'trusted': true,
          'inputEnabled': false,
        },
      ],
      'logs': <Object?>[
        <String, Object?>{
          'timestamp': '2026-12-18T14:22:33Z',
          'level': 'ERROR',
          'message': 'Fallback engaged',
        },
      ],
    });

    expect(state.pinIssuedAt, isNull);
    expect(state.native, isNotNull);
    expect(state.native!.available, isFalse);
    expect(state.native!.lastError, 'ainet_native.dll not found');
    expect(state.stream!.codec, 'hevc');
    expect(state.stream!.monitors, hasLength(2));
    expect(state.stream!.monitors[1].resolutionLabel, '2560x1440');
    expect(state.stream!.activeMonitorIndex, 1);
    expect(state.stream!.cursorEnabled, isFalse);
    expect(state.stream!.bitrateMbpsLabel, '15.2 Mbps');
    expect(state.pendingApprovals, hasLength(1));
    expect(state.pendingApprovals!.single.approvalId, 'apr-folded-1');
    expect(state.connectedClients.single.name, 'Galaxy Tab S9');
    expect(state.connectedClients.single.aead, isTrue);
    expect(state.connectedClients.single.trusted, isTrue);
    expect(state.connectedClients.single.inputEnabled, isFalse);
    expect(state.logs.single.time, '2026-12-18T14:22:33Z');

    // Explicit null pinIssuedAt stays null
    final nullPin = DaemonState.fromJson(<String, Object?>{'pinIssuedAt': null});
    expect(nullPin.pinIssuedAt, isNull);

    // Top-level POST /api/update/check shape
    final upd = UpdateStatus.fromJson(<String, Object?>{
      'agentVersion': '0.140.0',
      'latestVersion': '0.141.0',
      'updateAvailable': true,
      'sha256': 'abc123def456',
      'changelog': 'Real changelog notes',
      'releaseNotes': 'Fallback notes',
      'ed25519Status': 'missing',
    });
    expect(upd.agentVersion, '0.140.0');
    expect(upd.latestTag, '0.141.0');
    expect(upd.updateAvailable, isTrue);
    expect(upd.sha256, 'abc123def456');
    expect(upd.changelog, 'Real changelog notes');
    expect(upd.verification.isMissing, isTrue);

    // String aead values ('ChaCha20-Poly1305' / 'none') & encrypted fallback
    final cAeadStr = ConnectedClient.fromJson(<String, Object?>{
      'sessionId': 's-1',
      'device': 'Phone A',
      'aead': 'ChaCha20-Poly1305',
      'encrypted': true,
    });
    expect(cAeadStr.aead, isTrue);

    final cAeadNone = ConnectedClient.fromJson(<String, Object?>{
      'sessionId': 's-2',
      'device': 'Phone B',
      'aead': 'none',
      'encrypted': false,
    });
    expect(cAeadNone.aead, isFalse);

    // Nested latestRelease.remoteCheckError
    final updNestedErr = UpdateStatus.fromJson(<String, Object?>{
      'agentVersion': '0.140.0',
      'latestRelease': <String, Object?>{
        'tag': 'v0.141.0',
        'remoteCheckError': 'GitHub rate limit exceeded',
      },
    });
    expect(updNestedErr.remoteCheckError, 'GitHub rate limit exceeded');
  });

  test('activePairUri preserves TLS &fp= fingerprint across PIN rotation', () async {
    final api = FakeDaemonApi(
      initialSetup: const SetupInfo(
        hostname: 'WORKSTATION-01',
        localIp: '192.168.1.23',
        daemonPort: 8765,
        pairingPin: '482915',
        daemonOnline: true,
        ainetPairUri:
            'ainet://pair?proto=wss&host=192.168.1.23&port=8765&pin=482915&fp=AB:CD:EF:01:23:45',
      ),
      nextRotatedPin: '998877',
    );
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    // Rotate PIN; FakeDaemonApi rebuilds setup without fp, so daemon.tlsFingerprint must still be preserved.
    await controller.rotatePin();
    expect(controller.activePairUri, contains('pin=998877'));
    expect(controller.activePairUri, contains('fp=AB:CD:EF:01:23:45'));
  });

  test('pollTick uses folded pendingApprovals (1 req/tick) without calling /api/hitl/pending',
      () async {
    var hitlCalls = 0;
    final api = _TrackingFakeApi(
      initialDaemon: const DaemonState(
        hostname: 'FOLDED-HOST',
        isRunning: true,
        pendingApprovals: <PendingApproval>[
          PendingApproval(
            approvalId: 'apr-1',
            command: 'whoami',
            reason: 'test',
            createdAt: 1700000000,
            expiresAt: 1700000200,
          ),
        ],
      ),
      hitlCallCounter: () => hitlCalls++,
    );
    final controller = HostController(
      api: api,
      clock: () => DateTime.fromMillisecondsSinceEpoch(1700000100 * 1000),
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.pollTick(includeSetup: true);
    await controller.pollTick();
    expect(hitlCalls, 0);
    expect(controller.pendingApprovals, hasLength(1));
  });

  test('reconnectEndpoint aborts stale in-flight poll race cleanly', () async {
    final gate = Completer<void>();
    final slowOldApi = _TrackingFakeApi(
      baseUri: Uri.parse('http://127.0.0.1:3001'),
      initialDaemon: const DaemonState(hostname: 'OLD-STALE', isRunning: true),
      stateGate: gate,
    );
    final fastNewApi = FakeDaemonApi(
      baseUri: Uri.parse('http://127.0.0.1:3002'),
      initialDaemon: const DaemonState(hostname: 'NEW-LIVE', isRunning: true),
    );
    final controller = HostController(
      api: slowOldApi,
      apiFactory: (_) => fastNewApi,
      autoStart: false,
    );
    addTearDown(controller.dispose);

    // Start slow poll against old endpoint.
    final oldPoll = controller.pollTick();
    // Reconnect before old poll finishes.
    await controller.reconnectEndpoint(Uri.parse('http://127.0.0.1:3002'));
    expect(controller.daemon.hostname, 'NEW-LIVE');
    expect(controller.connected, isTrue);

    // Now release the stale poll; it MUST NOT overwrite NEW-LIVE!
    gate.complete();
    await oldPoll;
    expect(controller.daemon.hostname, 'NEW-LIVE');
  });

  test('DesktopRimPainter.shouldRepaint detects color changes of equal length',
      () {
    const p1 = DesktopRimPainter(
      radius: 16,
      colors: <Color>[Color(0xFF22D3EE), Color(0xFF818CF8), Color(0xFFFF0055)],
      strokeWidth: 1.0,
    );
    const pSame = DesktopRimPainter(
      radius: 16,
      colors: <Color>[Color(0xFF22D3EE), Color(0xFF818CF8), Color(0xFFFF0055)],
      strokeWidth: 1.0,
    );
    const pDifferent = DesktopRimPainter(
      radius: 16,
      colors: <Color>[Color(0xFFA3FF12), Color(0xFFC084FC), Color(0xFF22D3EE)],
      strokeWidth: 1.0,
    );
    expect(p1.shouldRepaint(pSame), isFalse);
    expect(p1.shouldRepaint(pDifferent), isTrue);
  });

  test('duplicate action messages increment monotonic toastSequence', () async {
    final api = FakeDaemonApi();
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await controller.clearLogs();
    final seq1 = controller.toastSequence;
    expect(controller.actionMessage, 'Daemon log cleared.');

    await controller.clearLogs();
    final seq2 = controller.toastSequence;
    expect(controller.actionMessage, 'Daemon log cleared.');
    expect(seq2, greaterThan(seq1));
  });

  test('HITL 404 returns false and reports error toast instead of success',
      () async {
    final api = FakeDaemonApi();
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    final ok = await controller.resolveApproval('missing-id', approved: true);
    expect(ok, isFalse);
    expect(controller.actionIsError, isTrue);
    expect(controller.actionMessage, contains('expired or resolved'));
  });

  test('HostPreferencesStore persists and restores UI preferences', () async {
    final tmpDir = await Directory.systemTemp.createTemp('ainet_prefs_test_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final store = HostPreferencesStore(
      file: File('${tmpDir.path}${Platform.pathSeparator}prefs.json'),
    );
    await store.save(
      DesktopUiPreferences(
        themeMode: AppThemeMode.amoled,
        accentPreset: CyberAccentPreset.acid,
        rimStyle: DesktopRimStyle.accent,
        cornerStyle: DesktopCornerStyle.sharp,
        backdropMode: DesktopBackdropMode.aurora,
        pollIntervalSeconds: 5,
        controlBaseUri: Uri.parse('http://192.168.1.50:3005'),
      ),
    );
    final loaded = await store.load();
    expect(loaded.themeMode, AppThemeMode.amoled);
    expect(loaded.accentPreset, CyberAccentPreset.acid);
    expect(loaded.rimStyle, DesktopRimStyle.accent);
    expect(loaded.cornerStyle, DesktopCornerStyle.sharp);
    expect(loaded.backdropMode, DesktopBackdropMode.aurora);
    expect(loaded.pollIntervalSeconds, 5);
    expect(loaded.controlBaseUri, Uri.parse('http://192.168.1.50:3005'));
  });

  test('DesktopLaunchOptions parses --api-url and --control-token forms', () {
    final eq = DesktopLaunchOptions.parse(const <String>[
      '--api-url=http://192.168.1.10:3000',
      '--control-token=secret-123',
    ]);
    expect(eq.apiUri, Uri.parse('http://192.168.1.10:3000'));
    expect(eq.controlToken, 'secret-123');

    final sp = DesktopLaunchOptions.parse(const <String>[
      '--api-url',
      'https://host.local:3443',
      '--control-token',
      'tok-xyz',
    ]);
    expect(sp.apiUri, Uri.parse('https://host.local:3443'));
    expect(sp.controlToken, 'tok-xyz');
  });

  test('HttpDaemonApi surfaces clear 401 and 429 exceptions', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      var statusToReturn = 401;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response.statusCode = statusToReturn;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(<String, Object?>{}));
        await req.response.close();
      });
      final api = HttpDaemonApi(
        baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
      );
      try {
        await expectLater(
          api.getDaemonState(),
          throwsA(
            isA<DaemonApiException>()
                .having((e) => e.statusCode, 'statusCode', 401)
                .having((e) => e.message, 'message', contains('401')),
          ),
        );

        statusToReturn = 429;
        await expectLater(
          api.getDaemonState(),
          throwsA(
            isA<DaemonApiException>()
                .having((e) => e.statusCode, 'statusCode', 429)
                .having((e) => e.message, 'message', contains('429')),
          ),
        );
      } finally {
        api.dispose();
        await server.close(force: true);
      }
    }, _PassthroughHttpOverrides());
  });

  testWidgets('StreamCenterScreen renders health banner, monitors, controls & dispatches actions',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final api = FakeDaemonApi();
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pump();

    // Switch via Ctrl+2
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(find.byKey(const Key('stream_native_banner')), findsOneWidget);
    expect(find.text('DXGI HW'), findsWidgets);
    expect(find.text('NVENC H.264'), findsOneWidget);
    expect(find.text('1920x1080'), findsOneWidget);
    expect(find.text('12.4 Mbps'), findsOneWidget);
    expect(find.byKey(const Key('monitor_card_0')), findsOneWidget);
    expect(find.byKey(const Key('monitor_card_1')), findsOneWidget);

    await tester.tap(find.byKey(const Key('monitor_card_1')));
    await tester.pump();
    expect(api.actions.last.action, 'select_monitor');
    expect(api.actions.last.payload['monitor'], 1);

    await tester.tap(find.byKey(const Key('stream_probe_encoders_btn')));
    await tester.pump();
    expect(api.actions.last.action, 'probe_encoders');

    await tester.tap(find.byKey(const Key('stream_restart_capture_btn')));
    await tester.pump();
    expect(api.actions.last.action, 'restart_capture');

    await tester.tap(find.byKey(const Key('stream_troubleshooter_btn')));
    await tester.pump();
    expect(api.actions.last.action, 'run_diagnostics');

    await tester.ensureVisible(find.byKey(const Key('stream_force_keyframe_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('stream_force_keyframe_btn')));
    await tester.pump();
    expect(api.actions.last.action, 'force_keyframe');
  });

  testWidgets('Offline recovery hero renders Start Local Daemon & disables online-only controls',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    var launchAttempted = false;
    final controller = HostController(
      api: _OfflineFakeApi(),
      daemonLauncher: () async {
        launchAttempted = true;
        return null;
      },
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.pollTick();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pump();

    expect(find.byKey(const Key('offline_recovery_hero')), findsOneWidget);
    final pauseBtn = tester.widget<OutlinedButton>(
      find.byKey(const Key('telemetry_pause_button')),
    );
    expect(pauseBtn.onPressed, isNull);

    await tester.tap(find.byKey(const Key('start_local_daemon_button')));
    await tester.pump();
    expect(launchAttempted, isTrue);
  });

  testWidgets('Missing Ed25519 signature blocks Apply Update button',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final api = FakeDaemonApi(
      initialUpdateStatus: const UpdateStatus(
        agentVersion: 'v0.140.0',
        agentReachable: true,
        latestTag: 'v0.141.0',
        componentStatus: 'available',
        verification: UpdateVerification(ed25519Status: 'missing'),
      ),
    );
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pump();

    await tester.tap(find.byKey(const Key('nav_updates')));
    await tester.pump();

    expect(find.text('SIGNATURE MISSING'), findsOneWidget);
    final applyBtn = tester.widget<FilledButton>(
      find.byKey(const Key('update_apply_button')),
    );
    expect(applyBtn.onPressed, isNull);
  });

  testWidgets('Narrow viewport renders Pairing, Security, Settings & Telemetry without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(760, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final api = FakeDaemonApi(
      initialPendingApprovals: const <PendingApproval>[
        PendingApproval(
          approvalId: 'apr-narrow',
          command: 'powershell -Command Get-Process',
          reason: 'Narrow layout test',
          createdAt: 1700000000,
          expiresAt: 1700000000, // already expired so dialog won't block
        ),
      ],
    );
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    for (final key in const <String>[
      'nav_stream',
      'nav_pairing',
      'nav_security',
      'nav_updates',
      'nav_settings',
    ]) {
      await tester.tap(find.byKey(Key(key)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Overflow on $key');
    }
  });
}
