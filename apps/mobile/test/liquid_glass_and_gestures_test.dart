import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';

import 'package:ai_netcontroller/services/app_preferences.dart';
import 'package:ai_netcontroller/theme/fluid_theme.dart';
import 'package:ai_netcontroller/ui/samsung_pill_nav_bar.dart';
import 'package:ai_netcontroller/ui/viewport/viewport_controller_dock.dart';
import 'package:ai_netcontroller/ui/widgets/ambient_backdrop_canvas.dart';
import 'package:ai_netcontroller/ui/widgets/quick_style_studio_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Cyber-Glass Studio Tokens, Codecs & Persistence', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('ai_net_studio_test_');
      Hive.init(tempDir.path);
    });

    tearDown(() {
      unawaitedClose();
      try {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('provides 8 Atmosphere presets, OLED pitch-black canvas, and AINET1 round-trip', () async {
      final box = await Hive.openBox(kAppPrefsBoxName);
      final notifier = AppPreferencesNotifier(boxOverride: box);

      expect(kAtmosphereThemes.length, equals(8));
      expect(CyberAccentPreset.values.length, equals(10));
      expect(notifier.state.themeMode, equals(AppThemeMode.dark));
      expect(notifier.state.ambientMode, equals(AmbientBackdropMode.caustics));

      await notifier.applyAtmosphereTheme('obsidian_chrome');
      expect(notifier.state.themeMode, equals(AppThemeMode.amoled));
      expect(notifier.state.accent, equals(CyberAccentPreset.chrome));
      expect(notifier.state.glassIntensity, equals(GlassIntensity.mercury));
      expect(notifier.state.ambientMode, equals(AmbientBackdropMode.starfield));

      final amoledPalette = CyberPalette.fromPreset(
        notifier.state.accent,
        glass: notifier.state.glassIntensity,
        themeMode: notifier.state.themeMode,
      );
      expect(amoledPalette.background, equals(const Color(0xFF000000)));
      expect(amoledPalette.isAmoled, isTrue);

      final code = notifier.exportThemeCode();
      expect(code.startsWith('AINET1:'), isTrue);

      await notifier.randomizeAppearance();
      final ok = await notifier.importThemeCode(code);
      expect(ok, isTrue);
      expect(notifier.state.themeMode, equals(AppThemeMode.amoled));
      expect(notifier.state.ambientMode, equals(AmbientBackdropMode.starfield));

      final invalidOk = await notifier.importThemeCode('INVALID_CODE_XYZ');
      expect(invalidOk, isFalse);

      await box.close();
    });
  });

  group('Ambient Backdrop Engines, Drag Dock & HUD Sheet', () {
    testWidgets('AmbientBackdropCanvas renders all 8 modes without ticker hangs', (tester) async {
      final palette = CyberPalette.fromPreset(
        CyberAccentPreset.ultraviolet,
        themeMode: AppThemeMode.amoled,
      );

      for (final mode in AmbientBackdropMode.values) {
        await tester.pumpWidget(
          MaterialApp(
            theme: CyberTheme.fromPalette(palette),
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 700,
                child: AmbientBackdropCanvas(
                  palette: palette,
                  mode: mode,
                  speed: BackdropSpeed.energetic,
                  intensity: BackdropIntensity.bold,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('QuickStyleStudioSheet updates polarity, atmospheres, and Surprise', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: CyberTheme.fromPalette(CyberPalette.defaultPalette),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: FilledButton(
                    onPressed: () => QuickStyleStudioSheet.show(ctx),
                    child: const Text('Open Studio'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open Studio'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('quick-studio-surprise-btn')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('quick-studio-polarity-amoled')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('quick-studio-atmo-acid_overdrive')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('quick-studio-surprise-btn')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('SamsungPillNavBar horizontal drag scrubs tabs & ViewportControllerDock opens controls sheet', (tester) async {
      int activeTab = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: CyberTheme.fromPalette(CyberPalette.defaultPalette),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setLocal) {
                return Column(
                  children: [
                    ViewportControllerDock(
                      isTouchMode: true,
                      isDragMode: false,
                      isTrackpadMode: false,
                      showKeyboardBar: false,
                      videoFit: BoxFit.contain,
                      qualityShortLabel: 'AUTO',
                      targetFps: 60,
                      monitorsCount: 2,
                      activeMonitorIdx: 1,
                      onSelectTouch: () {},
                      onToggleDrag: () {},
                      onSelectTrackpad: () {},
                      onToggleKeyboardBar: () {},
                      onToggleFitMode: () {},
                      onCycleQualityPreset: () {},
                      onCycleTargetFps: () {},
                      onShowMonitorSwitcher: () {},
                      onLeftClick: () {},
                      onRightClick: () {},
                      onWinKey: () {},
                      onAltTab: () {},
                      onWinTab: () {},
                      onWinD: () {},
                      onEscKey: () {},
                      onShowClipboard: () {},
                      onShowAudio: () {},
                      onOpenDiagnostics: () {},
                    ),
                    const Spacer(),
                    SamsungPillNavBar(
                      selectedIndex: activeTab,
                      onTabSelected: (idx) => setLocal(() => activeTab = idx),
                      items: const [
                        PillNavItem(
                          icon: Icons.devices_outlined,
                          activeIcon: Icons.devices_rounded,
                          label: 'Fleet',
                        ),
                        PillNavItem(
                          icon: Icons.terminal_outlined,
                          activeIcon: Icons.terminal_rounded,
                          label: 'Terminal',
                        ),
                        PillNavItem(
                          icon: Icons.auto_awesome_outlined,
                          activeIcon: Icons.auto_awesome_rounded,
                          label: 'AI',
                        ),
                        PillNavItem(
                          icon: Icons.tune_outlined,
                          activeIcon: Icons.tune_rounded,
                          label: 'Settings',
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Drag horizontally across SamsungPillNavBar drag zone
      final dragZone = find.byKey(const ValueKey('samsung-pill-drag-zone'));
      await tester.drag(dragZone, const Offset(220, 0));
      await tester.pumpAndSettle();
      expect(activeTab, greaterThan(0));

      // Tap Controls button on ViewportControllerDock to open popover sheet
      await tester.tap(find.byKey(const ValueKey('viewport-controls-more-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('viewport-controls-popover-sheet')),
        findsOneWidget,
      );
      expect(find.text('WIN+TAB'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

void unawaitedClose() {
  try {
    Hive.close();
  } catch (_) {}
}
