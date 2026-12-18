/// Unified AI NetController Host Daemon orchestrator.
///
/// Combines:
///  - Native Win32/GPU FFI layer (`ainet_native.dll`) with graceful headless/CI fallback
///  - Schema v2 DPAPI configuration (`%LOCALAPPDATA%\AI NetController\config.json`)
///  - WS/WSS Host Agent Server (`:8765`) + UDP 8766 + mDNS `_cst-agent._tcp.local`
///  - HTTP Control API + Pre-compressed Static SPA Server (`127.0.0.1:3000`)
///  - Wake-on-LAN broadcaster + background scheduler (`ainet_core`)
///  - Atomic A/B self-updater (`--health-file`, exit code 42)
library;

import 'dart:io';

import 'package:ainet_core/ai.dart' show AiProviderClient, HostMemoryStore;
import 'package:ainet_core/wol.dart' show WolBroadcaster, WolScheduleEngine;
import 'package:path/path.dart' as p;

import 'config/daemon_config.dart';
import 'ffi/ffi_native_api.dart';
import 'http/ai_hub_service.dart';
import 'http/http_control_server.dart';
import 'native/fake_native_api.dart';
import 'native/native_api.dart';
import 'update/release_catalog_service.dart';
import 'update/self_updater.dart';
import 'ws/hitl_manager.dart';
import 'ws/remote_agent_rpc.dart';
import 'ws/ws_server.dart';

class HostDaemonOptions {
  const HostDaemonOptions({
    this.wsHost,
    this.wsPort,
    this.httpHost = '127.0.0.1',
    this.httpPort = 3000,
    this.allowLanWeb = false,
    this.webDistDir,
    this.releasesDir,
    this.repoRootDir,
    this.appDataDir,
    this.installDir,
    this.downloadDir,
    this.healthFilePath,
    this.nativeDllPath,
    this.headless = false,
    this.enableDiscovery = true,
    this.enableMdns = true,
    this.enableTray = true,
    this.enableTelemetryLoop = true,
    this.enableStreamLoop = true,
    this.enableWolScheduler = true,
    this.enableRemoteReleaseFetch = true,
    this.appVersion = kDefaultAppVersion,
  });

  final String? wsHost;
  final int? wsPort;
  final String httpHost;
  final int httpPort;
  final bool allowLanWeb;
  final Directory? webDistDir;
  final Directory? releasesDir;
  final Directory? repoRootDir;
  final Directory? appDataDir;
  final Directory? installDir;
  final Directory? downloadDir;
  final String? healthFilePath;
  final String? nativeDllPath;
  final bool headless;
  final bool enableDiscovery;
  final bool enableMdns;
  final bool enableTray;
  final bool enableTelemetryLoop;
  final bool enableStreamLoop;
  final bool enableWolScheduler;
  final bool enableRemoteReleaseFetch;
  final String appVersion;
}

/// Auto-detects web console assets at `<exeDir>/web`, `<cwd>/web`, or `<cwd>/apps/web/dist`.
Directory? resolveDefaultWebDistDir({
  String? exeDir,
  String? cwd,
}) {
  final String resolvedExeDir = exeDir ?? p.dirname(Platform.resolvedExecutable);
  final String resolvedCwd = cwd ?? Directory.current.path;
  final List<String> candidates = <String>[
    p.join(resolvedExeDir, 'web'),
    p.join(resolvedCwd, 'web'),
    p.join(resolvedCwd, 'apps', 'web', 'dist'),
  ];
  for (final String candidate in candidates) {
    final Directory dir = Directory(candidate);
    if (dir.existsSync()) return dir;
  }
  return null;
}

class HostDaemon {
  HostDaemon({
    HostDaemonOptions options = const HostDaemonOptions(),
    NativeApi? nativeApiOverride,
    AiProviderClient? aiProviderClient,
    WolBroadcaster? wolBroadcasterOverride,
    RemoteAgentRpc? remoteRpcOverride,
    ReleaseCatalogService? releaseCatalogOverride,
    void Function(int exitCode)? onRequestExit,
  }) : options = options {
    if (nativeApiOverride != null) {
      nativeApi = nativeApiOverride;
    } else if (options.headless) {
      nativeApi = FakeNativeApi(
        headlessFallback: true,
        lastError: 'Started in explicit --headless mode.',
      );
    } else {
      final FfiNativeApi? loaded =
          FfiNativeApi.tryLoad(explicitPath: options.nativeDllPath);
      if (loaded != null) {
        nativeApi = loaded;
      } else {
        final String reason = FfiNativeApi.lastLoadError.isNotEmpty
            ? FfiNativeApi.lastLoadError
            : 'ainet_native.dll unavailable';
        stderr.writeln(
          '[WARN] Native DLL load failed — running in DEGRADED headless fallback '
          '(streaming & input disabled): $reason',
        );
        nativeApi = FakeNativeApi(
          headlessFallback: true,
          lastError: reason,
        );
      }
    }

    final Directory dataDir = options.appDataDir ?? resolveDefaultAppDataDir();
    final Directory installDir =
        options.installDir ?? SelfUpdater.resolveDefaultInstallDir();

    configManager = DaemonConfigManager(
      appDataDir: dataDir,
      nativeApi: nativeApi,
      appVersion: options.appVersion,
    );
    configManager.loadOrInitialize();

    hitlManager = HitlManager(hitlSecret: configManager.hitlSecret);
    selfUpdater = SelfUpdater(
      installDir: installDir,
      appVersion: options.appVersion,
      releasesSearchDir: options.releasesDir,
    );
    memoryStore = HostMemoryStore(File(p.join(dataDir.path, 'ai_memory.json')));
    wolBroadcaster = wolBroadcasterOverride ?? WolBroadcaster();
    wolScheduleEngine = WolScheduleEngine(
      storageFile: configManager.wolSchedulesFile,
      broadcaster: wolBroadcaster,
    );
    aiHub = AiHubService(
      appDataDir: dataDir,
      nativeApi: nativeApi,
      memoryStore: memoryStore,
      providerClient: aiProviderClient,
    );

    wsServer = HostWsServer(
      configManager: configManager,
      nativeApi: nativeApi,
      hitlManager: hitlManager,
      selfUpdater: selfUpdater,
      memoryStore: memoryStore,
      hostOverride: options.wsHost,
      portOverride: options.wsPort,
      enableDiscovery: options.enableDiscovery,
      enableMdns: options.enableMdns,
      enableTray: options.enableTray && !options.headless,
      enableTelemetryLoop: options.enableTelemetryLoop,
      enableStreamLoop: options.enableStreamLoop,
      healthFilePath: options.healthFilePath,
      downloadDir: options.downloadDir,
      appVersion: options.appVersion,
      onRequestExit: onRequestExit,
    );

    releaseCatalog = releaseCatalogOverride ??
        ReleaseCatalogService(
          selfUpdater: selfUpdater,
          repoRootDir: options.repoRootDir,
          appVersion: options.appVersion,
          enableRemoteFetch: options.enableRemoteReleaseFetch,
        );

    httpServer = HttpControlServer(
      wsServer: wsServer,
      configManager: configManager,
      nativeApi: nativeApi,
      hitlManager: hitlManager,
      selfUpdater: selfUpdater,
      memoryStore: memoryStore,
      aiHub: aiHub,
      wolBroadcaster: wolBroadcaster,
      wolScheduleEngine: wolScheduleEngine,
      remoteRpc: remoteRpcOverride,
      releaseCatalog: releaseCatalog,
      bindHost: options.httpHost,
      port: options.httpPort,
      allowLanWeb: options.allowLanWeb,
      webDistDir: options.webDistDir,
      releasesDir: options.releasesDir,
      repoRootDir: options.repoRootDir,
      appVersion: options.appVersion,
    );
  }

  final HostDaemonOptions options;
  late final NativeApi nativeApi;
  late final DaemonConfigManager configManager;
  late final HitlManager hitlManager;
  late final SelfUpdater selfUpdater;
  late final HostMemoryStore memoryStore;
  late final WolBroadcaster wolBroadcaster;
  late final WolScheduleEngine wolScheduleEngine;
  late final AiHubService aiHub;
  late final ReleaseCatalogService releaseCatalog;
  late final HostWsServer wsServer;
  late final HttpControlServer httpServer;

  Future<void> start() async {
    await wsServer.start();
    await httpServer.start();
    if (options.enableWolScheduler) {
      wolScheduleEngine.start();
    }
  }

  Future<void> stop() async {
    wolScheduleEngine.stop();
    await httpServer.stop();
    await wsServer.stop();
    aiHub.close();
    releaseCatalog.close();
    selfUpdater.close();
    final NativeApi api = nativeApi;
    if (api is FfiNativeApi) {
      await api.disposeAsync();
    } else {
      api.dispose();
    }
  }
}
