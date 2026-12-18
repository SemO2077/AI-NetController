import 'package:ainet_host_ui/app.dart';
import 'package:ainet_host_ui/controller/host_controller.dart';
import 'package:ainet_host_ui/models/models.dart';
import 'package:ainet_host_ui/theme/cyber_glass_theme.dart';
import 'package:ainet_host_ui/widgets/qr_code_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_daemon_api.dart';

Future<void> _setDesktopViewport(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  testWidgets('Telemetry screen renders live FPS, clients, CPU, RAM gauges & controls',
      (tester) async {
    await _setDesktopViewport(tester);
    var nowSec = 1700000100;
    DateTime clock() => DateTime.fromMillisecondsSinceEpoch(nowSec * 1000);

    final api = FakeDaemonApi(clock: clock);
    final controller = HostController(
      api: api,
      clock: clock,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller, clock: clock));
    await tester.pump();

    expect(find.text('WORKSTATION-01'), findsOneWidget);
    expect(find.byKey(const Key('gauge_fps')), findsOneWidget);
    expect(find.byKey(const Key('gauge_clients')), findsOneWidget);
    expect(find.byKey(const Key('gauge_cpu')), findsOneWidget);
    expect(find.byKey(const Key('gauge_ram')), findsOneWidget);

    expect(find.text('58'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.text('34'), findsOneWidget);
    expect(find.text('52'), findsOneWidget);
    expect(find.text('16.6 / 32.0 GB'), findsOneWidget);
    expect(find.text('Pixel 9 Pro'), findsOneWidget);

    await tester.tap(find.byKey(const Key('telemetry_pause_button')));
    await tester.pump();
    expect(api.actions.last.action, 'toggle_pause');
    expect(find.text('PAUSED'), findsOneWidget);

    await tester.tap(find.byKey(const Key('telemetry_panic_button')));
    await tester.pumpAndSettle();
    expect(find.text('Confirm Panic Disconnect'), findsOneWidget);
    await tester.tap(find.byKey(const Key('panic_confirm_button')));
    await tester.pumpAndSettle();
    expect(api.actions.last.action, 'panic_disconnect');
  });

  testWidgets('QR Pairing screen displays ISO/IEC 18004 QR, PIN TTL countdown & rotation',
      (tester) async {
    await _setDesktopViewport(tester);
    var nowSec = 1700000100; // 100s after pinIssuedAt (1700000000), TTL 900s -> 800s (13:20)
    DateTime clock() => DateTime.fromMillisecondsSinceEpoch(nowSec * 1000);

    final api = FakeDaemonApi(clock: clock, nextRotatedPin: '774411');
    final controller = HostController(
      api: api,
      clock: clock,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller, clock: clock));
    await tester.pump();

    await tester.tap(find.byKey(const Key('nav_pairing')));
    await tester.pump();

    expect(find.byType(QrCodeView), findsOneWidget);
    expect(find.text('482 915'), findsOneWidget);
    expect(find.text('PIN expires in 13:20'), findsOneWidget);

    // Advance clock and confirm countdown updates.
    nowSec += 20;
    await controller.pollTick();
    await tester.pump();
    expect(find.text('PIN expires in 13:00'), findsOneWidget);

    // Rotate PIN and confirm new PIN + reset TTL to 15:00.
    await tester.tap(find.byKey(const Key('rotate_pin_button')));
    await tester.pump();
    expect(api.actions.last.action, 'rotate_pin');
    expect(find.text('774 411'), findsOneWidget);
    expect(find.text('PIN expires in 15:00'), findsOneWidget);
    expect(
      find.textContaining('pin=774411'),
      findsOneWidget,
    );
  });

  testWidgets('HITL confirmation dialog pops up on pending approval and resolves Approve / Deny',
      (tester) async {
    await _setDesktopViewport(tester);
    const nowSec = 1700000100;
    DateTime clock() => DateTime.fromMillisecondsSinceEpoch(nowSec * 1000);

    final api = FakeDaemonApi(
      clock: clock,
      initialPendingApprovals: const <PendingApproval>[
        PendingApproval(
          approvalId: 'apr-001',
          command: 'reg add HKCU\\Software\\Test',
          reason: 'Registry modification requires explicit confirmation.',
          createdAt: nowSec - 4,
          expiresAt: nowSec + 25,
        ),
        PendingApproval(
          approvalId: 'apr-002',
          command: 'shutdown /r /t 0',
          reason: 'System reboot gated by AST firewall.',
          createdAt: nowSec - 2,
          expiresAt: nowSec + 27,
        ),
      ],
    );
    final controller = HostController(
      api: api,
      clock: clock,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller, clock: clock));
    // Two pumps: post-frame callback opens dialog, dialog animates in.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('HITL Command Approval Required'), findsOneWidget);
    expect(find.text('reg add HKCU\\Software\\Test'), findsOneWidget);
    expect(find.text('25s'), findsOneWidget);

    // Approve first command.
    await tester.tap(find.byKey(const Key('hitl_approve_button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 250));

    expect(api.hitlDecisions.first.approvalId, 'apr-001');
    expect(api.hitlDecisions.first.approved, isTrue);

    // Second approval modal opens automatically.
    expect(find.text('shutdown /r /t 0'), findsOneWidget);
    await tester.tap(find.byKey(const Key('hitl_deny_button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(api.hitlDecisions.last.approvalId, 'apr-002');
    expect(api.hitlDecisions.last.approved, isFalse);
  });

  testWidgets('Security screen switches security profiles and dispatches shield toggles',
      (tester) async {
    await _setDesktopViewport(tester);
    final api = FakeDaemonApi();
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pump();

    await tester.tap(find.byKey(const Key('nav_security')));
    await tester.pump();

    await tester.tap(find.byKey(const Key('profile_zero_trust')));
    await tester.pump();
    expect(api.actions.last.action, 'apply_security_profile');
    expect(api.actions.last.payload['profile'], 'zero_trust');
    expect(controller.daemon.securityProfile, SecurityProfile.zeroTrust);
    expect(controller.daemon.clipboardSyncAllowed, isFalse);

    await tester.tap(find.byKey(const Key('toggle_view_only')));
    await tester.pump();
    expect(api.actions.last.action, 'toggle_view_only');
    expect(controller.daemon.viewOnlyMode, isTrue);

    await tester.tap(find.byKey(const Key('toggle_auto_lock')));
    await tester.pump();
    expect(api.actions.last.action, 'toggle_auto_lock');
    expect(controller.daemon.autoLockOnDisconnect, isTrue);
  });

  testWidgets('Update manager displays verify status, apply progress, and rollback banner',
      (tester) async {
    await _setDesktopViewport(tester);
    final api = FakeDaemonApi();
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pump();

    await tester.tap(find.byKey(const Key('nav_updates')));
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const Key('update_current_version')),
        matching: find.text('v0.130.0'),
      ),
      findsOneWidget,
    );
    expect(find.text('v0.131.0'), findsOneWidget);
    expect(find.text('ED25519 VERIFIED'), findsOneWidget);

    await tester.tap(find.byKey(const Key('update_check_button')));
    await tester.pump();
    expect(api.updateCheckCount, 1);

    await tester.tap(find.byKey(const Key('update_apply_button')));
    await tester.pumpAndSettle();
    expect(find.text('Confirm Host Agent Update'), findsOneWidget);
    expect(find.textContaining('exit code 42'), findsOneWidget);
    await tester.tap(find.byKey(const Key('update_confirm_apply')));
    await tester.pump();
    expect(api.updateExecuteCount, 1);
    expect(find.byKey(const Key('update_progress_panel')), findsOneWidget);
    expect(find.textContaining('STAGE: DOWNLOADING 45%'), findsOneWidget);

    // Simulate rollback state reported on next daemon poll.
    api.daemon = DaemonState(
      hostname: api.daemon.hostname,
      isRunning: true,
      updateState: const AgentUpdateState(
        state: 'ROLLED_BACK',
        currentVersion: 'v0.130.0',
        pendingVersion: 'v0.131.0',
        previousVersion: 'v0.130.0',
        bootAttempts: 3,
        rolledBack: true,
      ),
    );
    await controller.pollTick();
    await tester.pump();

    expect(find.byKey(const Key('update_rollback_banner')), findsOneWidget);
    expect(find.text('Automatic Rollback Completed'), findsOneWidget);
    expect(find.textContaining('Failed boot attempts: 3'), findsOneWidget);
  });

  testWidgets('Tray-free settings screen updates endpoint, FPS, toggles, and theme polarity',
      (tester) async {
    await _setDesktopViewport(tester);
    final api = FakeDaemonApi();
    Uri? reconnectedTo;
    final controller = HostController(
      api: api,
      apiFactory: (uri) {
        reconnectedTo = uri;
        return FakeDaemonApi(baseUri: uri);
      },
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pump();

    await tester.tap(find.byKey(const Key('nav_settings')));
    await tester.pump();

    // Verify tray-free minimal design (no "Close to Tray" clutter).
    expect(find.textContaining('Close to Tray'), findsNothing);

    // Change target FPS to 120.
    await tester.tap(find.text('120'));
    await tester.pump();
    expect(api.actions.last.action, 'set_target_fps');
    expect(api.actions.last.payload['fps'], 120);

    // Toggle mDNS and autostart.
    await tester.ensureVisible(find.byKey(const Key('settings_mdns_toggle')));
    await tester.tap(find.byKey(const Key('settings_mdns_toggle')));
    await tester.pump();
    expect(api.actions.last.action, 'toggle_mdns');

    // Switch theme polarity to Daylight & Iridescent Violet accent.
    await tester.ensureVisible(find.byKey(const Key('settings_theme_mode')));
    await tester.tap(find.text('Daylight'));
    await tester.pump();
    expect(controller.themeMode, AppThemeMode.daylight);

    await tester.ensureVisible(find.byKey(const Key('accent_violet')));
    await tester.tap(find.byKey(const Key('accent_violet')));
    await tester.pump();
    expect(controller.accentPreset, CyberAccentPreset.violet);

    // Reconnect control API endpoint.
    await tester.ensureVisible(find.byKey(const Key('settings_endpoint_field')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('settings_endpoint_field')),
      'http://127.0.0.1:3030',
    );
    await tester.ensureVisible(
      find.byKey(const Key('settings_reconnect_button')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings_reconnect_button')));
    await tester.pump();
    expect(reconnectedTo, Uri.parse('http://127.0.0.1:3030'));
  });

  testWidgets('Invalid Ed25519 signature displays warning badge and blocks Apply',
      (tester) async {
    await _setDesktopViewport(tester);
    final api = FakeDaemonApi(
      initialUpdateStatus: const UpdateStatus(
        agentVersion: 'v0.130.0',
        agentReachable: true,
        latestTag: 'v0.131.0',
        componentStatus: 'available',
        verification: UpdateVerification(
          ed25519Status: 'invalid',
          reason: 'Signature mismatch',
        ),
      ),
    );
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pump();

    await tester.tap(find.byKey(const Key('nav_updates')));
    await tester.pump();

    expect(find.text('SIGNATURE INVALID'), findsOneWidget);
    final applyBtn = tester.widget<FilledButton>(
      find.byKey(const Key('update_apply_button')),
    );
    expect(applyBtn.onPressed, isNull);
  });

  testWidgets('Auto-started polling & PIN countdown timers clean up cleanly on dispose',
      (tester) async {
    await _setDesktopViewport(tester);
    var nowSec = 1700000100;
    DateTime clock() => DateTime.fromMillisecondsSinceEpoch(nowSec * 1000);

    final api = FakeDaemonApi(clock: clock);
    final controller = HostController(
      api: api,
      clock: clock,
      pollInterval: const Duration(seconds: 2),
      autoStart: true,
    );

    await tester.pumpWidget(HostControlApp(controller: controller, clock: clock));
    await tester.pump();

    await tester.tap(find.byKey(const Key('nav_pairing')));
    await tester.pump();
    expect(find.text('PIN expires in 13:20'), findsOneWidget);

    nowSec += 1;
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('PIN expires in 13:19'), findsOneWidget);

    controller.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    expect(api.disposed, isTrue);
  });

  testWidgets('Desktop Cyber-Glass OLED polarity, Atmospheres, Rim/Corner/Backdrop, TopBar switcher & Ctrl shortcuts work cleanly',
      (tester) async {
    await _setDesktopViewport(tester);
    final api = FakeDaemonApi();
    final controller = HostController(api: api, autoStart: false);
    addTearDown(controller.dispose);
    await controller.refreshAll();

    await tester.pumpWidget(HostControlApp(controller: controller));
    await tester.pumpAndSettle();

    // TopBar polarity cycler: dark -> amoled -> daylight -> dark
    expect(controller.themeMode, AppThemeMode.dark);
    await tester.tap(find.byKey(const Key('topbar_theme_cycle')));
    await tester.pumpAndSettle();
    expect(controller.themeMode, AppThemeMode.amoled);
    expect(controller.palette.background, const Color(0xFF000000));
    await tester.tap(find.byKey(const Key('topbar_theme_cycle')));
    await tester.pumpAndSettle();
    expect(controller.themeMode, AppThemeMode.daylight);

    // Keyboard shortcut Ctrl+6 switches to Settings screen (Ctrl+2 is Stream & Displays)
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit6);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings_theme_mode')), findsOneWidget);

    // Apply Acid Overdrive atmosphere preset
    final acidChip = find.byKey(const Key('desktop_atmo_acid_overdrive'));
    await tester.ensureVisible(acidChip);
    await tester.pumpAndSettle();
    await tester.tap(acidChip);
    await tester.pumpAndSettle();
    expect(controller.themeMode, AppThemeMode.amoled);
    expect(controller.accentPreset, CyberAccentPreset.acid);
    expect(controller.backdropMode, DesktopBackdropMode.cyber);
    expect(controller.cornerStyle, DesktopCornerStyle.sharp);

    // Switch rim, corner, backdrop individually
    final rimChip = find.byKey(const Key('desktop_rim_chromatic'));
    await tester.ensureVisible(rimChip);
    await tester.tap(rimChip);
    await tester.pumpAndSettle();
    expect(controller.rimStyle, DesktopRimStyle.chromatic);

    final pillChip = find.byKey(const Key('desktop_corner_pill'));
    await tester.ensureVisible(pillChip);
    await tester.tap(pillChip);
    await tester.pumpAndSettle();
    expect(controller.cornerStyle, DesktopCornerStyle.pill);

    final wavesChip = find.byKey(const Key('desktop_backdrop_waves'));
    await tester.ensureVisible(wavesChip);
    await tester.tap(wavesChip);
    await tester.pumpAndSettle();
    expect(controller.backdropMode, DesktopBackdropMode.waves);
    expect(tester.takeException(), isNull);
  });
}
