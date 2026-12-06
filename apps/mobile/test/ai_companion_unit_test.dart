import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_netcontroller/protocol/binary_protocol.dart';
import 'package:ai_netcontroller/security/secure_secret_store.dart';
import 'package:ai_netcontroller/services/ai_companion_controller.dart';
import 'package:ai_netcontroller/services/ai_companion_models.dart';
import 'package:ai_netcontroller/theme/fluid_theme.dart';
import 'package:ai_netcontroller/ui/ai_companion_tab.dart';
import 'package:ai_netcontroller/ui/onboarding_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';

void main() {
  group('AI Companion Protocol, Memory & Keystore Vault', () {
    test('BinaryOpcode.aiControl uses canonical 0x0F and round-trips frames', () {
      expect(BinaryOpcode.aiControl, equals(0x0F));
      final payload = utf8.encode(
        jsonEncode({'action': 'discover_apps', 'category': 'browser'}),
      );
      final packed = packPacket(
        BinaryOpcode.aiControl,
        payload,
        seq: 77,
      );
      final unpacked = parsePacket(packed);
      expect(unpacked, isNotNull);
      expect(unpacked!.opcode, equals(0x0F));
      expect(unpacked.seq, equals(77));
      final decoded = jsonDecode(utf8.decode(unpacked.payload)) as Map;
      expect(decoded['action'], equals('discover_apps'));
      expect(decoded['category'], equals('browser'));
    });

    test('SecureSecretStore saves, masks, and deletes AI provider API keys', () async {
      final tempDir = Directory.systemTemp.createTempSync('ai_keystore_test_');
      try {
        Hive.init(tempDir.path);
        final store = SecureSecretStore(
          keyProvider: () async => Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
        );
        await store.init();

        expect(store.hasAiApiKey('openai'), isFalse);
        await store.saveAiApiKey('openai', 'sk-test-1234567890abcdef');
        expect(store.hasAiApiKey('openai'), isTrue);
        expect(store.getAiApiKey('openai'), equals('sk-test-1234567890abcdef'));
        expect(store.getAiApiKeyHint('openai'), equals('sk-t••••cdef'));

        await store.deleteAiApiKey('openai');
        expect(store.hasAiApiKey('openai'), isFalse);
        expect(store.getAiApiKey('openai'), isNull);

        await Hive.close();
      } finally {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('HostAiMemory serializes & restores per-PC browser defaults and facts', () {
      const mem = HostAiMemory(
        defaults: {
          'browser': AppCandidate(
            id: 'zen',
            name: 'Zen Browser',
            category: 'browser',
            executable: r'C:\Program Files\Zen Browser\zen.exe',
            source: 'registry',
          ),
        },
        facts: ['Primary workstation in studio', 'Uses Windows 11'],
        session: ['Opened docs earlier'],
        updatedAtMs: 1700000000000,
      );

      final roundTripped = HostAiMemory.fromJson(mem.toMap());
      expect(roundTripped.defaults['browser']?.id, equals('zen'));
      expect(roundTripped.defaults['browser']?.name, equals('Zen Browser'));
      expect(roundTripped.facts, contains('Primary workstation in studio'));
      expect(roundTripped.session, contains('Opened docs earlier'));
      expect(roundTripped.updatedAtMs, equals(1700000000000));
    });
  });

  group('AiCompanionController Multi-PC Targeting, Groups, Memory & Catalog', () {
    const sampleHosts = <AiTargetHost>[
      AiTargetHost(
        id: 'pc-studio',
        name: 'Studio-PC',
        ip: '192.168.1.10',
        mac: 'AA:BB:CC:DD:EE:01',
        isOnline: true,
        cpuUsage: 22,
        ramUsage: 48,
        osName: 'Windows 11',
      ),
      AiTargetHost(
        id: 'pc-laptop',
        name: 'Work-Laptop',
        ip: '192.168.1.11',
        mac: 'AA:BB:CC:DD:EE:02',
        isOnline: true,
        cpuUsage: 14,
        ramUsage: 35,
        osName: 'Windows 11',
      ),
      AiTargetHost(
        id: 'pc-server',
        name: 'Media-Server',
        ip: '192.168.1.12',
        mac: 'AA:BB:CC:DD:EE:03',
        isOnline: false,
        osName: 'Ubuntu 24.04',
      ),
    ];

    test('includes cloud BYOK, free open-source, self-hosted & host relay providers', () {
      final ids = kDefaultAiProviders.map((p) => p.id).toSet();
      expect(ids, containsAll(<AiProviderId>[
        AiProviderId.gemini,
        AiProviderId.openai,
        AiProviderId.anthropic,
        AiProviderId.openrouter,
        AiProviderId.groq,
        AiProviderId.huggingface,
        AiProviderId.deepseek,
        AiProviderId.ollama,
        AiProviderId.lmstudio,
        AiProviderId.llamacpp,
        AiProviderId.hostRelay,
      ]));

      final freeOssModels = kBuiltInAiModels.where((m) => m.isFreeTier).toList();
      final selfHostedModels = kBuiltInAiModels.where((m) => m.isSelfHosted).toList();
      expect(freeOssModels, isNotEmpty);
      expect(selfHostedModels, isNotEmpty);
      expect(kBuiltInAiRoutines.length, greaterThanOrEqualTo(5));
    });

    test('resolves Single, Selected Subset, All PCs, Saved Group, and @mentions', () async {
      final tempDir = Directory.systemTemp.createTempSync('ai_ctrl_test_');
      try {
        Hive.init(tempDir.path);
        final ctrl = AiCompanionController();

        // Single default
        ctrl.setScope(TargetScopeMode.single);
        ctrl.setSelectedHostIds(['pc-laptop']);
        expect(
          ctrl.resolveActiveTargets(sampleHosts).map((h) => h.id),
          equals(['pc-laptop']),
        );

        // Selected subset
        ctrl.setScope(TargetScopeMode.selected);
        ctrl.setSelectedHostIds(['pc-studio', 'pc-server']);
        expect(
          ctrl.resolveActiveTargets(sampleHosts).map((h) => h.id),
          equals(['pc-studio', 'pc-server']),
        );

        // All PCs
        ctrl.setScope(TargetScopeMode.all);
        expect(ctrl.resolveActiveTargets(sampleHosts).length, equals(3));

        // Saved Group
        await ctrl.saveGroup('Office', ['pc-studio', 'pc-laptop']);
        final createdGroup = ctrl.state.groups.first;
        ctrl.setActiveGroup(createdGroup.id);
        expect(
          ctrl.resolveActiveTargets(sampleHosts).map((h) => h.id),
          equals(['pc-studio', 'pc-laptop']),
        );

        // Inline @mention override
        ctrl.setScope(TargetScopeMode.single);
        ctrl.setSelectedHostIds(['pc-studio']);
        expect(
          ctrl
              .resolveActiveTargets(sampleHosts, userMessage: 'Check @Work-Laptop CPU')
              .map((h) => h.id),
          equals(['pc-laptop']),
        );
        expect(
          ctrl
              .resolveActiveTargets(sampleHosts, userMessage: 'Mute @All right now')
              .length,
          equals(3),
        );

        // Per-PC memory update keeps PCs isolated
        await ctrl.updateHostMemoryHybrid(
          sampleHosts[0].id,
          {
            'op': 'set_default',
            'category': 'browser',
            'app': const AppCandidate(
              id: 'zen',
              name: 'Zen Browser',
              category: 'browser',
              executable: 'zen.exe',
            ).toMap(),
          },
        );
        await ctrl.updateHostMemoryHybrid(
          sampleHosts[0].id,
          {'op': 'add_fact', 'fact': 'Uses dual monitors'},
        );
        await ctrl.updateHostMemoryHybrid(
          sampleHosts[1].id,
          {
            'op': 'set_default',
            'category': 'browser',
            'app': const AppCandidate(
              id: 'firefox',
              name: 'Mozilla Firefox',
              category: 'browser',
              executable: 'firefox.exe',
            ).toMap(),
          },
        );
        expect(ctrl.getMemoryFor('pc-studio').defaults['browser']?.id, equals('zen'));
        expect(ctrl.getMemoryFor('pc-laptop').defaults['browser']?.id, equals('firefox'));
        expect(ctrl.getMemoryFor('pc-studio').facts, contains('Uses dual monitors'));
        expect(ctrl.getMemoryFor('pc-laptop').facts, isNot(contains('Uses dual monitors')));

        await Hive.close();
      } finally {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    testWidgets('AiCompanionTab renders cleanly across compact viewport without overflow', (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('ai_widget_test_');
      try {
        await tester.runAsync(() async {
          Hive.init(tempDir.path);
          if (!Hive.isBoxOpen(kAiCompanionBoxName)) {
            await Hive.openBox<dynamic>(kAiCompanionBoxName);
          }
        });
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: CyberTheme.themeData,
              home: const Scaffold(
                body: AiCompanionTab(hosts: sampleHosts),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('AI Companion'), findsOneWidget);
        expect(find.text('Single PC'), findsOneWidget);
        expect(find.text('All PCs (3)'), findsOneWidget);
        expect(find.text('Vision'), findsOneWidget);
        expect(find.text('Health'), findsOneWidget);
        expect(find.text('Clipboard'), findsOneWidget);
        expect(find.text('Open my browser'), findsOneWidget);
        expect(find.byTooltip('AI Routines'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.runAsync(() => Hive.close());
      } finally {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    testWidgets('AdaptiveOnboardingSheet navigates 5 steps cleanly on 390x844 and 280x653 @ 1.35x', (tester) async {
      for (final size in const [Size(390, 844), Size(280, 653)]) {
        bool completed = false;
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey<Size>(size),
            child: MaterialApp(
              theme: CyberTheme.themeData,
              home: MediaQuery(
                data: MediaQueryData(
                  size: size,
                  textScaler: size.width < 300
                      ? const TextScaler.linear(1.35)
                      : TextScaler.noScaling,
                ),
                child: Scaffold(
                  body: AdaptiveOnboardingSheet(
                    key: ValueKey<Size>(size),
                    hostCount: 1,
                    hasAiConfigured: false,
                    onCompleted: () => completed = true,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Quick Setup Tour (1/5)'), findsOneWidget);
        for (int step = 2; step <= 5; step++) {
          await tester.tap(find.text('Next'));
          await tester.pumpAndSettle();
          expect(find.text('Quick Setup Tour ($step/5)'), findsOneWidget);
        }

        await tester.tap(find.text('Finish'));
        await tester.pumpAndSettle();
        expect(completed, isTrue);
        expect(tester.takeException(), isNull);
      }
    });
  });
}
