/// HTTP Control API + Pre-compressed Static SPA Server (`127.0.0.1:3000`).
///
/// Replaces `apps/web/server.ts`, `agentRpc.ts`, `aiCompanionService.ts`, and
/// `releaseUpdater.ts` in the unified `ainet_host.exe` daemon, while also serving
/// the desktop_ui HITL endpoints (`GET /api/hitl/pending`, `POST /api/hitl/resolve`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ainet_core/ai.dart';
import 'package:ainet_core/crypto.dart' show constantTimeEquals;
import 'package:ainet_core/protocol.dart'
    show BinaryOpcode, kDefaultDiscoveryUdpPort, kDiscoveryProtocolToken, kProtocolVersion;
import 'package:ainet_core/security.dart'
    show CommandAstFirewall, CommandRiskLevel, FirewallInspectionResult, isAllowedAgentTargetIp;
import 'package:ainet_core/updater.dart';
import 'package:ainet_core/wol.dart';
import 'package:path/path.dart' as p;

import '../config/daemon_config.dart';
import '../native/native_api.dart';
import '../update/release_catalog_service.dart';
import '../update/self_updater.dart';
import '../ws/client_session.dart';
import '../ws/hitl_manager.dart';
import '../ws/host_inspector.dart';
import '../ws/remote_agent_rpc.dart';
import '../ws/ws_server.dart';
import 'ai_hub_service.dart';
import 'security_guard.dart';
import 'static_file_server.dart';

class HttpControlServer {
  HttpControlServer({
    required this.wsServer,
    required this.configManager,
    required this.nativeApi,
    required this.hitlManager,
    required this.selfUpdater,
    required this.memoryStore,
    required this.aiHub,
    required this.wolBroadcaster,
    required this.wolScheduleEngine,
    RemoteAgentRpc? remoteRpc,
    ReleaseCatalogService? releaseCatalog,
    this.wolWaitTimeout = const Duration(seconds: 6),
    this.wolPollInterval = const Duration(milliseconds: 200),
    this.bindHost = '127.0.0.1',
    this.port = 3000,
    this.allowLanWeb = false,
    this.webDistDir,
    this.releasesDir,
    this.repoRootDir,
    this.appVersion = kDefaultAppVersion,
  })  : remoteRpc = remoteRpc ?? RemoteAgentRpc(aeadBackend: nativeApi.aeadBackend),
        releaseCatalog = releaseCatalog ??
            ReleaseCatalogService(
              selfUpdater: selfUpdater,
              repoRootDir: repoRootDir,
              appVersion: appVersion,
            ),
        _security = HttpSecurityState(
          allowLanWeb: allowLanWeb,
          bindHost: bindHost,
        ),
        _staticServer =
            webDistDir != null ? StaticFileServer(rootDir: webDistDir) : null;

  static const int kMaxJsonBodyBytes = 4 * 1024 * 1024;
  static const String kProtocolLabel = 'AI-NET/3.0-SECURE';

  static const Set<String> _forbiddenHostIds = <String>{
    '__proto__',
    'constructor',
    'prototype',
    'tostring',
    'valueof',
  };
  static final RegExp _validHostIdRe = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');
  static final RegExp _sixDigitPinRe = RegExp(r'^\d{6}$');

  final HostWsServer wsServer;
  final DaemonConfigManager configManager;
  final NativeApi nativeApi;
  final HitlManager hitlManager;
  final SelfUpdater selfUpdater;
  final HostMemoryStore memoryStore;
  final AiHubService aiHub;
  final WolBroadcaster wolBroadcaster;
  final WolScheduleEngine wolScheduleEngine;
  final RemoteAgentRpc remoteRpc;
  final ReleaseCatalogService releaseCatalog;
  final Duration wolWaitTimeout;
  final Duration wolPollInterval;

  final String bindHost;
  final int port;
  final bool allowLanWeb;
  final Directory? webDistDir;
  final Directory? releasesDir;
  final Directory? repoRootDir;
  final String appVersion;

  final HttpSecurityState _security;
  final StaticFileServer? _staticServer;
  final Random _rng = Random.secure();

  final Map<String, ({String command, String targetIp, int expiresAtMs})>
      _pendingCmdConfirms =
      <String, ({String command, String targetIp, int expiresAtMs})>{};

  HttpServer? _server;

  int get boundPort => _server?.port ?? port;
  bool get isRunning => _server != null;

  Future<void> start() async {
    if (_server != null) return;
    final String effectiveHost = allowLanWeb ? '0.0.0.0' : bindHost;
    final InternetAddress addr = (effectiveHost == '0.0.0.0')
        ? InternetAddress.anyIPv4
        : (InternetAddress.tryParse(effectiveHost) ?? InternetAddress.loopbackIPv4);
    _server = await HttpServer.bind(addr, port, shared: true);
    _server!.listen(
      (HttpRequest req) => unawaited(_handleRequest(req)),
      onError: (_) {},
    );
    wsServer.addLog(
      'INFO',
      'HTTP control server listening on http://$effectiveHost:$boundPort (LAN=$allowLanWeb)',
    );
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  String _getControlSecret() {
    final String env = (Platform.environment['WEB_CONTROL_SECRET'] ??
            Platform.environment['AI_AGENT_SECRET'] ??
            Platform.environment['CST_AGENT_SECRET'] ??
            '')
        .trim();
    if (env.isNotEmpty) return env;
    final String tok =
        (configManager.currentView['pairing_token'] ?? '').toString().trim();
    return tok.isNotEmpty ? tok : _security.ephemeralSecret;
  }

  Future<void> _sendJson(
    HttpResponse res,
    Object body, {
    int statusCode = HttpStatus.ok,
  }) async {
    final List<int> bytes = utf8.encode(jsonEncode(body));
    res.statusCode = statusCode;
    res.headers.contentType = ContentType.json;
    res.headers.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
  }

  Future<Map<String, dynamic>?> _readJsonBody(
    HttpRequest req,
    HttpResponse res,
  ) async {
    try {
      final BytesBuilder builder = BytesBuilder(copy: false);
      int total = 0;
      await for (final List<int> chunk in req) {
        total += chunk.length;
        if (total > kMaxJsonBodyBytes) {
          await _sendJson(
            res,
            <String, dynamic>{
              'error': 'Request payload exceeds maximum allowed size',
            },
            statusCode: HttpStatus.requestEntityTooLarge,
          );
          return null;
        }
        builder.add(chunk);
      }
      final Uint8List raw = builder.takeBytes();
      if (raw.isEmpty) return <String, dynamic>{};
      final Object? parsed = jsonDecode(utf8.decode(raw));
      if (parsed is! Map) {
        await _sendJson(
          res,
          <String, dynamic>{'error': 'JSON body must be an object'},
          statusCode: HttpStatus.badRequest,
        );
        return null;
      }
      return Map<String, dynamic>.from(parsed);
    } on FormatException {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'Malformed JSON request payload'},
        statusCode: HttpStatus.badRequest,
      );
      return null;
    }
  }

  static bool _isValidHostId(String id) {
    return _validHostIdRe.hasMatch(id) &&
        !_forbiddenHostIds.contains(id.toLowerCase());
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final HttpResponse res = req.response;
    HttpSecurityState.applySecurityHeaders(res);

    final String path = req.uri.path;
    final String method = req.method.toUpperCase();
    final bool isApi = path == '/api' || path.startsWith('/api/');
    final Set<String> allowedLanHosts = await _security.getAllowedOrigins();

    // 1. Strict Host-header DNS rebinding guard on /api/*
    if (isApi &&
        !isTrustedControlHostHeader(
          req.headers.value('host'),
          allowLanWeb: allowLanWeb,
          bindHost: bindHost,
          allowedLanHosts: allowedLanHosts,
        )) {
      await _sendJson(
        res,
        <String, dynamic>{
          'error': 'Untrusted Host header rejected (DNS rebinding protection)',
        },
        statusCode: HttpStatus.forbidden,
      );
      return;
    }

    // 2. Origin CORS policy
    final String? origin = req.headers.value('origin');
    if (origin != null && origin.isNotEmpty) {
      final Uri? parsedOrigin = Uri.tryParse(origin);
      final String hn = parsedOrigin?.host.toLowerCase() ?? '';
      if (allowedLanHosts.contains(hn)) {
        res.headers.set('Access-Control-Allow-Origin', origin);
        res.headers.set('Access-Control-Allow-Credentials', 'true');
        res.headers.set('Vary', 'Origin');
        res.headers.set('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS');
        res.headers.set(
          'Access-Control-Allow-Headers',
          'Content-Type, Authorization, X-Requested-With',
        );
      } else if (isApi) {
        await _sendJson(
          res,
          <String, dynamic>{
            'error': 'Cross-origin request rejected by security policy',
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }
    }

    // 3. Sec-Fetch-Site CSRF shield
    final String fetchSite =
        (req.headers.value('sec-fetch-site') ?? '').toLowerCase();
    if (isApi &&
        (fetchSite == 'cross-site' ||
            (method != 'GET' &&
                method != 'HEAD' &&
                method != 'OPTIONS' &&
                fetchSite == 'same-site'))) {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'Cross-site request blocked (CSRF shield)'},
        statusCode: HttpStatus.forbidden,
      );
      return;
    }

    if (method == 'OPTIONS') {
      res.statusCode = HttpStatus.noContent;
      await res.close();
      return;
    }

    // 4. Release artifacts static / redirect route
    if (path.startsWith('/releases/')) {
      await _handleReleasesFileOrRedirect(req, res, path);
      return;
    }

    // 5. Static web assets & SPA fallback for non-/api paths
    if (!isApi) {
      if (_staticServer != null && await _staticServer.serve(req)) {
        return;
      }
      res
        ..statusCode = HttpStatus.notFound
        ..write('AI NetController Host Daemon — Web UI dist not configured');
      await res.close();
      return;
    }

    // 6. Sliding-window API rate limit (180 req/min per IP)
    final String clientIp =
        req.connectionInfo?.remoteAddress.address ?? '127.0.0.1';
    final int? retryAfterMs = _security.checkRateLimit(clientIp, res);
    if (retryAfterMs != null) {
      await _sendJson(
        res,
        <String, dynamic>{
          'error':
              'Rate limit exceeded. Please wait before sending more API requests.',
          'retryAfterMs': retryAfterMs,
        },
        statusCode: HttpStatus.tooManyRequests,
      );
      return;
    }

    // 7. Public (unauthenticated) API routes
    try {
      if (path == '/api/auth/session' && method == 'GET') {
        await _handleAuthSessionGet(req, res, clientIp, allowedLanHosts);
        return;
      }
      if (path == '/api/auth/session' && method == 'POST') {
        await _handleAuthSessionPost(req, res, clientIp);
        return;
      }
      if (path == '/api/auth/logout' && method == 'POST') {
        _security.clearSessionCookie(req, res);
        await _sendJson(res, <String, dynamic>{'authenticated': false});
        return;
      }
      if (path == '/api/health' && method == 'GET') {
        await _handleHealth(res);
        return;
      }
      if (path == '/api/releases' && method == 'GET') {
        await _handleReleasesList(res);
        return;
      }
      if (path == '/api/releases/latest' && method == 'GET') {
        await _handleReleasesLatest(req, res);
        return;
      }

      // 8. Control Auth Gate (Bearer, session cookie, or direct loopback)
      if (!_security.isAuthenticated(
        req,
        controlSecret: _getControlSecret(),
        allowedLanHosts: allowedLanHosts,
      )) {
        await _sendJson(
          res,
          <String, dynamic>{
            'error':
                'Authentication required. Sign in with the pairing secret or access from localhost.',
            'requiresAuth': true,
          },
          statusCode: HttpStatus.unauthorized,
        );
        return;
      }

      // 9. Authenticated API Route Dispatch
      await _dispatchAuthedApi(req, res, method, path);
    } catch (e) {
      try {
        await _sendJson(
          res,
          <String, dynamic>{'error': '$e'},
          statusCode: HttpStatus.internalServerError,
        );
      } catch (_) {
        try {
          await res.close();
        } catch (_) {}
      }
    }
  }

  Future<void> _dispatchAuthedApi(
    HttpRequest req,
    HttpResponse res,
    String method,
    String path,
  ) async {
    // --- Daemon state, actions, HITL, logs, setup, settings ---
    if (path == '/api/daemon/state' && method == 'GET') {
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'daemon': await buildDaemonSnapshot(),
      });
      return;
    }
    if (path == '/api/daemon/action' && method == 'POST') {
      await _handleDaemonAction(req, res);
      return;
    }
    if (path == '/api/hitl/pending' && method == 'GET') {
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'pending': hitlManager.listPendingJson(),
      });
      return;
    }
    if (path == '/api/hitl/resolve' && method == 'POST') {
      final Map<String, dynamic>? body = await _readJsonBody(req, res);
      if (body == null) return;
      final String approvalId = (body['approvalId'] ?? body['approval_id'] ?? '')
          .toString()
          .trim();
      final bool approved = body['approved'] == true;
      if (approvalId.isEmpty) {
        await _sendJson(
          res,
          <String, dynamic>{'success': false, 'error': 'approvalId is required'},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      final bool resolved =
          hitlManager.resolveLocal(approvalId, approved: approved);
      if (!resolved) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'error': 'Unknown or expired approvalId',
          },
          statusCode: HttpStatus.notFound,
        );
        return;
      }
      wsServer.addLog(
        'SECURITY',
        'Local host operator ${approved ? "APPROVED" : "DENIED"} HITL request $approvalId.',
      );
      await _sendJson(res, <String, dynamic>{'success': true});
      return;
    }
    if (path == '/api/logs' && method == 'GET') {
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'logs': wsServer.logsJson,
      });
      return;
    }
    if (path == '/api/setup/info' && method == 'GET') {
      await _handleSetupInfo(res);
      return;
    }
    if (path == '/api/setup/windows-launcher' && method == 'GET') {
      await _handleWindowsLauncher(res);
      return;
    }
    if (path == '/api/settings' && method == 'GET') {
      final PersistedUiSettings ui = configManager.readUiSettings();
      final Map<String, dynamic> cfg = configManager.currentView;
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'settings': <String, dynamic>{
          ...ui.toJson(),
          'isAutoDiscovery': cfg['mdns_enabled'] is bool
              ? cfg['mdns_enabled']
              : ui.isAutoDiscovery,
          'isHitlEnabled': cfg['require_hitl_approval'] is bool
              ? cfg['require_hitl_approval']
              : ui.isHitlEnabled,
        },
      });
      return;
    }
    if (path == '/api/settings' && method == 'POST') {
      await _handleSettingsPost(req, res);
      return;
    }

    // --- Releases & Self-Update ---
    if (path == '/api/releases/rebuild' && method == 'POST') {
      await _sendJson(
        res,
        <String, dynamic>{
          'success': false,
          'error':
              'In-daemon release rebuild is replaced by packages/ainet_cli (`ainet build`)',
        },
        statusCode: HttpStatus.notImplemented,
      );
      return;
    }
    if (path == '/api/source-files' && method == 'GET') {
      await _handleSourceFiles(req, res);
      return;
    }
    if (path == '/api/update/status' && method == 'GET') {
      await _handleUpdateStatus(res);
      return;
    }
    if (path == '/api/update/check' && method == 'POST') {
      await _handleUpdateCheck(res);
      return;
    }
    if (path == '/api/update/execute' && method == 'POST') {
      await _handleUpdateExecute(req, res);
      return;
    }
    if (path == '/api/update/ai-analyze' && method == 'POST') {
      await _handleUpdateAiAnalyze(req, res);
      return;
    }

    // --- Wake-on-LAN & Schedules ---
    if (path == '/api/wol' && method == 'POST') {
      await _handleWolPost(req, res);
      return;
    }
    if (path == '/api/wol/schedules' && method == 'GET') {
      final List<WolSchedule> list = wolScheduleEngine.loadSchedules();
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'schedules': list.map((WolSchedule s) => s.toJson()).toList(),
      });
      return;
    }
    if (path == '/api/wol/schedules' && method == 'POST') {
      await _handleWolSchedulesPost(req, res);
      return;
    }
    if (path.startsWith('/api/wol/schedules/') && method == 'DELETE') {
      final String id = Uri.decodeComponent(path.substring('/api/wol/schedules/'.length));
      wolScheduleEngine.removeSchedule(id);
      final List<WolSchedule> next = wolScheduleEngine.loadSchedules();
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'schedules': next.map((WolSchedule s) => s.toJson()).toList(),
      });
      return;
    }

    // --- LAN Scan, Command Exec, PC Control ---
    if (path == '/api/hosts/scan' && method == 'POST') {
      await _handleHostsScan(res);
      return;
    }
    if (path == '/api/command/execute' && method == 'POST') {
      await _handleCommandExecute(req, res);
      return;
    }
    if (path == '/api/pc-control/execute' && method == 'POST') {
      await _handlePcControlExecute(req, res);
      return;
    }

    // --- Memory (/api/memory/:hostId) ---
    if (path.startsWith('/api/memory/')) {
      final String hostId =
          Uri.decodeComponent(path.substring('/api/memory/'.length)).trim();
      if (!_isValidHostId(hostId)) {
        await _sendJson(
          res,
          <String, dynamic>{'error': 'Invalid hostId'},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      if (method == 'GET') {
        final Map<String, HostAiMemory> all = await memoryStore.readAll();
        final bool exists = all.containsKey(hostId);
        final HostAiMemory rec = all[hostId] ?? const HostAiMemory();
        await _sendJson(res, <String, dynamic>{
          'success': true,
          'hostId': hostId,
          'exists': exists,
          'persistent': rec.facts,
          'session': rec.session,
        });
        return;
      }
      if (method == 'POST') {
        final Map<String, dynamic>? body = await _readJsonBody(req, res);
        if (body == null) return;
        final HostAiMemory saved = await _updateMemoryFromBody(hostId, body);
        await _sendJson(res, <String, dynamic>{
          'success': true,
          'hostId': hostId,
          ...saved.toJson(),
        });
        return;
      }
    }

    // --- AI Hub routes (/api/ai/* and /api/chat) ---
    if (path == '/api/ai/providers' && method == 'GET') {
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'providers': aiHub.getPublicProviders(),
        'models': aiHub.getAllModelsPublic(),
      });
      return;
    }
    if (path.startsWith('/api/ai/providers/') && method == 'POST') {
      final String pid =
          Uri.decodeComponent(path.substring('/api/ai/providers/'.length))
              .trim()
              .toLowerCase();
      final Map<String, dynamic>? body = await _readJsonBody(req, res);
      if (body == null) return;
      final ({bool ok, String? error}) result = await aiHub.updateProviderConfig(
        pid,
        apiKey: body['apiKey'] is String ? body['apiKey'] as String : null,
        clearApiKey: body['clearApiKey'] == true,
        endpointUrl:
            body['endpointUrl'] is String ? body['endpointUrl'] as String : null,
        enabled: body['enabled'] is bool ? body['enabled'] as bool : null,
      );
      if (!result.ok) {
        await _sendJson(
          res,
          <String, dynamic>{'success': false, 'error': result.error},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'providers': aiHub.getPublicProviders(),
        'models': aiHub.getAllModelsPublic(),
      });
      return;
    }
    if (path == '/api/ai/models' && method == 'GET') {
      final List<Map<String, dynamic>> providers = aiHub.getPublicProviders();
      final Map<String, dynamic>? ollama = providers
          .cast<Map<String, dynamic>?>()
          .firstWhere((Map<String, dynamic>? p) => p!['id'] == 'ollama',
              orElse: () => null);
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'models': aiHub.getAllModelsPublic(),
        'providers': providers,
        'hasApiKey': providers.any((Map<String, dynamic> p) => p['hasApiKey'] == true),
        'ollamaEndpoint': ollama?['endpointUrl'] ?? 'http://127.0.0.1:11434',
      });
      return;
    }
    if (path == '/api/ai/models' && method == 'POST') {
      final Map<String, dynamic>? body = await _readJsonBody(req, res);
      if (body == null) return;
      final ({bool ok, AiModelOption? model, String? error}) saved =
          await aiHub.addOrUpdateCustomModel(
        id: (body['id'] ?? '').toString(),
        name: (body['name'] ?? '').toString(),
        provider: (body['provider'] ?? 'custom').toString(),
        description: (body['description'] ?? '').toString(),
        supportsVision: body['supportsVision'] == true,
        endpointUrl: body['endpointUrl']?.toString(),
        apiKey: body['apiKey'] is String ? body['apiKey'] as String : null,
      );
      if (!saved.ok) {
        await _sendJson(
          res,
          <String, dynamic>{'error': saved.error},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'model': <String, dynamic>{
          ...saved.model!.toJson(),
          'isBuiltIn': false,
          'hasCustomApiKey': body['apiKey'] is String && (body['apiKey'] as String).isNotEmpty,
        },
        'models': aiHub.getAllModelsPublic(),
        'message': "Model '${saved.model!.name}' saved successfully.",
      });
      return;
    }
    if (path == '/api/ai/models/test' && method == 'POST') {
      final Map<String, dynamic>? body = await _readJsonBody(req, res);
      if (body == null) return;
      final String modelId = (body['modelId'] ?? 'gemini-2.5-flash').toString();
      final ({bool ok, int latencyMs, String? status, String? error}) result =
          await aiHub.testModel(modelId);
      if (!result.ok) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'modelId': modelId,
            'latencyMs': result.latencyMs,
            'error': result.error ?? 'Model endpoint unreachable',
          },
          statusCode: HttpStatus.serviceUnavailable,
        );
        return;
      }
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'modelId': modelId,
        'status': result.status ?? 'online',
        'latencyMs': result.latencyMs,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      return;
    }
    if (path == '/api/ai/models/discover' && method == 'POST') {
      final Map<String, dynamic>? body = await _readJsonBody(req, res);
      if (body == null) return;
      final Map<String, dynamic> out = await aiHub.discoverLocalModels(
        ollamaUrl: body['ollamaUrl']?.toString(),
      );
      await _sendJson(res, <String, dynamic>{'success': true, ...out});
      return;
    }
    if (path.startsWith('/api/ai/models/') && method == 'DELETE') {
      final String id =
          Uri.decodeComponent(path.substring('/api/ai/models/'.length));
      final ({bool ok, String? error}) out = aiHub.deleteCustomModel(id);
      if (!out.ok) {
        await _sendJson(
          res,
          <String, dynamic>{'error': out.error},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'models': aiHub.getAllModelsPublic(),
        'message': "Model '$id' removed successfully.",
      });
      return;
    }
    if (path == '/api/ai/memory' && method == 'GET') {
      final Map<String, HostAiMemory> all = await memoryStore.readAll();
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'memory': all.map(
          (String k, HostAiMemory v) => MapEntry<String, dynamic>(k, v.toJson()),
        ),
      });
      return;
    }
    if (path.startsWith('/api/ai/memory/') &&
        path.endsWith('/sync') &&
        method == 'POST') {
      final String hostId = Uri.decodeComponent(
        path.substring('/api/ai/memory/'.length, path.length - '/sync'.length),
      ).trim();
      if (!_isValidHostId(hostId)) {
        await _sendJson(
          res,
          <String, dynamic>{'success': false, 'error': 'Invalid hostId'},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      final HostAiMemory mem = await memoryStore.getHostMemory(hostId);
      final List<AppCandidate> apps = HostInspector.discoverInstalledApps();
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'synced': true,
        'memory': mem.toJson(),
        'apps': apps.map((AppCandidate a) => a.toJson()).toList(),
      });
      return;
    }
    if (path.startsWith('/api/ai/memory/') &&
        path.endsWith('/update') &&
        method == 'POST') {
      final String hostId = Uri.decodeComponent(
        path.substring('/api/ai/memory/'.length, path.length - '/update'.length),
      ).trim();
      if (hostId != '__global__' && !_isValidHostId(hostId)) {
        await _sendJson(
          res,
          <String, dynamic>{'success': false, 'error': 'Invalid hostId'},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      final Map<String, dynamic>? body = await _readJsonBody(req, res);
      if (body == null) return;
      final HostAiMemory updated = await _updateMemoryFromBody(hostId, body);
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'hostId': hostId,
        'memory': updated.toJson(),
      });
      return;
    }
    if (path == '/api/ai/groups' && method == 'GET') {
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'groups': aiHub.getGroups(),
      });
      return;
    }
    if (path == '/api/ai/groups' && method == 'POST') {
      final Map<String, dynamic>? body = await _readJsonBody(req, res);
      if (body == null) return;
      final String name = (body['name'] ?? '').toString().trim();
      if (name.isEmpty) {
        await _sendJson(
          res,
          <String, dynamic>{'success': false, 'error': 'Group name is required'},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'groups': aiHub.saveGroup(
          id: body['id']?.toString(),
          name: name,
          hostIds: body['hostIds'] is List ? body['hostIds'] as List : const <dynamic>[],
          color: body['color']?.toString(),
        ),
      });
      return;
    }
    if (path.startsWith('/api/ai/groups/') && method == 'DELETE') {
      final String id =
          Uri.decodeComponent(path.substring('/api/ai/groups/'.length));
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'groups': aiHub.deleteGroup(id),
      });
      return;
    }
    if (path == '/api/ai/routines' && method == 'GET') {
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'routines': aiHub.getRoutines(),
      });
      return;
    }
    if (path == '/api/ai/routines' && method == 'POST') {
      final Map<String, dynamic>? body = await _readJsonBody(req, res);
      if (body == null) return;
      final String name = (body['name'] ?? '').toString().trim();
      final String prompt = (body['prompt'] ?? '').toString().trim();
      if (name.isEmpty || prompt.isEmpty) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'error': 'Routine name and prompt are required',
          },
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'routines': aiHub.saveRoutine(
          id: body['id']?.toString(),
          name: name,
          prompt: prompt,
          description: body['description']?.toString(),
          defaultScope: body['defaultScope']?.toString(),
          targetHostIds:
              body['targetHostIds'] is List ? body['targetHostIds'] as List : null,
          targetGroupId: body['targetGroupId']?.toString(),
          icon: body['icon']?.toString(),
        ),
      });
      return;
    }
    if (path.startsWith('/api/ai/routines/') && method == 'DELETE') {
      final String id =
          Uri.decodeComponent(path.substring('/api/ai/routines/'.length));
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'routines': aiHub.deleteRoutine(id),
      });
      return;
    }
    if (path == '/api/ai/discover-apps' && method == 'POST') {
      await _handleAiDiscoverApps(req, res);
      return;
    }
    if (path == '/api/ai/capture-screen' && method == 'POST') {
      await _handleAiCaptureScreen(req, res);
      return;
    }
    if (path == '/api/ai/health-audit' && method == 'POST') {
      await _handleAiHealthAudit(req, res);
      return;
    }
    if (path == '/api/ai/clipboard-relay' && method == 'POST') {
      await _handleAiClipboardRelay(req, res);
      return;
    }
    if (path == '/api/ai/chat' && method == 'POST') {
      await _handleAiChat(req, res);
      return;
    }
    if (path == '/api/ai/execute-plan' && method == 'POST') {
      await _handleAiExecutePlan(req, res);
      return;
    }
    if (path == '/api/ai/resolve-choice' && method == 'POST') {
      await _handleAiResolveChoice(req, res);
      return;
    }
    if (path == '/api/ai/wake-and-retry' && method == 'POST') {
      await _handleAiWakeAndRetry(req, res);
      return;
    }
    if (path == '/api/chat' && method == 'POST') {
      await _handleLegacyChat(req, res);
      return;
    }

    await _sendJson(
      res,
      <String, dynamic>{'error': 'API endpoint not found'},
      statusCode: HttpStatus.notFound,
    );
  }

  // ===========================================================================
  // ROUTE HANDLERS
  // ===========================================================================

  Future<void> _handleAuthSessionGet(
    HttpRequest req,
    HttpResponse res,
    String clientIp,
    Set<String> allowedLanHosts,
  ) async {
    final bool authed = _security.isAuthenticated(
      req,
      controlSecret: _getControlSecret(),
      allowedLanHosts: allowedLanHosts,
    );
    if (_security.isDirectLoopback(req, allowedLanHosts)) {
      if (!_security.hasActiveSessionCookie(req)) {
        _security.issueSessionCookie(req, res, clientIp);
      }
      await _sendJson(res, <String, dynamic>{
        'authenticated': true,
        'mode': 'loopback',
        'allowLanWeb': allowLanWeb,
      });
      return;
    }
    await _sendJson(res, <String, dynamic>{
      'authenticated': authed,
      'mode': authed ? 'session' : 'unauthenticated',
      'allowLanWeb': allowLanWeb,
    });
  }

  Future<void> _handleAuthSessionPost(
    HttpRequest req,
    HttpResponse res,
    String clientIp,
  ) async {
    if (_security.isSignInLocked(clientIp)) {
      await _sendJson(
        res,
        <String, dynamic>{
          'error': 'Too many failed sign-in attempts. Please wait and try again.',
        },
        statusCode: HttpStatus.tooManyRequests,
      );
      return;
    }
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final String candidate =
        (body['token'] ?? body['secret'] ?? body['pin'] ?? '').toString().trim();
    final String secret = _getControlSecret();
    final Map<String, dynamic> cfg = configManager.currentView;
    final String pin = (cfg['pairing_pin'] ?? '').toString().trim();
    final int pinIssuedAt =
        cfg['pin_issued_at'] is int ? cfg['pin_issued_at'] as int : 0;
    final int pinTtl =
        cfg['pin_ttl_seconds'] is int ? cfg['pin_ttl_seconds'] as int : 900;
    final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    final bool pinValid = pin.isNotEmpty &&
        _sixDigitPinRe.hasMatch(pin) &&
        (pinIssuedAt <= 0 || (nowSec - pinIssuedAt) <= pinTtl) &&
        candidate.isNotEmpty &&
        constantTimeEquals(utf8.encode(candidate), utf8.encode(pin));
    final bool secretValid = candidate.isNotEmpty &&
        constantTimeEquals(utf8.encode(candidate), utf8.encode(secret));

    if (!secretValid && !pinValid) {
      _security.recordSignInFailure(clientIp);
      await _sendJson(
        res,
        <String, dynamic>{'error': 'Invalid pairing token or 6-digit PIN'},
        statusCode: HttpStatus.unauthorized,
      );
      return;
    }
    _security.clearSignInFailures(clientIp);
    _security.issueSessionCookie(req, res, clientIp);
    await _sendJson(res, <String, dynamic>{
      'authenticated': true,
      'mode': pinValid ? 'pin' : 'token',
    });
  }

  Future<void> _handleHealth(HttpResponse res) async {
    final List<Map<String, dynamic>> providers = aiHub.getPublicProviders();
    final List<Map<String, dynamic>> models = aiHub.getAllModelsPublic();
    await _sendJson(res, <String, dynamic>{
      'status': 'online',
      'daemonOnline': wsServer.isRunning,
      'protocol': kProtocolLabel,
      'version': appVersion,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'hasApiKey': providers.any((Map<String, dynamic> p) => p['hasApiKey'] == true),
      'models': models
          .map((Map<String, dynamic> m) => <String, dynamic>{
                'id': m['id'],
                'name': m['name'],
                'provider': m['provider'],
                'description': m['description'],
                'contextWindow': m['contextWindow'],
                'isCustom': m['isCustom'],
              })
          .toList(),
    });
  }

  Future<Map<String, dynamic>> buildDaemonSnapshot() async {
    final Map<String, dynamic> cfg = configManager.currentView;
    final int wsPort = wsServer.boundPort;
    final String localIp = wsServer.localIp;
    final int elapsedSec = wsServer.uptimeSec;
    final String hrs = (elapsedSec ~/ 3600).toString().padLeft(2, '0');
    final String mins = ((elapsedSec % 3600) ~/ 60).toString().padLeft(2, '0');
    final String secs = (elapsedSec % 60).toString().padLeft(2, '0');
    final List<AdapterSnapshot> adapters =
        await HostInspector.sampleActiveAdapters();

    final String rawPin = (cfg['pairing_pin'] ?? '').toString().trim();
    final String safePin = _sixDigitPinRe.hasMatch(rawPin) ? rawPin : '';
    final String rawTok = (cfg['pairing_token'] ?? '').toString().trim();
    final bool requireTls = cfg['require_tls'] == true || wsServer.tlsActive;

    // Combine persisted paired_clients with live connected sessions
    final List<dynamic> persistedClients = cfg['paired_clients'] is List
        ? List<dynamic>.from(cfg['paired_clients'] as List)
        : <dynamic>[];
    final List<Map<String, dynamic>> liveClients = wsServer.allSessions.map((ClientSession s) {
      final Map<dynamic, dynamic>? saved = persistedClients.cast<Object?>().firstWhere(
            (Object? c) => c is Map && (c['id'] == s.id || c['ip'] == s.remoteIp),
            orElse: () => null,
          ) as Map<dynamic, dynamic>?;
      return s.toClientJson(
        isTrusted: saved != null && saved['isTrusted'] == true,
        inputAllowed: saved == null || saved['inputAllowed'] != false,
      );
    }).toList();
    final List<Map<String, dynamic>> mergedClients = <Map<String, dynamic>>[
      ...liveClients,
      for (final Object? c in persistedClients)
        if (c is Map &&
            !liveClients.any((Map<String, dynamic> l) =>
                l['id'] == c['id'] || l['ip'] == c['ip']))
          <String, dynamic>{
            ...Map<String, dynamic>.from(c),
            'sessionId': (c['sessionId'] ?? c['id'] ?? '').toString(),
            'ip': (c['ip'] ?? '').toString(),
            'device': (c['device'] ?? c['name'] ?? c['id'] ?? 'Paired Device').toString(),
            'name': (c['name'] ?? c['device'] ?? c['id'] ?? 'Paired Device').toString(),
            'rttMs': (c['rttMs'] is num) ? (c['rttMs'] as num).toDouble() : 0.0,
            'decodeMs': (c['decodeMs'] is num) ? (c['decodeMs'] as num).toDouble() : 0.0,
            'renderFps': (c['renderFps'] is num) ? (c['renderFps'] as num).toDouble() : 0.0,
            'codec': (c['codec'] ?? 'jpeg').toString(),
            'aead': (c['aead'] ?? (c['encrypted'] == true ? 'ChaCha20-Poly1305' : 'none')).toString(),
            'trusted': c['isTrusted'] == true || c['trusted'] == true,
            'isTrusted': c['isTrusted'] == true || c['trusted'] == true,
            'inputEnabled': c['inputAllowed'] != false && c['inputEnabled'] != false,
            'inputAllowed': c['inputAllowed'] != false && c['inputEnabled'] != false,
            'connectedAt': c['connectedAt'] ?? 0,
          },
    ];

    final Object? rawPinIssuedAt = cfg['pin_issued_at'];
    final int? pinIssuedAt = (rawPinIssuedAt is num && rawPinIssuedAt.toInt() > 0)
        ? rawPinIssuedAt.toInt()
        : null;

    final Map<String, dynamic> updateState = selfUpdater.getUpdateStatus();
    final sysMetrics = wsServer.sampleSystemMetrics();

    return <String, dynamic>{
      'version': appVersion,
      'agentVersion': appVersion,
      'controlServerVersion': appVersion,
      'protocol': '$kProtocolVersion',
      'minProtocolVersion': 2,
      'capabilities': wsServer.getAdvertisedCapabilities(),
      'hostname': Platform.localHostname,
      'osName': '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      'localIp': localIp,
      'port': wsPort,
      'allowLanWeb': allowLanWeb,
      'isRunning': wsServer.isRunning,
      'isPaused': cfg['paused'] == true || !wsServer.isRunning,
      'agentReachable': wsServer.isRunning,
      'agentRttMs': wsServer.isRunning ? 0 : null,
      'mdnsEnabled': cfg['mdns_enabled'] != false,
      'viewOnlyMode': cfg['view_only_mode'] == true,
      'requireHitlApproval': cfg['require_hitl_approval'] != false,
      'clipboardSyncAllowed': cfg['clipboard_sync_allowed'] != false,
      'autoLockOnDisconnect': cfg['auto_lock_on_disconnect'] == true,
      'autoBanIntrusion': cfg['auto_ban_intrusion'] != false,
      'subnetGeofenceOnly': cfg['subnet_geofence_only'] != false,
      'autoStartOnBoot': cfg['autostart_on_boot'] == true,
      'startMinimized': cfg['start_minimized'] == true,
      'closeToTray': cfg['close_to_tray'] != false,
      'fileTransferEnabled': cfg['file_transfer_enabled'] != false,
      'audioControlEnabled': cfg['audio_control_enabled'] != false,
      'ollamaBridgeEnabled': cfg['ollama_bridge_enabled'] != false,
      'targetFps': wsServer.abrManager.defaultFps,
      'setupCompleted': cfg['setup_completed'] == true,
      'securityProfile': (cfg['security_profile'] ?? 'balanced').toString(),
      'pairingPin': safePin,
      'pinIssuedAt': pinIssuedAt,
      'pinTtlSeconds': cfg['pin_ttl_seconds'] ?? 900,
      'hasPairingToken': rawTok.length >= 16,
      'dpapiDegraded': configManager.dpapiDegraded,
      if (configManager.dpapiWarning.isNotEmpty)
        'dpapiWarning': configManager.dpapiWarning,
      'requireTls': requireTls,
      'tlsFingerprint':
          wsServer.tlsFingerprint.isNotEmpty ? wsServer.tlsFingerprint : null,
      'wsUri': '${requireTls ? "wss" : "ws"}://$localIp:$wsPort',
      'uptime': '$hrs:$mins:$secs',
      'agentUptimeSec': elapsedSec,
      'updateState': updateState,
      'native': <String, dynamic>{
        'available': nativeApi.isAvailable,
        'backendLabel': nativeApi.backendLabel,
        'abiVersion': nativeApi.abiVersion,
        'lastError': nativeApi.lastError,
      },
      'stream': wsServer.streamTelemetryJson,
      'pendingApprovals': hitlManager.listPendingJson(),
      'cpuPercent': sysMetrics.cpuPercent,
      'cpuCores': Platform.numberOfProcessors,
      'ramPercent': sysMetrics.ramPercent,
      'ramUsedGb': sysMetrics.ramUsedGb,
      'ramTotalGb': sysMetrics.ramTotalGb,
      'diskPercent': sysMetrics.diskPercent,
      'captureFps': wsServer.captureFps,
      'connectedClientsCount': wsServer.authenticatedSessions.length,
      'connectedClients': mergedClients,
      'clients': mergedClients,
      'blacklistedDevices': cfg['blacklisted_devices'] is List
          ? cfg['blacklisted_devices']
          : const <dynamic>[],
      'activeAdapters':
          adapters.map((AdapterSnapshot a) => a.toJson()).toList(),
      'avIntegrity': <String, dynamic>{
        'upxDisabled': true,
        'visibleHwnd': wsServer.isRunning,
        'zeroHiddenShell': true,
        'manifestAsInvoker': true,
        'authenticodeReady': Platform.isWindows,
        'sandboxJobObject': Platform.isWindows,
      },
      'logs': wsServer.logsJson,
    };
  }

  Future<void> _handleDaemonAction(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final String action = (body['action'] ?? '').toString();

    switch (action) {
      case 'toggle_view_only':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{'view_only_mode': !(c['view_only_mode'] == true)});
      case 'toggle_hitl':
        bool nextVal = true;
        await configManager.update((Map<String, dynamic> c) {
          nextVal = body['enabled'] is bool
              ? body['enabled'] as bool
              : !(c['require_hitl_approval'] != false);
          return <String, dynamic>{'require_hitl_approval': nextVal};
        });
        final PersistedUiSettings ui = configManager.readUiSettings();
        configManager.writeUiSettings(PersistedUiSettings(
          isAutoDiscovery: ui.isAutoDiscovery,
          isHitlEnabled: nextVal,
          isBiometricEnabled: ui.isBiometricEnabled,
          isCommandConfirmations: ui.isCommandConfirmations,
          isSystemStateAlerts: ui.isSystemStateAlerts,
        ));
      case 'toggle_mdns':
        bool nextVal = true;
        await configManager.update((Map<String, dynamic> c) {
          nextVal = body['enabled'] is bool
              ? body['enabled'] as bool
              : !(c['mdns_enabled'] != false);
          return <String, dynamic>{'mdns_enabled': nextVal};
        });
        await wsServer.setMdnsEnabled(nextVal);
        final PersistedUiSettings ui = configManager.readUiSettings();
        configManager.writeUiSettings(PersistedUiSettings(
          isAutoDiscovery: nextVal,
          isHitlEnabled: ui.isHitlEnabled,
          isBiometricEnabled: ui.isBiometricEnabled,
          isCommandConfirmations: ui.isCommandConfirmations,
          isSystemStateAlerts: ui.isSystemStateAlerts,
        ));
      case 'toggle_clipboard_sync':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'clipboard_sync_allowed': !(c['clipboard_sync_allowed'] != false),
            });
      case 'toggle_auto_lock':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'auto_lock_on_disconnect': !(c['auto_lock_on_disconnect'] == true),
            });
      case 'toggle_auto_ban':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'auto_ban_intrusion': !(c['auto_ban_intrusion'] != false),
            });
      case 'toggle_subnet_geofence':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'subnet_geofence_only': !(c['subnet_geofence_only'] != false),
            });
      case 'toggle_autostart':
        bool nextVal = false;
        await configManager.update((Map<String, dynamic> c) {
          nextVal = body['enabled'] is bool
              ? body['enabled'] as bool
              : !(c['autostart_on_boot'] == true);
          return <String, dynamic>{'autostart_on_boot': nextVal};
        });
        if (nativeApi.isAvailable) {
          try {
            nativeApi.registerInstall(InstallRegOptions(
              targetExe: Platform.resolvedExecutable,
              appVersion: appVersion,
              enableAutostart: nextVal,
              createStartMenuShortcut: false,
              registerUninstall: false,
            ));
          } catch (_) {}
        }
      case 'toggle_pause':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'paused': body['paused'] is bool
                  ? body['paused'] as bool
                  : !(c['paused'] == true),
            });
      case 'toggle_file_transfer':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'file_transfer_enabled': !(c['file_transfer_enabled'] != false),
            });
      case 'toggle_audio_control':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'audio_control_enabled': !(c['audio_control_enabled'] != false),
            });
      case 'toggle_ollama_bridge':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'ollama_bridge_enabled': !(c['ollama_bridge_enabled'] != false),
            });
      case 'toggle_start_minimized':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'start_minimized': !(c['start_minimized'] == true),
            });
      case 'toggle_close_to_tray':
        await configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{
              'close_to_tray': !(c['close_to_tray'] != false),
            });
      case 'toggle_client_trust':
        final String targetId =
            (body['clientId'] ?? body['ip'] ?? '').toString().trim();
        if (targetId.isEmpty) {
          await _sendJson(
            res,
            <String, dynamic>{'error': 'clientId is required to toggle trust'},
            statusCode: HttpStatus.badRequest,
          );
          return;
        }
        await configManager.update((Map<String, dynamic> c) {
          final List<dynamic> list = List<dynamic>.from(
              c['paired_clients'] is List ? c['paired_clients'] as List : const <dynamic>[]);
          final int idx = list.indexWhere((Object? e) =>
              e is Map && (e['id'] == targetId || e['ip'] == targetId));
          if (idx >= 0) {
            final Map<String, dynamic> m =
                Map<String, dynamic>.from(list[idx] as Map);
            m['isTrusted'] = !(m['isTrusted'] == true);
            list[idx] = m;
          } else {
            list.add(<String, dynamic>{
              'id': targetId,
              'ip': (body['ip'] ?? '').toString(),
              'device': targetId,
              'isTrusted': true,
              'inputAllowed': true,
            });
          }
          return <String, dynamic>{'paired_clients': list};
        });
      case 'toggle_client_input':
        final String targetId =
            (body['clientId'] ?? body['ip'] ?? '').toString().trim();
        if (targetId.isEmpty) {
          await _sendJson(
            res,
            <String, dynamic>{'error': 'clientId is required to toggle client input'},
            statusCode: HttpStatus.badRequest,
          );
          return;
        }
        await configManager.update((Map<String, dynamic> c) {
          final List<dynamic> list = List<dynamic>.from(
              c['paired_clients'] is List ? c['paired_clients'] as List : const <dynamic>[]);
          final int idx = list.indexWhere((Object? e) =>
              e is Map && (e['id'] == targetId || e['ip'] == targetId));
          if (idx >= 0) {
            final Map<String, dynamic> m =
                Map<String, dynamic>.from(list[idx] as Map);
            m['inputAllowed'] = !(m['inputAllowed'] != false);
            list[idx] = m;
          } else {
            list.add(<String, dynamic>{
              'id': targetId,
              'ip': (body['ip'] ?? '').toString(),
              'device': targetId,
              'isTrusted': false,
              'inputAllowed': false,
            });
          }
          return <String, dynamic>{'paired_clients': list};
        });
      case 'disconnect_client':
        final String targetId =
            (body['clientId'] ?? body['ip'] ?? '').toString().trim();
        if (targetId.isEmpty) {
          await _sendJson(
            res,
            <String, dynamic>{'error': 'clientId is required to disconnect client'},
            statusCode: HttpStatus.badRequest,
          );
          return;
        }
        await configManager.update((Map<String, dynamic> c) {
          final List<dynamic> list = List<dynamic>.from(
              c['paired_clients'] is List ? c['paired_clients'] as List : const <dynamic>[]);
          return <String, dynamic>{
            'paired_clients': list
                .where((Object? e) =>
                    !(e is Map && (e['id'] == targetId || e['ip'] == targetId)))
                .toList(),
          };
        });
        await wsServer.forceDisconnectClient(targetId);
      case 'set_target_fps':
        final Object? rawFps = body['fps'];
        if (rawFps is num) {
          final int fps = rawFps.toInt();
          if (const <int>{15, 30, 60, 120}.contains(fps)) {
            await configManager.patch(<String, dynamic>{'target_fps': fps});
            wsServer.setTargetFps(fps);
          }
        }
      case 'select_monitor':
        final Object? rawMon = body['monitor'];
        if (rawMon is num) {
          final int mon = rawMon.toInt();
          if (mon >= 1) {
            await configManager.patch(<String, dynamic>{'active_monitor': mon});
            wsServer.selectMonitor(mon);
          }
        }
      case 'set_codec_policy':
        final String policy = (body['policy'] ?? '').toString().trim().toLowerCase();
        if (!const <String>{'auto', 'hevc', 'h264', 'jpeg'}.contains(policy)) {
          await _sendJson(
            res,
            <String, dynamic>{
              'error': 'policy must be one of: auto, hevc, h264, jpeg',
            },
            statusCode: HttpStatus.badRequest,
          );
          return;
        }
        await configManager.patch(<String, dynamic>{'codec_policy': policy});
        wsServer.setCodecPolicy(policy);
      case 'toggle_cursor_capture':
        bool nextCursor = true;
        await configManager.update((Map<String, dynamic> c) {
          nextCursor = body['enabled'] is bool
              ? body['enabled'] as bool
              : !(c['cursor_enabled'] != false);
          return <String, dynamic>{'cursor_enabled': nextCursor};
        });
        wsServer.setCursorEnabled(nextCursor);
      case 'force_keyframe':
        wsServer.forceKeyframe();
      case 'restart_capture':
        wsServer.restartCapture();
      case 'probe_encoders':
        final Map<String, dynamic> probe = wsServer.probeEncodersNow();
        await _sendJson(res, <String, dynamic>{
          'success': true,
          'probe': probe,
          'daemon': await buildDaemonSnapshot(),
        });
        return;
      case 'rotate_token':
        final String nextTok = await configManager.rotateToken();
        wsServer.addLog('SECURITY', 'Pairing token rotated and sealed.');
        await _sendJson(res, <String, dynamic>{
          'success': true,
          'rotatedToken': nextTok,
          'daemon': await buildDaemonSnapshot(),
        });
        return;
      case 'rotate_pin':
        await configManager.rotatePin();
        wsServer.addLog('SECURITY', '6-digit pairing PIN rotated.');
      case 'update_port':
        if (body['port'] is int) {
          final int pNum = body['port'] as int;
          if (pNum >= 1024 && pNum <= 65535) {
            await configManager.patch(<String, dynamic>{'port': pNum});
          }
        }
      case 'blacklist_client':
        final String banIp = (body['ip'] ?? body['clientId'] ?? '').toString().trim();
        if (banIp.isEmpty || InternetAddress.tryParse(banIp) == null) {
          await _sendJson(
            res,
            <String, dynamic>{
              'error': 'Valid IPv4/IPv6 address is required to blacklist a peer',
            },
            statusCode: HttpStatus.badRequest,
          );
          return;
        }
        await configManager.update((Map<String, dynamic> c) {
          final List<dynamic> bans = List<dynamic>.from(
              c['blacklisted_devices'] is List ? c['blacklisted_devices'] as List : const <dynamic>[]);
          final bool already = bans.any((Object? b) =>
              (b is String && b == banIp) || (b is Map && b['ip'] == banIp));
          if (already) return null;
          final String banId =
              'BAN-${_rng.nextInt(0xFFFF).toRadixString(16).toUpperCase().padLeft(4, '0')}';
          bans.insert(0, <String, dynamic>{
            'id': banId,
            'ip': banIp,
            'mac': (body['mac'] ?? '00:00:00:00:00:00').toString(),
            'device': (body['device'] ?? 'Blocked Peer ($banIp)').toString(),
            'reason': (body['reason'] ?? 'Blacklisted via Control API').toString(),
            'bannedAt': DateTime.now().toIso8601String(),
          });
          return <String, dynamic>{'blacklisted_devices': bans};
        });
        await wsServer.forceDisconnectClient(banIp);
      case 'unban_device':
        final String banId = (body['banId'] ?? '').toString();
        final String banIp = (body['ip'] ?? '').toString();
        await configManager.update((Map<String, dynamic> c) {
          final List<dynamic> bans = List<dynamic>.from(
              c['blacklisted_devices'] is List ? c['blacklisted_devices'] as List : const <dynamic>[]);
          return <String, dynamic>{
            'blacklisted_devices': bans
                .where((Object? b) => b is String
                    ? (b != banIp && b != banId)
                    : (b is Map ? (b['id'] != banId && b['ip'] != banIp) : true))
                .toList(),
          };
        });
      case 'clear_blacklist':
        await configManager.patch(<String, dynamic>{'blacklisted_devices': <dynamic>[]});
      case 'apply_security_profile':
        final String prof = (body['profile'] ?? 'balanced').toString();
        await configManager.applySecurityProfile(prof);
        wsServer.addLog('SECURITY', 'Applied security profile: ${prof.toUpperCase()}.');
      case 'complete_setup':
        await configManager.patch(<String, dynamic>{'setup_completed': true});
      case 'run_diagnostics':
        final List<AdapterSnapshot> adapters =
            await HostInspector.sampleActiveAdapters();
        wsServer.addLog(
          'DIAG',
          'Live Diagnostic: ${adapters.length} active IPv4 NIC(s), WS listener :${wsServer.boundPort} is ${wsServer.isRunning ? "ONLINE" : "OFFLINE"}.',
        );
      case 'panic_disconnect':
        await wsServer.killAllClients();
        wsServer.addLog('ALERT', 'PANIC DISCONNECT executed on Host Daemon.');
      case 'clear_logs':
        wsServer.clearLogs();
      default:
        await _sendJson(
          res,
          <String, dynamic>{'error': 'Unsupported daemon action: $action'},
          statusCode: HttpStatus.badRequest,
        );
        return;
    }

    await _sendJson(res, <String, dynamic>{
      'success': true,
      'daemon': await buildDaemonSnapshot(),
    });
  }

  Future<void> _handleSetupInfo(HttpResponse res) async {
    final Map<String, dynamic> snap = await buildDaemonSnapshot();
    final List<dynamic> adapters = snap['activeAdapters'] as List<dynamic>;
    final Map<String, dynamic> primary = adapters.isNotEmpty
        ? Map<String, dynamic>.from(adapters.first as Map)
        : <String, dynamic>{'name': 'Loopback', 'ipv4': snap['localIp'], 'mac': ''};

    final String localIp = snap['localIp'].toString();
    final int wsPort = snap['port'] as int;
    final String pin = snap['pairingPin'].toString();
    final bool requireTls = snap['requireTls'] == true;
    final bool lanWebReachable = allowLanWeb ||
        bindHost == '0.0.0.0' ||
        bindHost == '::' ||
        bindHost == localIp;
    final String webOrigin = lanWebReachable
        ? 'http://$localIp:$boundPort'
        : 'http://127.0.0.1:$boundPort';
    final String ainetPairUri = HostConfigStore.buildPairingUri(
      hostIp: localIp,
      port: wsPort,
      pin: pin,
      tls: requireTls,
      tlsFingerprint: wsServer.tlsFingerprint,
    );
    final String? webPairUrl = lanWebReachable
        ? '$webOrigin/#pair_ip=$localIp&pair_port=$wsPort&pair_name=${Uri.encodeComponent(snap["hostname"].toString())}${pin.isNotEmpty ? "&pair_pin=$pin" : ""}'
        : null;

    final String tag = 'v$appVersion';
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'setup': <String, dynamic>{
        'hostname': snap['hostname'],
        'osName': snap['osName'],
        'localIp': localIp,
        'daemonPort': wsPort,
        'webPort': boundPort,
        'allowLanWeb': allowLanWeb,
        'lanWebReachable': lanWebReachable,
        'mac': primary['mac'] ?? '',
        'adapterName': primary['name'] ?? 'Loopback',
        'wsUri': snap['wsUri'],
        'pairingPin': pin,
        'daemonOnline': snap['isRunning'],
        'agentVersion': snap['agentVersion'],
        'controlServerVersion': snap['controlServerVersion'],
        'webOrigin': webOrigin,
        'webPairUrl': webPairUrl,
        'mobilePairUrl': webPairUrl ?? ainetPairUri,
        'ainetPairUri': ainetPairUri,
        'exeDownloadUrl': '/releases/$tag/AI_NetController_HostAgent_${tag}_win64.exe',
        'apkDownloadUrl': '/releases/$tag/AI_NetController_${tag}_arm64-v8a.apk',
        'portableZipUrl':
            '/releases/$tag/AI_NetController_HostAgent_${tag}_win64_portable.zip',
        'launcherDownloadUrl': '/api/setup/windows-launcher',
      },
    });
  }

  Future<void> _handleWindowsLauncher(HttpResponse res) async {
    final int wsPort = wsServer.boundPort;
    final List<String> lines = <String>[
      '@echo off',
      'title AI NetController - Unified Host Daemon Launcher',
      'echo AI NetController v$appVersion ($kAppVersionLabel)',
      'set "CST_AGENT_PORT=$wsPort"',
      'cd /d "%~dp0"',
      'netsh advfirewall firewall add rule name="AI NetController Daemon" dir=in action=allow protocol=TCP localport=$wsPort profile=private >nul 2>nul',
      'if not exist "ainet_native.dll" (',
      '    echo [WARN] ainet_native.dll not found alongside ainet_host.exe - streaming/input will run in degraded headless mode.',
      ')',
      'if exist "ainet_host.exe" (',
      '    start "AI NetController Host" "ainet_host.exe"',
      ') else (',
      '    echo [!] Place this script alongside ainet_host.exe.',
      ')',
      'if exist "ainet_host_ui.exe" (',
      '    start "AI NetController Control Panel" "ainet_host_ui.exe"',
      ')',
      'pause',
    ];
    res.statusCode = HttpStatus.ok;
    res.headers.set('Content-Type', 'application/x-bat; charset=utf-8');
    res.headers.set(
      'Content-Disposition',
      'attachment; filename="AI_NetController_OneClick_Setup.bat"',
    );
    res.write(lines.join('\r\n'));
    await res.close();
  }

  Future<void> _handleSettingsPost(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final PersistedUiSettings cur = configManager.readUiSettings();
    final PersistedUiSettings next = PersistedUiSettings(
      isAutoDiscovery: body['isAutoDiscovery'] is bool
          ? body['isAutoDiscovery'] as bool
          : cur.isAutoDiscovery,
      isHitlEnabled: body['isHitlEnabled'] is bool
          ? body['isHitlEnabled'] as bool
          : cur.isHitlEnabled,
      isBiometricEnabled: body['isBiometricEnabled'] is bool
          ? body['isBiometricEnabled'] as bool
          : cur.isBiometricEnabled,
      isCommandConfirmations: body['isCommandConfirmations'] is bool
          ? body['isCommandConfirmations'] as bool
          : cur.isCommandConfirmations,
      isSystemStateAlerts: body['isSystemStateAlerts'] is bool
          ? body['isSystemStateAlerts'] as bool
          : cur.isSystemStateAlerts,
    );
    configManager.writeUiSettings(next);

    final Map<String, dynamic> daemonPatch = <String, dynamic>{};
    if (body['isAutoDiscovery'] is bool) {
      daemonPatch['mdns_enabled'] = next.isAutoDiscovery;
    }
    if (body['isHitlEnabled'] is bool) {
      daemonPatch['require_hitl_approval'] = next.isHitlEnabled;
    }
    if (daemonPatch.isNotEmpty) {
      await configManager.patch(daemonPatch);
    }

    await _sendJson(res, <String, dynamic>{
      'success': true,
      'settings': next.toJson(),
    });
  }

  Future<void> _handleReleasesFileOrRedirect(
    HttpRequest req,
    HttpResponse res,
    String path,
  ) async {
    final String rest = path.substring('/releases/'.length);
    if (releasesDir != null && releasesDir!.existsSync()) {
      final String root = p.canonicalize(releasesDir!.path);
      final String cand = p.canonicalize(p.join(root, rest));
      if (p.isWithin(root, cand) && File(cand).existsSync()) {
        final File f = File(cand);
        final String base = p.basename(cand);
        if (base.endsWith('.exe') ||
            base.endsWith('.apk') ||
            base.endsWith('.zip')) {
          res.headers.set('Content-Disposition', 'attachment; filename="$base"');
          res.headers.set('Content-Type', 'application/octet-stream');
        } else if (base.endsWith('.json')) {
          res.headers.contentType = ContentType.json;
        } else {
          res.headers.contentType = ContentType.text;
        }
        await res.addStream(f.openRead());
        await res.close();
        return;
      }
    }

    final List<String> segs = rest.split('/');
    if (segs.length == 2 &&
        RegExp(r'^v\d+\.\d+\.\d+(?:-[a-zA-Z0-9._-]+)?$').hasMatch(segs[0]) &&
        RegExp(r'^[a-zA-Z0-9._-]+\.(?:exe|apk|zip|txt|json|sig|md|msix)$',
                caseSensitive: false)
            .hasMatch(segs[1]) &&
        !segs[1].contains('..')) {
      final String mirror =
          (req.uri.queryParameters['mirror'] ?? 'github').toLowerCase();
      final String target = mirror == 'gitlab'
          ? 'https://gitlab.com/api/v4/projects/ryu-group7483245%2Fai-netcontroller/packages/generic/ainetcontroller/${Uri.encodeComponent(segs[0])}/${Uri.encodeComponent(segs[1])}'
          : 'https://github.com/SemO2077/AI-NetController/releases/download/${Uri.encodeComponent(segs[0])}/${Uri.encodeComponent(segs[1])}';
      res.statusCode = HttpStatus.found;
      res.headers.set('Location', target);
      await res.close();
      return;
    }

    await _sendJson(
      res,
      <String, dynamic>{'error': 'Release artifact not found'},
      statusCode: HttpStatus.notFound,
    );
  }

  Future<void> _handleReleasesList(HttpResponse res) async {
    final found = selfUpdater.findLocalReleaseManifest();
    String patchNotes = '';
    if (repoRootDir != null) {
      final File pn = File(p.join(repoRootDir!.path, 'PATCH_NOTES.md'));
      if (pn.existsSync()) patchNotes = pn.readAsStringSync();
    }
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'manifest': found?.rawManifest,
      'verification': <String, dynamic>{
        'ed25519Status': found != null ? 'verified' : 'missing',
        'ed25519Reason': found != null
            ? 'Ed25519 signature verified via ainet_core'
            : 'No local signed manifest found',
      },
      'availableVersions': found != null ? <String>[found.manifest.tag] : <String>[],
      'patchNotes': patchNotes,
    });
  }

  Future<void> _handleReleasesLatest(HttpRequest req, HttpResponse res) async {
    final String refresh = (req.uri.queryParameters['refresh'] ?? '').trim().toLowerCase();
    final String force = (req.uri.queryParameters['force'] ?? '').trim().toLowerCase();
    final bool forceRefresh = refresh == '1' || refresh == 'true' || force == 'true';
    final Map<String, dynamic> merged =
        await releaseCatalog.getMergedLatestRelease(forceRemote: forceRefresh);
    await _sendJson(res, merged);
  }

  Future<void> _handleSourceFiles(HttpRequest req, HttpResponse res) async {
    final String requested = (req.uri.queryParameters['path'] ?? '').trim();
    const Map<String, Map<String, String>> whitelist =
        <String, Map<String, String>>{
      'docs/ARCHITECTURE.md': <String, String>{
        'label': 'System Architecture (docs/ARCHITECTURE.md)',
        'language': 'markdown',
      },
      'docs/PROTOCOL.md': <String, String>{
        'label': 'Wire Protocol Specification (docs/PROTOCOL.md)',
        'language': 'markdown',
      },
      'apps/host/daemon/PARITY.md': <String, String>{
        'label': 'Unified Host Daemon Parity Checklist',
        'language': 'markdown',
      },
    };
    if (requested.isEmpty) {
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'files': whitelist.entries
            .map((MapEntry<String, Map<String, String>> e) => <String, dynamic>{
                  'id': e.key,
                  'label': e.value['label'],
                  'language': e.value['language'],
                  'exists': repoRootDir != null &&
                      File(p.join(repoRootDir!.path, e.key)).existsSync(),
                })
            .toList(),
      });
      return;
    }
    final Map<String, String>? meta = whitelist[requested];
    if (meta == null || repoRootDir == null) {
      await _sendJson(
        res,
        <String, dynamic>{
          'error': 'Requested source file is not in export whitelist',
        },
        statusCode: HttpStatus.notFound,
      );
      return;
    }
    final File f = File(p.join(repoRootDir!.path, requested));
    if (!f.existsSync()) {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'Source file not found on disk'},
        statusCode: HttpStatus.notFound,
      );
      return;
    }
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'id': requested,
      'label': meta['label'],
      'language': meta['language'],
      'content': f.readAsStringSync(),
    });
  }

  Map<String, dynamic> _buildUpdateInventoryPayload({
    required bool checkedRemote,
  }) {
    final found = selfUpdater.findLocalReleaseManifest();
    final String latestTag = found?.manifest.tag ?? 'v$appVersion';
    final bool updateAvailable = compareSemver(latestTag, appVersion) > 0;
    final Map<String, dynamic> updateState = selfUpdater.getUpdateStatus();
    final Map<String, dynamic> verification = <String, dynamic>{
      'ed25519Status': found != null ? 'verified' : 'missing',
      'ed25519Reason': found != null
          ? 'Ed25519 signature verified via ainet_core'
          : 'No signed local manifest available',
    };
    final List<Map<String, dynamic>> components = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'cst-host-agent',
        'name': 'AI NetController Unified Host Daemon (ainet_host.exe)',
        'category': 'core_system',
        'engineType': 'host_daemon',
        'currentVersion': 'v$appVersion',
        'latestVersion': latestTag,
        'agentReachable': wsServer.isRunning,
        'protocolVersion': kProtocolVersion,
        'status': updateAvailable ? 'available' : 'up_to_date',
        'ed25519Status': verification['ed25519Status'],
        'ed25519Reason': verification['ed25519Reason'],
        'updateState': updateState,
        'lastChecked': checkedRemote ? 'Just now' : 'Local manifest',
        'artifacts': found?.manifest.artifacts
                .map((ReleaseArtifact a) => a.toJson())
                .toList() ??
            const <dynamic>[],
      },
      <String, dynamic>{
        'id': 'control-server',
        'name': 'Embedded Control Server & Web Console',
        'category': 'core_system',
        'engineType': 'host_daemon',
        'currentVersion': 'v$appVersion',
        'latestVersion': latestTag,
        'status': updateAvailable ? 'available' : 'up_to_date',
        'size': 'Dart AOT Binary',
        'ed25519Status': verification['ed25519Status'],
        'ed25519Reason': verification['ed25519Reason'],
        'lastChecked': checkedRemote ? 'Just now' : 'Local manifest',
      },
    ];

    return <String, dynamic>{
      'components': components,
      'updateState': updateState,
      'latestRelease': <String, dynamic>{
        'tag': latestTag,
        'source': found != null ? 'local' : 'fallback',
        'channel': found?.manifest.channel ?? 'beta',
        'verification': verification,
        'manifest': found?.rawManifest,
        'mirrors': found?.manifest.mirrors ?? <String, String>{},
      },
    };
  }

  Future<void> _handleUpdateStatus(HttpResponse res) async {
    final Map<String, dynamic> inv =
        _buildUpdateInventoryPayload(checkedRemote: false);
    final List<dynamic> comps = inv['components'] as List<dynamic>;
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'controlServerVersion': 'v$appVersion',
      'agentVersion': 'v$appVersion',
      'agentReachable': wsServer.isRunning,
      'agentUpdateState': inv['updateState'],
      'latestRelease': inv['latestRelease'],
      'components': comps,
      'updatesAvailableCount': comps
          .where((Object? c) => c is Map && c['status'] == 'available')
          .length,
      'aiModels': aiHub
          .getAllModelsPublic()
          .map((Map<String, dynamic> m) => m['id'])
          .toList(),
      'status': 'ready',
    });
  }

  Future<void> _handleUpdateCheck(HttpResponse res) async {
    final Map<String, dynamic> merged =
        await releaseCatalog.getMergedLatestRelease(forceRemote: true);
    final String latestTagRaw =
        (merged['latestTag'] ?? 'v$appVersion').toString().trim();
    final String normalizedLatest =
        latestTagRaw.startsWith('v') || latestTagRaw.startsWith('V')
            ? 'v${latestTagRaw.substring(1)}'
            : 'v$latestTagRaw';
    final String normalizedAgent =
        appVersion.startsWith('v') || appVersion.startsWith('V')
            ? 'v${appVersion.substring(1)}'
            : 'v$appVersion';
    final bool updateAvailable = compareSemver(normalizedLatest, normalizedAgent) > 0;
    final Map<String, dynamic> verification = merged['verification'] is Map
        ? Map<String, dynamic>.from(merged['verification'] as Map)
        : <String, dynamic>{'ed25519Status': 'missing'};
    final String ed25519Status =
        (verification['ed25519Status'] ?? 'missing').toString();
    final String releaseNotes = (merged['releaseNotes'] ?? '').toString();

    String sha256 = '';
    final Object? rawManifest = merged['manifest'];
    if (rawManifest is Map && rawManifest['artifacts'] is List) {
      final List<dynamic> arts = rawManifest['artifacts'] as List<dynamic>;
      Map<dynamic, dynamic>? preferred;
      for (final Object? a in arts) {
        if (a is! Map<dynamic, dynamic>) continue;
        final String name = (a['name'] ?? a['filename'] ?? '').toString().toLowerCase();
        if (name.contains('portable.zip') || name.contains('hostagent')) {
          preferred = a;
          if (name.contains('portable.zip')) break;
        }
        preferred ??= a;
      }
      if (preferred != null) {
        sha256 = (preferred['sha256'] ?? preferred['checksum'] ?? '').toString();
      }
    }

    final Map<String, dynamic> updateState = selfUpdater.getUpdateStatus();
    final List<Map<String, dynamic>> components = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'cst-host-agent',
        'name': 'AI NetController Unified Host Daemon (ainet_host.exe)',
        'category': 'core_system',
        'engineType': 'host_daemon',
        'currentVersion': normalizedAgent,
        'latestVersion': normalizedLatest,
        'agentReachable': wsServer.isRunning,
        'protocolVersion': kProtocolVersion,
        'status': updateAvailable ? 'available' : 'up_to_date',
        'ed25519Status': ed25519Status,
        'ed25519Reason': (verification['ed25519Reason'] ?? '').toString(),
        'updateState': updateState,
        'lastChecked': 'Just now',
        'artifacts': rawManifest is Map && rawManifest['artifacts'] is List
            ? rawManifest['artifacts']
            : const <dynamic>[],
      },
      <String, dynamic>{
        'id': 'control-server',
        'name': 'Embedded Control Server & Web Console',
        'category': 'core_system',
        'engineType': 'host_daemon',
        'currentVersion': normalizedAgent,
        'latestVersion': normalizedLatest,
        'status': updateAvailable ? 'available' : 'up_to_date',
        'size': 'Dart AOT Binary',
        'ed25519Status': ed25519Status,
        'ed25519Reason': (verification['ed25519Reason'] ?? '').toString(),
        'lastChecked': 'Just now',
      },
    ];

    await _sendJson(res, <String, dynamic>{
      'success': true,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'agentVersion': normalizedAgent,
      'latestVersion': normalizedLatest,
      'updateAvailable': updateAvailable,
      'sha256': sha256,
      'changelog': releaseNotes,
      'releaseNotes': releaseNotes,
      'ed25519Status': ed25519Status,
      'checkedComponents': components,
      'latestRelease': <String, dynamic>{
        'tag': normalizedLatest,
        'source': merged['source'] ?? 'fallback',
        'fromCache': merged['fromCache'] == true,
        if (merged['remoteCheckError'] != null)
          'remoteCheckError': merged['remoteCheckError'],
        'verification': verification,
        'manifest': rawManifest,
        'mirrors': merged['mirrors'] ?? <String, String>{},
      },
      'agentReachable': wsServer.isRunning,
      'systemInfo': <String, dynamic>{
        'runtime': 'Dart AOT',
        'dartVersion': Platform.version,
        'platform': Platform.operatingSystem,
      },
    });
  }

  bool _isLocalTarget(String hostIp, int? hostPort) {
    final String clean = hostIp.trim().toLowerCase();
    final bool ipIsLocal = clean.isEmpty ||
        clean == '127.0.0.1' ||
        clean == 'localhost' ||
        clean == '::1' ||
        clean == wsServer.localIp.toLowerCase();
    if (!ipIsLocal) return false;
    if (hostPort != null && hostPort != wsServer.boundPort) return false;
    return true;
  }

  static int? _parseTargetPort(Map<String, dynamic> body) {
    final Object? raw = body['hostPort'] ?? body['port'];
    if (raw is num) {
      final int p = raw.toInt();
      if (p >= 1 && p <= 65535) return p;
    }
    return null;
  }

  String _resolveRemoteSecret(Map<String, dynamic> body) {
    final String explicit = (body['secret'] ??
            body['pairingToken'] ??
            body['pairing_token'] ??
            body['token'] ??
            '')
        .toString()
        .trim();
    if (explicit.isNotEmpty) return explicit;
    return _getControlSecret();
  }

  static ({bool? useTls, String? tlsFingerprint}) _parseRemoteTls(
    Map<String, dynamic> body,
  ) {
    final bool? useTls = body['useTls'] is bool
        ? body['useTls'] as bool
        : (body['tls'] is bool ? body['tls'] as bool : null);
    final String? rawPin =
        (body['tlsFingerprint'] ?? body['tls_fingerprint'])?.toString().trim();
    return (
      useTls: useTls,
      tlsFingerprint: (rawPin != null && rawPin.isNotEmpty) ? rawPin : null,
    );
  }

  Future<void> _handleUpdateExecute(HttpRequest req, HttpResponse res) async {
    final Stopwatch sw = Stopwatch()..start();
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final String componentId =
        (body['componentId'] ?? 'cst-host-agent').toString().trim();
    final bool force = body['force'] == true;
    final List<String> logs = <String>[];

    Map<String, dynamic>? rawManifest = body['manifest'] is Map
        ? Map<String, dynamic>.from(body['manifest'] as Map)
        : null;
    String sigB64 =
        (body['signature_b64'] ?? body['signature'] ?? '').toString().trim();

    if (rawManifest == null) {
      final found = selfUpdater.findLocalReleaseManifest();
      if (found != null) {
        rawManifest = found.rawManifest;
        sigB64 = found.signatureB64;
      }
    }

    // Check if targeting remote LAN host(s) via targetHostId / hostIp / targetIp / hosts
    final List<Map<String, dynamic>> remoteTargets = <Map<String, dynamic>>[];
    if (body['hosts'] is List) {
      for (final Object? item in body['hosts'] as List) {
        if (item is Map) {
          remoteTargets.add(Map<String, dynamic>.from(item));
        }
      }
    } else {
      final String rawIp =
          (body['hostIp'] ?? body['targetIp'] ?? '').toString().trim();
      final String rawHostId =
          (body['targetHostId'] ?? body['hostId'] ?? '').toString().trim();
      final int? explicitPort = _parseTargetPort(body);
      final String candidateIp = rawIp.isNotEmpty
          ? rawIp
          : (InternetAddress.tryParse(rawHostId) != null ? rawHostId : '');
      final bool isNamedRemoteHost = rawHostId.isNotEmpty &&
          rawHostId.toLowerCase() != 'local' &&
          rawHostId != Platform.localHostname &&
          rawHostId != 'local-${Platform.localHostname}';

      if (candidateIp.isNotEmpty && !_isLocalTarget(candidateIp, explicitPort)) {
        remoteTargets.add(<String, dynamic>{
          ...body,
          'hostIp': candidateIp,
          'hostPort': explicitPort ?? wsServer.boundPort,
          if (rawHostId.isNotEmpty) 'hostId': rawHostId,
        });
      } else if (isNamedRemoteHost && candidateIp.isEmpty) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'componentId': componentId,
            'updateStatus': 'error',
            'error': 'Remote targetHostId "$rawHostId" requires hostIp for LAN RPC dispatch',
          },
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
    }

    if (rawManifest == null && remoteTargets.isNotEmpty) {
      final Map<String, dynamic> merged =
          await releaseCatalog.getMergedLatestRelease(forceRemote: false);
      if (merged['manifest'] is Map && merged['signatureRawText'] is String) {
        rawManifest = Map<String, dynamic>.from(merged['manifest'] as Map);
        sigB64 = (merged['signatureRawText'] as String).trim();
      }
    }

    if (rawManifest == null) {
      final Map<String, dynamic> inv =
          _buildUpdateInventoryPayload(checkedRemote: false);
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'componentId': componentId,
        'updateStatus': 'up_to_date',
        'agentVersion': 'v$appVersion',
        'latestTag': 'v$appVersion',
        'logs': <String>['No newer signed release manifest found.'],
        'components': inv['components'],
        'durationMs': sw.elapsedMilliseconds,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      return;
    }

    final ReleaseManifest? verified =
        selfUpdater.verifyInlineManifest(rawManifest, sigB64);
    if (verified == null) {
      await _sendJson(
        res,
        <String, dynamic>{
          'success': false,
          'componentId': componentId,
          'updateStatus': 'error',
          'error': 'Ed25519 manifest signature verification failed',
          'logs': <String>['[SECURITY] Ed25519 signature INVALID'],
        },
        statusCode: HttpStatus.badGateway,
      );
      return;
    }

    final String latestVer = verified.version.replaceFirst(RegExp(r'^v'), '');

    if (remoteTargets.isNotEmpty) {
      final ({bool? useTls, String? tlsFingerprint}) bodyTls =
          _parseRemoteTls(body);
      final String bodySecret = _resolveRemoteSecret(body);
      final List<({Map<String, dynamic> result, String log, bool ok, int status})>
          settled = await Future.wait(
        remoteTargets.map((Map<String, dynamic> target) async {
          final String ip =
              (target['hostIp'] ?? target['ip'] ?? '').toString().trim();
          final int targetPort = _parseTargetPort(target) ?? wsServer.boundPort;
          final String hostId =
              (target['hostId'] ?? target['id'] ?? ip).toString();
          if (!isAllowedAgentTargetIp(ip)) {
            return (
              ok: false,
              status: HttpStatus.badRequest,
              log:
                  '[REMOTE $hostId ($ip:$targetPort) ERROR] Disallowed target Host Agent IP',
              result: <String, dynamic>{
                'hostId': hostId,
                'hostIp': ip,
                'ok': false,
                'error': 'Disallowed target Host Agent IP (LAN/loopback only)',
              },
            );
          }
          final ({bool? useTls, String? tlsFingerprint}) tlsOpts =
              _parseRemoteTls(target);
          final String targetSecret = _resolveRemoteSecret(target);
          final String secret = targetSecret.isNotEmpty ? targetSecret : bodySecret;
          final Map<String, dynamic> triggerPayload = <String, dynamic>{
            'action': 'apply',
            'manifest': rawManifest,
            'signature_b64': sigB64,
            if (target['localArtifactPath'] != null)
              'local_artifact_path': target['localArtifactPath'],
            if (body['localArtifactPath'] != null &&
                target['localArtifactPath'] == null)
              'local_artifact_path': body['localArtifactPath'],
            if (target['dryRunNoExit'] == true || body['dryRunNoExit'] == true)
              'dry_run_no_exit': true,
          };
          final RemoteRpcResult<Map<String, dynamic>> rpcRes =
              await remoteRpc.dispatchUpdateTrigger(
            targetIp: ip,
            port: targetPort,
            secret: secret,
            updatePayload: triggerPayload,
            useTls: tlsOpts.useTls ?? bodyTls.useTls,
            tlsFingerprint: tlsOpts.tlsFingerprint ?? bodyTls.tlsFingerprint,
          );
          return (
            ok: rpcRes.ok,
            status: rpcRes.statusCode,
            log: rpcRes.ok
                ? '[REMOTE $hostId ($ip:$targetPort)] Dispatched signed OP_UPDATE_TRIGGER v$latestVer (${rpcRes.data?["event"] ?? "UPDATE_APPLYING"}).'
                : '[REMOTE $hostId ($ip:$targetPort) ERROR] ${rpcRes.error}',
            result: <String, dynamic>{
              'hostId': hostId,
              'hostIp': ip,
              'hostPort': targetPort,
              'ok': rpcRes.ok,
              'offline': rpcRes.offline,
              'requiresHostApproval': rpcRes.requiresHostApproval,
              'response': rpcRes.data,
              if (rpcRes.error != null) 'error': rpcRes.error,
            },
          );
        }),
      );

      final List<Map<String, dynamic>> remoteResults = <Map<String, dynamic>>[];
      bool allOk = true;
      int worstStatus = HttpStatus.ok;
      for (final item in settled) {
        if (!item.ok) {
          allOk = false;
          worstStatus = item.status;
        }
        logs.add(item.log);
        remoteResults.add(item.result);
      }

      final Map<String, dynamic> inv =
          _buildUpdateInventoryPayload(checkedRemote: false);
      await _sendJson(
        res,
        <String, dynamic>{
          'success': allOk,
          'componentId': componentId,
          'relayed': true,
          'updateStatus': allOk ? 'applying' : 'error',
          'latestTag': 'v$latestVer',
          'remoteResults': remoteResults,
          if (!allOk && remoteResults.isNotEmpty)
            'error': remoteResults.firstWhere(
              (Map<String, dynamic> r) => r['ok'] != true,
              orElse: () => const <String, dynamic>{},
            )['error'],
          'logs': logs,
          'components': inv['components'],
          'durationMs': sw.elapsedMilliseconds,
          'timestamp': DateTime.now().toUtc().toIso8601String(),
        },
        statusCode: allOk ? HttpStatus.ok : worstStatus,
      );
      return;
    }

    if (!force && compareSemver(latestVer, appVersion) <= 0) {
      final Map<String, dynamic> inv =
          _buildUpdateInventoryPayload(checkedRemote: false);
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'componentId': componentId,
        'updateStatus': 'up_to_date',
        'agentVersion': 'v$appVersion',
        'latestTag': 'v$latestVer',
        'logs': <String>['Already running v$appVersion (latest v$latestVer).'],
        'components': inv['components'],
        'durationMs': sw.elapsedMilliseconds,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      return;
    }

    try {
      final String? localArt = body['localArtifactPath']?.toString();
      final Map<String, dynamic> staged = await selfUpdater.stageAndPromoteUpdate(
        rawManifest: rawManifest,
        sigB64: sigB64,
        localArtifactFile:
            (localArt != null && localArt.isNotEmpty) ? File(localArt) : null,
      );
      logs.add('Staged and promoted v${staged["version"]} for A/B shim relaunch (exit 42).');
      final Map<String, dynamic> inv =
          _buildUpdateInventoryPayload(checkedRemote: false);
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'componentId': componentId,
        'updateStatus': 'applying',
        'agentVersion': 'v$appVersion',
        'latestTag': 'v$latestVer',
        'updateState': selfUpdater.getUpdateStatus(),
        'exitCode': kExitCodeApplyUpdate,
        'logs': logs,
        'components': inv['components'],
        'durationMs': sw.elapsedMilliseconds,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      if (body['dryRunNoExit'] != true) {
        Timer(const Duration(milliseconds: 150), () {
          unawaited(wsServer.stop());
          wsServer.onRequestExit?.call(kExitCodeApplyUpdate);
        });
      }
    } catch (e) {
      await _sendJson(
        res,
        <String, dynamic>{
          'success': false,
          'componentId': componentId,
          'updateStatus': 'error',
          'error': '$e',
          'logs': logs,
        },
        statusCode: HttpStatus.badGateway,
      );
    }
  }

  Future<void> _handleUpdateAiAnalyze(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final String modelId = (body['model'] ?? 'gemini-2.5-flash').toString();
    final AiModelOption model = aiHub.resolveModel(modelId);
    final String key = aiHub.getApiKeyForProvider(model.provider);
    if (model.provider.requiresApiKey && key.isEmpty) {
      await _sendJson(
        res,
        <String, dynamic>{
          'success': false,
          'error':
              'No AI provider API key or local model is configured for release drift analysis.',
        },
        statusCode: HttpStatus.serviceUnavailable,
      );
      return;
    }
    final Map<String, dynamic> inv =
        _buildUpdateInventoryPayload(checkedRemote: true);
    final List<dynamic> comps = inv['components'] as List<dynamic>;
    try {
      final String text = await aiHub.providerClient.completeChat(
        model: model,
        systemInstruction:
            'You are a concise release engineering and security auditor.',
        messages: <AiChatMessage>[
          AiChatMessage(
            role: 'user',
            content:
                'Analyze these AI NetController v$appVersion component states: ${jsonEncode(comps)}. Provide a concise 3-point summary.',
          ),
        ],
        apiKey: key,
        endpointOverride: aiHub.getEndpointForProvider(model.provider),
        temperature: 0.2,
      );
      final int pending = comps
          .where((Object? c) => c is Map && c['status'] == 'available')
          .length;
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'analysis': text,
        'pendingCount': pending,
        'securityScore': pending == 0 ? 100 : (100 - pending * 10).clamp(70, 100),
        'modelUsed': model.id,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
    } catch (e) {
      await _sendJson(
        res,
        <String, dynamic>{'error': '$e'},
        statusCode: HttpStatus.serviceUnavailable,
      );
    }
  }

  Future<void> _handleWolPost(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final String mac = (body['mac'] ?? '').toString().trim();
    if (mac.isEmpty) {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'MAC address is required'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    final String broadcastIp =
        (body['broadcastIp'] ?? '255.255.255.255').toString().trim();
    final int targetPort =
        body['port'] is num ? (body['port'] as num).toInt() : 9;
    if (targetPort < 1 || targetPort > 65535) {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'Invalid UDP port (must be 1-65535)'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    final String secureOn = (body['secureOn'] ?? '').toString().trim();

    final WolDispatchResult result = await wolBroadcaster.sendWake(
      mac: mac,
      broadcastIp: broadcastIp,
      port: targetPort,
      secureOn: secureOn,
      allowWanBroadcast: Platform.environment['ALLOW_WAN_WOL'] == 'true',
    );
    if (!result.success) {
      await _sendJson(
        res,
        <String, dynamic>{'error': result.error ?? 'WoL dispatch failed'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    wsServer.addLog(
        'INFO', 'Dispatched UDP WoL Magic Packet to $mac via $broadcastIp:$targetPort');
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'mac': mac,
      'broadcastIp': broadcastIp,
      'port': targetPort,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Future<void> _handleWolSchedulesPost(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    if (body['schedules'] is! List) {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'schedules array is required'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    final List<WolSchedule> schedules = <WolSchedule>[];
    for (final Object? item in (body['schedules'] as List).take(50)) {
      if (item is Map) {
        schedules.add(WolSchedule.fromJson(item));
      }
    }
    wolScheduleEngine.saveSchedules(schedules);
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'schedules': schedules.map((WolSchedule s) => s.toJson()).toList(),
    });
  }

  Future<void> _handleHostsScan(HttpResponse res) async {
    final List<Map<String, dynamic>> discovered = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'local-${Platform.localHostname}',
        'name': Platform.localHostname,
        'ip': wsServer.localIp,
        'port': wsServer.boundPort,
        'status': 'online',
        'version': appVersion,
        'tls': wsServer.tlsActive,
        'os': Platform.operatingSystem,
        'isLocal': true,
      },
    ];

    // Send a quick UDP broadcast probe on 8766 to find LAN peers
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock.broadcastEnabled = true;
      final List<int> probe = ascii.encode(kDiscoveryProtocolToken);
      sock.send(probe, InternetAddress('255.255.255.255'), kDefaultDiscoveryUdpPort);

      final Set<String> seenIps = <String>{wsServer.localIp, '127.0.0.1'};
      final Completer<void> done = Completer<void>();
      final Timer timer = Timer(const Duration(milliseconds: 350), () {
        if (!done.isCompleted) done.complete();
      });
      final StreamSubscription<RawSocketEvent> sub = sock.listen((RawSocketEvent ev) {
        if (ev != RawSocketEvent.read) return;
        Datagram? dg;
        while ((dg = sock!.receive()) != null) {
          final String ip = dg!.address.address;
          if (!seenIps.add(ip)) continue;
          try {
            final Object? obj = jsonDecode(utf8.decode(dg.data));
            if (obj is Map && obj['protocol'] == kDiscoveryProtocolToken) {
              discovered.add(<String, dynamic>{
                'id': 'lan-$ip',
                'name': (obj['hostname'] ?? ip).toString(),
                'ip': ip,
                'port': obj['ws_port'] ?? 8765,
                'status': 'online',
                'version': (obj['version'] ?? '').toString(),
                'tls': obj['tls'] == true,
                'os': (obj['os'] ?? '').toString(),
                'isLocal': false,
              });
            }
          } catch (_) {}
        }
      });
      await done.future;
      timer.cancel();
      await sub.cancel();
    } catch (_) {
    } finally {
      sock?.close();
    }

    await _sendJson(res, <String, dynamic>{
      'success': true,
      'count': discovered.length,
      'hosts': discovered,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
  }

  String _issueCommandConfirmation(String command, String targetIp) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    _pendingCmdConfirms.removeWhere(
        (String _, ({String command, String targetIp, int expiresAtMs}) v) =>
            nowMs >= v.expiresAtMs);
    final StringBuffer sb = StringBuffer();
    for (int i = 0; i < 16; i++) {
      sb.write(_rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    final String id = sb.toString();
    _pendingCmdConfirms[id] = (
      command: command,
      targetIp: targetIp,
      expiresAtMs: nowMs + 120000,
    );
    return id;
  }

  bool _consumeCommandConfirmation(
    String? confirmationId,
    String command,
    String targetIp,
  ) {
    if (confirmationId == null || confirmationId.isEmpty) return false;
    final ({String command, String targetIp, int expiresAtMs})? rec =
        _pendingCmdConfirms.remove(confirmationId);
    if (rec == null) return false;
    if (DateTime.now().millisecondsSinceEpoch >= rec.expiresAtMs) return false;
    return rec.command == command && rec.targetIp == targetIp;
  }

  Future<void> _handleCommandExecute(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final String command = (body['command'] ?? '').toString().trim();
    final String targetIp = (body['hostIp'] ?? '127.0.0.1').toString().trim();
    final int? targetPort = _parseTargetPort(body);
    final String? hostId = body['hostId']?.toString();
    final String? confirmationId = body['confirmationId']?.toString();

    if (!isAllowedAgentTargetIp(targetIp)) {
      await _sendJson(
        res,
        <String, dynamic>{
          'error': 'Invalid or disallowed target host IP (LAN/loopback only)',
        },
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    final bool preConfirmed =
        _consumeCommandConfirmation(confirmationId, command, targetIp);

    if (!_isLocalTarget(targetIp, targetPort)) {
      final FirewallInspectionResult fw =
          CommandAstFirewall.inspectAndSanitize(command);
      if (!fw.isAllowed || fw.riskLevel == CommandRiskLevel.blocked) {
        await _sendJson(
          res,
          <String, dynamic>{
            'error': fw.reason,
            'blocked': true,
            'riskLevel': 'CRITICAL',
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }
      if (fw.riskLevel == CommandRiskLevel.requiresBiometric && !preConfirmed) {
        final String cid = _issueCommandConfirmation(command, targetIp);
        await _sendJson(
          res,
          <String, dynamic>{
            'error': fw.reason,
            'requiresConfirmation': true,
            'confirmationId': cid,
            'riskLevel': 'HIGH',
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }

      final ({bool? useTls, String? tlsFingerprint}) tlsOpts = _parseRemoteTls(body);
      final RemoteRpcResult<Map<String, dynamic>> rpcRes =
          await remoteRpc.executeShell(
        targetIp: targetIp,
        port: targetPort ?? wsServer.boundPort,
        secret: _resolveRemoteSecret(body),
        command: fw.normalizedCommand,
        useTls: tlsOpts.useTls,
        tlsFingerprint: tlsOpts.tlsFingerprint,
      );

      if (rpcRes.requiresHostApproval) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'requiresHostApproval': true,
            'error': rpcRes.error ?? 'Host Agent requires local desktop approval.',
            'approval': rpcRes.approvalPayload,
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }

      if (!rpcRes.ok && rpcRes.data == null) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'offline': rpcRes.offline,
            'error': rpcRes.error ?? 'Target Host Agent daemon is offline',
            'hostId': hostId,
            'viaAgent': true,
          },
          statusCode: rpcRes.statusCode,
        );
        return;
      }

      await _sendJson(res, <String, dynamic>{
        'success': rpcRes.ok,
        'output': (rpcRes.data?['output'] ?? '').toString(),
        'exitCode': rpcRes.data?['exit_code'] ?? (rpcRes.ok ? 0 : -1),
        'durationMs': rpcRes.data?['execution_time_ms'] ?? 0,
        'hostId': hostId,
        'targetIp': targetIp,
        'viaAgent': true,
        'relayed': true,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      return;
    }

    final result = await wsServer.executeLocalCommand(
      command,
      preConfirmed: preConfirmed,
    );

    if (result.blocked) {
      await _sendJson(
        res,
        <String, dynamic>{
          'error': result.reason ?? 'Command blocked by AST Security Firewall',
          'blocked': true,
          'riskLevel': result.riskLevel,
        },
        statusCode: HttpStatus.forbidden,
      );
      return;
    }

    if (result.requiresHitl) {
      final String cid = _issueCommandConfirmation(command, targetIp);
      await _sendJson(
        res,
        <String, dynamic>{
          'error': result.reason ??
              'High-risk command requires Human-in-the-Loop confirmation token',
          'requiresConfirmation': true,
          'confirmationId': cid,
          'riskLevel': result.riskLevel,
        },
        statusCode: HttpStatus.forbidden,
      );
      return;
    }

    await _sendJson(res, <String, dynamic>{
      'success': result.ok,
      'output': result.output,
      'exitCode': result.exitCode,
      'durationMs': result.durationMs,
      'hostId': hostId,
      'viaAgent': true,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Future<void> _handlePcControlExecute(HttpRequest req, HttpResponse res) async {
    final Stopwatch sw = Stopwatch()..start();
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final String type = (body['type'] ?? '').toString().trim().toLowerCase();
    if (type.isEmpty) {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'Action type is required'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    final String targetIp = (body['hostIp'] ?? '127.0.0.1').toString().trim();
    final int? targetPort = _parseTargetPort(body);
    if (!isAllowedAgentTargetIp(targetIp)) {
      await _sendJson(
        res,
        <String, dynamic>{
          'success': false,
          'actionType': type,
          'summary': 'Blocked target IP: only loopback or RFC1918 LAN addresses are permitted.',
        },
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    final String target =
        (body['target'] ?? body['hostIp'] ?? Platform.localHostname).toString();
    final bool isRemote = !_isLocalTarget(targetIp, targetPort);

    if (type == 'shell_exec' || type == 'terminal_command') {
      final String cmd = (body['command'] ?? '').toString().trim();
      final bool preConfirmed = _consumeCommandConfirmation(
        body['confirmationId']?.toString(),
        cmd,
        targetIp,
      );
      if (isRemote) {
        final FirewallInspectionResult fw =
            CommandAstFirewall.inspectAndSanitize(cmd);
        if (!fw.isAllowed || fw.riskLevel == CommandRiskLevel.blocked) {
          await _sendJson(
            res,
            <String, dynamic>{
              'success': false,
              'actionType': type,
              'target': target,
              'blocked': true,
              'summary': fw.reason,
              'daemon': await buildDaemonSnapshot(),
            },
            statusCode: HttpStatus.forbidden,
          );
          return;
        }
        if (fw.riskLevel == CommandRiskLevel.requiresBiometric && !preConfirmed) {
          final String cid = _issueCommandConfirmation(cmd, targetIp);
          await _sendJson(
            res,
            <String, dynamic>{
              'success': false,
              'actionType': type,
              'target': target,
              'requiresConfirmation': true,
              'confirmationId': cid,
              'summary': fw.reason,
              'daemon': await buildDaemonSnapshot(),
            },
            statusCode: HttpStatus.forbidden,
          );
          return;
        }
        final ({bool? useTls, String? tlsFingerprint}) tlsOpts = _parseRemoteTls(body);
        final RemoteRpcResult<Map<String, dynamic>> rpcRes =
            await remoteRpc.executeShell(
          targetIp: targetIp,
          port: targetPort ?? wsServer.boundPort,
          secret: _resolveRemoteSecret(body),
          command: fw.normalizedCommand,
          useTls: tlsOpts.useTls,
          tlsFingerprint: tlsOpts.tlsFingerprint,
        );
        if (rpcRes.requiresHostApproval || (!rpcRes.ok && rpcRes.data == null)) {
          await _sendJson(
            res,
            <String, dynamic>{
              'success': false,
              'actionType': type,
              'target': target,
              'offline': rpcRes.offline,
              'requiresHostApproval': rpcRes.requiresHostApproval,
              'summary': rpcRes.error ?? 'Remote command execution failed',
              'daemon': await buildDaemonSnapshot(),
            },
            statusCode: rpcRes.statusCode,
          );
          return;
        }
        await _sendJson(res, <String, dynamic>{
          'success': rpcRes.ok,
          'actionType': type,
          'target': target,
          'relayed': true,
          'opcode': '0x04 (SHELL_EXEC)',
          'summary': 'Executed command on $target ($targetIp)',
          'output': (rpcRes.data?['output'] ?? '').toString(),
          'durationMs': sw.elapsedMilliseconds,
          'timestamp': DateTime.now().toUtc().toIso8601String(),
          'daemon': await buildDaemonSnapshot(),
        });
        return;
      }

      final execRes =
          await wsServer.executeLocalCommand(cmd, preConfirmed: preConfirmed);
      if (execRes.blocked || execRes.requiresHitl) {
        final String? confirmationId = execRes.requiresHitl
            ? _issueCommandConfirmation(cmd, targetIp)
            : null;
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'actionType': type,
            'target': target,
            'blocked': execRes.blocked,
            'requiresConfirmation': execRes.requiresHitl,
            if (confirmationId != null) 'confirmationId': confirmationId,
            'summary': execRes.reason ?? 'Command blocked or requires HITL',
            'daemon': await buildDaemonSnapshot(),
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }
      await _sendJson(res, <String, dynamic>{
        'success': execRes.ok,
        'actionType': type,
        'target': target,
        'summary': 'Executed command on $target',
        'output': execRes.output,
        'durationMs': sw.elapsedMilliseconds,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'daemon': await buildDaemonSnapshot(),
      });
      return;
    }

    if (type == 'wol') {
      final String mac = (body['mac'] ?? '').toString().trim();
      final WolDispatchResult wolRes = await wolBroadcaster.sendWake(mac: mac);
      await _sendJson(
        res,
        <String, dynamic>{
          'success': wolRes.success,
          'actionType': type,
          'target': target,
          'summary': wolRes.success
              ? 'Dispatched WoL packet to $mac'
              : (wolRes.error ?? 'WoL failed'),
          'durationMs': sw.elapsedMilliseconds,
          'timestamp': DateTime.now().toUtc().toIso8601String(),
          'daemon': await buildDaemonSnapshot(),
        },
        statusCode: wolRes.success ? HttpStatus.ok : HttpStatus.badRequest,
      );
      return;
    }

    if (type == 'screen_capture') {
      if (isRemote) {
        final ({bool? useTls, String? tlsFingerprint}) tlsOpts = _parseRemoteTls(body);
        final RemoteRpcResult<Map<String, dynamic>> rpcRes =
            await remoteRpc.sendAiControl(
          targetIp: targetIp,
          port: targetPort ?? wsServer.boundPort,
          secret: _resolveRemoteSecret(body),
          payload: const <String, dynamic>{'action': 'capture_snapshot'},
          useTls: tlsOpts.useTls,
          tlsFingerprint: tlsOpts.tlsFingerprint,
        );
        await _sendJson(
          res,
          <String, dynamic>{
            'success': rpcRes.ok && rpcRes.data?['image_base64'] != null,
            'actionType': type,
            'target': target,
            'relayed': true,
            'imageBase64': rpcRes.data?['image_base64'],
            if (!rpcRes.ok) 'summary': rpcRes.error,
            'durationMs': sw.elapsedMilliseconds,
            'timestamp': DateTime.now().toUtc().toIso8601String(),
            'daemon': await buildDaemonSnapshot(),
          },
          statusCode: rpcRes.ok ? HttpStatus.ok : rpcRes.statusCode,
        );
        return;
      }
      final Uint8List? snap = await wsServer.captureSnapshotJpeg();
      await _sendJson(res, <String, dynamic>{
        'success': snap != null,
        'actionType': type,
        'target': target,
        'imageBase64': snap != null ? base64Encode(snap) : null,
        'durationMs': sw.elapsedMilliseconds,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'daemon': await buildDaemonSnapshot(),
      });
      return;
    }

    if (const <String>{
      'mouse_click',
      'mouse_move',
      'mouse_double_click',
      'mouse_scroll',
      'keyboard_type',
      'type_text',
      'keyboard_hotkey',
      'key_combo',
      'media_control',
      'lock_pc',
      'lock',
    }.contains(type)) {
      if (isRemote) {
        final ({bool? useTls, String? tlsFingerprint}) tlsOpts = _parseRemoteTls(body);
        final RemoteRpcResult<Map<String, dynamic>> rpcRes =
            await remoteRpc.sendPcControl(
          targetIp: targetIp,
          port: targetPort ?? wsServer.boundPort,
          secret: _resolveRemoteSecret(body),
          actionPayload: body,
          useTls: tlsOpts.useTls,
          tlsFingerprint: tlsOpts.tlsFingerprint,
        );
        if (!rpcRes.ok) {
          await _sendJson(
            res,
            <String, dynamic>{
              'success': false,
              'actionType': type,
              'target': target,
              'offline': rpcRes.offline,
              'summary': rpcRes.error ?? 'Remote Host Agent offline',
              'daemon': await buildDaemonSnapshot(),
            },
            statusCode: rpcRes.statusCode,
          );
          return;
        }
        await _sendJson(res, <String, dynamic>{
          'success': true,
          'actionType': type,
          'target': target,
          'relayed': true,
          'opcode': rpcRes.data?['opcode'],
          'summary': 'Delivered $type event to $target ($targetIp)',
          'output': 'Dispatched over encrypted AEAD WS to $targetIp:${targetPort ?? wsServer.boundPort}',
          'durationMs': sw.elapsedMilliseconds,
          'timestamp': DateTime.now().toUtc().toIso8601String(),
          'daemon': await buildDaemonSnapshot(),
        });
        return;
      }

      if (configManager.viewOnlyMode) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'actionType': type,
            'target': target,
            'summary': 'Input blocked while View-Only Mode is active',
            'daemon': await buildDaemonSnapshot(),
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }
      wsServer.executeLocalInput(body);
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'actionType': type,
        'target': target,
        'summary': 'Delivered $type event to $target',
        'output': 'Dispatched locally via NativeApi',
        'durationMs': sw.elapsedMilliseconds,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'daemon': await buildDaemonSnapshot(),
      });
      return;
    }

    await _sendJson(
      res,
      <String, dynamic>{
        'success': false,
        'actionType': type,
        'target': target,
        'summary': 'Unsupported PC control action: $type',
        'daemon': await buildDaemonSnapshot(),
      },
      statusCode: HttpStatus.badRequest,
    );
  }

  Future<HostAiMemory> _updateMemoryFromBody(
    String hostId,
    Map<String, dynamic> body,
  ) async {
    final String op = (body['op'] ?? '').toString().toLowerCase();
    if (op == 'add_fact' && body['fact'] is String) {
      return memoryStore.addFact(hostId, body['fact'] as String);
    }
    if (op == 'remove_fact' && body['needle'] is String) {
      return memoryStore.removeFact(hostId, body['needle'] as String);
    }
    if (op == 'clear_default' && body['category'] is String) {
      return memoryStore.clearDefaultApp(hostId, body['category'] as String);
    }
    if (op == 'set_default' &&
        body['category'] is String &&
        body['app'] is Map) {
      return memoryStore.setDefaultApp(
        hostId,
        body['category'] as String,
        AppCandidate.fromJson(Map<String, dynamic>.from(body['app'] as Map)),
      );
    }

    List<String> sanitize(Object? raw) {
      if (raw is! List) return const <String>[];
      return raw
          .map((Object? e) => (e ?? '').toString().trim())
          .where((String s) => s.isNotEmpty && s.length <= 500)
          .take(200)
          .toList();
    }

    return memoryStore.mutateHostMemory(hostId, (HostAiMemory prev) {
      List<String> nextPersistent = prev.facts;
      List<String> nextSession = prev.session;
      if (body['type'] == 'persistent' && body['instructions'] is List) {
        nextPersistent = sanitize(body['instructions']);
      } else if (body['type'] == 'session' && body['instructions'] is List) {
        nextSession = sanitize(body['instructions']);
      } else {
        if (body['persistent'] is List) {
          nextPersistent = sanitize(body['persistent']);
        }
        if (body['session'] is List) {
          nextSession = sanitize(body['session']);
        }
      }
      return prev.copyWith(facts: nextPersistent, session: nextSession);
    });
  }

  Future<void> _handleAiDiscoverApps(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final Map<String, dynamic>? host = body['host'] is Map
        ? Map<String, dynamic>.from(body['host'] as Map)
        : null;
    final String hostId = (host?['id'] ?? Platform.localHostname).toString().trim();
    if (!_isValidHostId(hostId)) {
      await _sendJson(
        res,
        <String, dynamic>{'success': false, 'error': 'Invalid host id'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    final List<AppCandidate> apps = HostInspector.discoverInstalledApps(
      category: body['category']?.toString(),
    );
    final HostAiMemory mem = await memoryStore.getHostMemory(hostId);
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'apps': apps.map((AppCandidate a) => a.toJson()).toList(),
      'defaults': mem.defaults.map(
        (String k, AppCandidate v) => MapEntry<String, dynamic>(k, v.toJson()),
      ),
    });
  }

  Future<void> _handleAiCaptureScreen(HttpRequest req, HttpResponse res) async {
    final Uint8List? snap = await wsServer.captureSnapshotJpeg();
    final List<Map<String, dynamic>> images = snap != null
        ? <Map<String, dynamic>>[
            <String, dynamic>{
              'hostId': Platform.localHostname,
              'mime': 'image/jpeg',
              'base64': base64Encode(snap),
            },
          ]
        : <Map<String, dynamic>>[];
    await _sendJson(res, <String, dynamic>{
      'success': images.isNotEmpty,
      'images': images,
      'results': <Map<String, dynamic>>[
        <String, dynamic>{
          'status': snap != null ? 'success' : 'error',
          'hostId': Platform.localHostname,
        },
      ],
    });
  }

  Future<void> _handleAiHealthAudit(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic> health = HostInspector.collectHealthSnapshot(
      uptimeSec: wsServer.uptimeSec,
      captureFps: wsServer.captureFps,
      connectedClients: wsServer.authenticatedSessions.length,
    );
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'results': <Map<String, dynamic>>[
        <String, dynamic>{
          'status': 'success',
          'hostId': Platform.localHostname,
          'health': health,
        },
      ],
    });
  }

  Future<void> _handleAiClipboardRelay(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    if (!configManager.clipboardSyncAllowed) {
      await _sendJson(
        res,
        <String, dynamic>{
          'success': false,
          'error': 'Clipboard sync is disabled by host security policy',
        },
        statusCode: HttpStatus.forbidden,
      );
      return;
    }
    String clipText = body['text'] is String ? body['text'] as String : '';
    if (clipText.isEmpty) {
      clipText = nativeApi.clipboardGet()?.text ?? '';
    } else {
      nativeApi.clipboardSet(clipText);
    }
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'text': clipText,
      'results': <Map<String, dynamic>>[
        <String, dynamic>{'status': 'success', 'chars': clipText.length},
      ],
    });
  }

  Future<AiToolExecutionResult> _executeAiTool(
    String hostId,
    AiToolCall call,
  ) async {
    switch (call.tool) {
      case 'host_health':
        final Map<String, dynamic> h = HostInspector.collectHealthSnapshot(
          uptimeSec: wsServer.uptimeSec,
          captureFps: wsServer.captureFps,
          connectedClients: wsServer.authenticatedSessions.length,
        );
        return AiToolExecutionResult(
          tool: call.tool,
          status: 'success',
          summary: 'Host health snapshot collected',
          output: jsonEncode(h),
        );
      case 'discover_apps':
        final List<AppCandidate> apps = HostInspector.discoverInstalledApps(
          category: call.args['category']?.toString(),
        );
        return AiToolExecutionResult(
          tool: call.tool,
          status: 'success',
          summary: 'Discovered ${apps.length} installed apps',
          output: jsonEncode(apps.map((AppCandidate a) => a.toJson()).toList()),
        );
      case 'clipboard_read':
        if (!configManager.clipboardSyncAllowed) {
          return AiToolExecutionResult(
            tool: call.tool,
            status: 'blocked',
            summary: 'Clipboard sync is disabled by host security policy',
          );
        }
        final String text = nativeApi.clipboardGet()?.text ?? '';
        return AiToolExecutionResult(
          tool: call.tool,
          status: 'success',
          summary: 'Read ${text.length} chars from clipboard',
          output: text,
        );
      case 'clipboard_write':
        if (configManager.viewOnlyMode) {
          return AiToolExecutionResult(
            tool: call.tool,
            status: 'blocked',
            summary: 'Clipboard write blocked in View-Only Mode',
          );
        }
        if (!configManager.clipboardSyncAllowed) {
          return AiToolExecutionResult(
            tool: call.tool,
            status: 'blocked',
            summary: 'Clipboard sync is disabled by host security policy',
          );
        }
        final String text = (call.args['text'] ?? '').toString();
        nativeApi.clipboardSet(text);
        return AiToolExecutionResult(
          tool: call.tool,
          status: 'success',
          summary: 'Updated host clipboard (${text.length} chars)',
        );
      case 'shell_exec':
        if (configManager.viewOnlyMode) {
          return AiToolExecutionResult(
            tool: call.tool,
            status: 'blocked',
            summary: 'Command execution blocked in View-Only Mode',
          );
        }
        final String cmd = (call.args['command'] ?? '').toString();
        final r = await wsServer.executeLocalCommand(cmd, preConfirmed: false);
        return AiToolExecutionResult(
          tool: call.tool,
          status: r.ok ? 'success' : (r.blocked ? 'blocked' : 'error'),
          summary: r.ok ? 'Command succeeded' : (r.reason ?? 'Command failed'),
          output: r.output,
        );
      case 'wake_host':
        final String mac = (call.args['mac'] ?? '').toString();
        final WolDispatchResult wr = await wolBroadcaster.sendWake(mac: mac);
        return AiToolExecutionResult(
          tool: call.tool,
          status: wr.success ? 'success' : 'error',
          summary: wr.success ? 'Sent WoL packet to $mac' : (wr.error ?? 'WoL failed'),
        );
      default:
        return AiToolExecutionResult(
          tool: call.tool,
          status: 'error',
          summary: 'Unsupported tool: ${call.tool}',
        );
    }
  }

  Future<void> _handleAiChat(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    if (body['messages'] is! List || (body['messages'] as List).isEmpty) {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'messages array is required'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    final List<AiChatMessage> msgs = <AiChatMessage>[];
    for (final Object? m in body['messages'] as List) {
      if (m is Map) {
        msgs.add(AiChatMessage(
          role: m['role'] == 'assistant' || m['role'] == 'model'
              ? 'assistant'
              : 'user',
          content: (m['content'] ?? '').toString(),
        ));
      }
    }

    final String autonomyStr = (body['autonomy'] ?? 'smart_auto').toString();
    final AutonomyMode mode = autonomyStr == 'full_auto'
        ? AutonomyMode.fullAuto
        : (autonomyStr == 'ask_always'
            ? AutonomyMode.askAlways
            : AutonomyMode.smartAuto);

    try {
      final AiOrchestratorResponse out = await aiHub.runAgenticChat(
        messages: msgs,
        modelId: (body['model'] ?? 'gemini-2.5-flash').toString(),
        targetHostIds: body['selectedHostIds'] is List
            ? (body['selectedHostIds'] as List)
                .map((Object? e) => e.toString())
                .toList()
            : <String>[Platform.localHostname],
        autonomyMode: mode,
        toolExecutor: _executeAiTool,
        systemInstruction:
            'You are AI NetController Companion controlling host ${Platform.localHostname}.',
      );
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'reply': out.reply,
        'stepsUsed': out.stepsExecuted,
        'executedTools': out.executedResults
            .map((AiToolExecutionResult r) => <String, dynamic>{
                  'tool': r.tool,
                  'status': r.status,
                  'summary': r.summary,
                  'output': r.output,
                })
            .toList(),
        'pendingApprovals': out.pendingConfirmations
            .map((AiToolCall c) => <String, dynamic>{
                  'tool': c.tool,
                  'args': c.args,
                })
            .toList(),
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
    } catch (e) {
      await _sendJson(
        res,
        <String, dynamic>{'success': false, 'error': '$e'},
        statusCode: HttpStatus.serviceUnavailable,
      );
    }
  }

  Future<void> _handleAiExecutePlan(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final String tool = (body['tool'] ?? '').toString().trim();
    if (tool.isEmpty) {
      await _sendJson(
        res,
        <String, dynamic>{'success': false, 'error': 'tool is required'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    final Map<String, dynamic> args = body['args'] is Map
        ? Map<String, dynamic>.from(body['args'] as Map)
        : <String, dynamic>{};
    final AiToolExecutionResult r = await _executeAiTool(
      Platform.localHostname,
      AiToolCall(tool: tool, args: args),
    );
    await _sendJson(res, <String, dynamic>{
      'success': r.status == 'success',
      'results': <Map<String, dynamic>>[
        <String, dynamic>{
          'tool': r.tool,
          'status': r.status,
          'summary': r.summary,
          'output': r.output,
        },
      ],
    });
  }

  Future<void> _handleAiResolveChoice(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    final Map<String, dynamic>? host = body['host'] is Map
        ? Map<String, dynamic>.from(body['host'] as Map)
        : null;
    final Map<String, dynamic>? app = body['app'] is Map
        ? Map<String, dynamic>.from(body['app'] as Map)
        : null;
    final String category =
        (body['category'] ?? 'browser').toString().trim().toLowerCase();
    final String hostId = (host?['id'] ?? Platform.localHostname).toString().trim();
    if (app == null || (app['id'] ?? '').toString().isEmpty) {
      await _sendJson(
        res,
        <String, dynamic>{'success': false, 'error': 'selected app is required'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    final AppCandidate cand = AppCandidate.fromJson(app);
    if (cand.executable.isNotEmpty) {
      if (configManager.viewOnlyMode) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'error': 'Host is in View-Only Mode',
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }
      final List<AppCandidate> installed = HostInspector.discoverInstalledApps();
      final String wantId = cand.id.trim().toLowerCase();
      final String wantExe = p.canonicalize(cand.executable).toLowerCase();
      AppCandidate? verified;
      for (final AppCandidate d in installed) {
        if (d.id.toLowerCase() == wantId ||
            p.canonicalize(d.executable).toLowerCase() == wantExe) {
          verified = d;
          break;
        }
      }
      if (verified == null) {
        await _sendJson(
          res,
          <String, dynamic>{
            'success': false,
            'error': 'Executable is not in discovered installed applications',
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }
      if (body['remember'] != false && _isValidHostId(hostId)) {
        await memoryStore.setDefaultApp(hostId, category, verified);
      }
      nativeApi.spawnDetached(verified.executable);
      await _sendJson(res, <String, dynamic>{
        'success': true,
        'result': <String, dynamic>{
          'status': 'success',
          'app': verified.toJson(),
        },
      });
      return;
    }
    if (body['remember'] != false && _isValidHostId(hostId)) {
      await memoryStore.setDefaultApp(hostId, category, cand);
    }
    await _sendJson(res, <String, dynamic>{
      'success': true,
      'result': <String, dynamic>{'status': 'success', 'app': cand.toJson()},
    });
  }

  Future<void> _handleAiWakeAndRetry(HttpRequest req, HttpResponse res) async {
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    if (body['hosts'] is! List || (body['hosts'] as List).isEmpty) {
      await _sendJson(
        res,
        <String, dynamic>{'success': false, 'error': 'hosts array required'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    final bool waitOnline = body['waitOnline'] != false;
    final String retryTool =
        (body['retryTool'] ?? body['retryAction'] ?? '').toString().trim();
    final Map<String, dynamic> retryArgs = body['retryArgs'] is Map
        ? Map<String, dynamic>.from(body['retryArgs'] as Map)
        : <String, dynamic>{};
    final int timeoutMs = body['timeoutMs'] is num
        ? (body['timeoutMs'] as num).toInt().clamp(50, 30000)
        : wolWaitTimeout.inMilliseconds;
    final Duration pollInterval = body['pollIntervalMs'] is num
        ? Duration(milliseconds: (body['pollIntervalMs'] as num).toInt().clamp(10, 5000))
        : wolPollInterval;

    final List<Map<String, dynamic>> hostMaps = (body['hosts'] as List)
        .whereType<Map<dynamic, dynamic>>()
        .map((Map<dynamic, dynamic> rawHost) => Map<String, dynamic>.from(rawHost))
        .toList();

    final List<({Map<String, dynamic> wakeResult, Map<String, dynamic>? onlineTarget, bool woke})>
        wakeSettled = await Future.wait(
      hostMaps.map((Map<String, dynamic> h) async {
        final String mac = (h['mac'] ?? '').toString().trim();
        final String hostId = (h['id'] ?? h['hostId'] ?? mac).toString();
        if (mac.isEmpty) {
          return (
            woke: false,
            onlineTarget: null,
            wakeResult: <String, dynamic>{
              'hostId': hostId,
              'status': 'error',
              'online': false,
              'summary': 'MAC address missing',
            },
          );
        }

        final String broadcastIp =
            (h['broadcastIp'] ?? '255.255.255.255').toString().trim();
        final int wolPort = h['wolPort'] is num ? (h['wolPort'] as num).toInt() : 9;
        final String secureOn = (h['secureOn'] ?? '').toString().trim();

        final WolDispatchResult r = await wolBroadcaster.sendWake(
          mac: mac,
          broadcastIp: broadcastIp,
          port: wolPort,
          secureOn: secureOn,
        );

        final String targetIp = (h['ip'] ?? h['hostIp'] ?? '').toString().trim();
        final int probePort = _parseTargetPort(h) ?? wsServer.boundPort;
        bool online = false;
        int? rttMs;
        Map<String, dynamic>? onlineTarget;

        if (r.success && waitOnline && targetIp.isNotEmpty) {
          if (!isAllowedAgentTargetIp(targetIp)) {
            return (
              woke: r.success,
              onlineTarget: null,
              wakeResult: <String, dynamic>{
                'hostId': hostId,
                'status': 'error',
                'online': false,
                'summary': 'Target IP $targetIp rejected by SSRF guard',
              },
            );
          }
          final int deadlineMs = DateTime.now().millisecondsSinceEpoch + timeoutMs;
          while (true) {
            final ({bool open, int rttMs}) probe = await remoteRpc.probeTcpPort(
              targetIp,
              probePort,
              timeout: Duration(
                milliseconds: timeoutMs.clamp(50, 1000),
              ),
            );
            if (probe.open) {
              online = true;
              rttMs = probe.rttMs;
              break;
            }
            if (DateTime.now().millisecondsSinceEpoch >= deadlineMs) break;
            await Future<void>.delayed(pollInterval);
          }
          if (online) {
            wsServer.addLog(
              'INFO',
              'WoL target $hostId ($targetIp:$probePort) came online (${rttMs}ms).',
            );
            onlineTarget = <String, dynamic>{
              ...h,
              'id': hostId,
              'ip': targetIp,
              'port': probePort,
            };
          }
        } else if (r.success && targetIp.isEmpty) {
          onlineTarget = <String, dynamic>{...h, 'id': hostId};
        }

        return (
          woke: r.success,
          onlineTarget: onlineTarget,
          wakeResult: <String, dynamic>{
            'hostId': hostId,
            'status': r.success ? 'success' : 'error',
            'online': online,
            if (rttMs != null) 'rttMs': rttMs,
            'summary': !r.success
                ? (r.error ?? 'WoL failed')
                : (targetIp.isEmpty || !waitOnline)
                    ? 'WoL dispatched'
                    : (online
                        ? 'WoL dispatched; host online at $targetIp:$probePort'
                        : 'WoL dispatched; host did not respond within ${timeoutMs}ms'),
          },
        );
      }),
    );

    final List<Map<String, dynamic>> wakeResults = <Map<String, dynamic>>[];
    final List<Map<String, dynamic>> onlineTargets = <Map<String, dynamic>>[];
    bool anyWoke = false;
    for (final item in wakeSettled) {
      if (item.woke) anyWoke = true;
      wakeResults.add(item.wakeResult);
      if (item.onlineTarget != null) onlineTargets.add(item.onlineTarget!);
    }

    List<Map<String, dynamic>>? retryResults;
    if (anyWoke && retryTool.isNotEmpty) {
      final String bodySecret = _resolveRemoteSecret(body);
      retryResults = await Future.wait(
        onlineTargets.map((Map<String, dynamic> target) async {
          final String hostId =
              (target['id'] ?? Platform.localHostname).toString();
          final String ip = (target['ip'] ?? '').toString().trim();
          final int port = _parseTargetPort(target) ?? wsServer.boundPort;

          if (ip.isNotEmpty && !_isLocalTarget(ip, port)) {
            final ({bool? useTls, String? tlsFingerprint}) tlsOpts =
                _parseRemoteTls(target);
            final String targetSecret = _resolveRemoteSecret(target);
            final String secret = targetSecret.isNotEmpty ? targetSecret : bodySecret;
            final String lowerTool = retryTool.toLowerCase();

            if (lowerTool == 'shell_exec') {
              final String cmd = (retryArgs['command'] ?? '').toString().trim();
              final FirewallInspectionResult fw =
                  CommandAstFirewall.inspectAndSanitize(cmd);
              if (!fw.isAllowed || fw.riskLevel != CommandRiskLevel.safe) {
                return <String, dynamic>{
                  'hostId': hostId,
                  'tool': retryTool,
                  'status': 'blocked',
                  'summary': fw.reason,
                };
              }
              final RemoteRpcResult<Map<String, dynamic>> rr =
                  await remoteRpc.executeShell(
                targetIp: ip,
                port: port,
                secret: secret,
                command: fw.normalizedCommand,
                useTls: tlsOpts.useTls,
                tlsFingerprint: tlsOpts.tlsFingerprint,
              );
              return <String, dynamic>{
                'hostId': hostId,
                'tool': retryTool,
                'status': rr.ok ? 'success' : 'error',
                'summary': rr.ok ? 'Command succeeded' : (rr.error ?? 'Retry failed'),
                'output': rr.data?['output'],
              };
            }
            if (lowerTool == 'ping') {
              final RemoteRpcResult<String> rr = await remoteRpc.run<String>(
                targetHost: ip,
                port: port,
                secret: secret,
                useTls: tlsOpts.useTls,
                tlsFingerprint: tlsOpts.tlsFingerprint,
                onVaultReady: (sendEncrypted, _) {
                  sendEncrypted(BinaryOpcode.ping, utf8.encode('WOL_PING'));
                },
                onDecryptedFrame: (opcode, payload, finish) {
                  if (opcode == BinaryOpcode.ping) {
                    finish(RemoteRpcResult<String>(
                      ok: true,
                      data: utf8.decode(payload, allowMalformed: true),
                    ));
                  }
                },
              );
              return <String, dynamic>{
                'hostId': hostId,
                'tool': retryTool,
                'status': rr.ok ? 'success' : 'error',
                'summary': rr.ok ? 'PONG received' : (rr.error ?? 'Ping failed'),
                if (rr.data != null) 'output': rr.data,
              };
            }
            final String aiAction = lowerTool == 'host_health'
                ? 'health_snapshot'
                : (lowerTool == 'capture_screen' ? 'capture_snapshot' : lowerTool);
            final RemoteRpcResult<Map<String, dynamic>> rr =
                await remoteRpc.sendAiControl(
              targetIp: ip,
              port: port,
              secret: secret,
              payload: <String, dynamic>{'action': aiAction, ...retryArgs},
              useTls: tlsOpts.useTls,
              tlsFingerprint: tlsOpts.tlsFingerprint,
            );
            return <String, dynamic>{
              'hostId': hostId,
              'tool': retryTool,
              'status': rr.ok ? 'success' : 'error',
              'summary': rr.ok
                  ? 'Retried $retryTool on $hostId'
                  : (rr.error ?? 'Retry failed'),
              if (rr.data != null) 'output': jsonEncode(rr.data),
            };
          } else {
            final AiToolExecutionResult execRes = await _executeAiTool(
              hostId,
              AiToolCall(tool: retryTool, args: retryArgs),
            );
            return <String, dynamic>{
              'hostId': hostId,
              'tool': execRes.tool,
              'status': execRes.status,
              'summary': execRes.summary,
              if (execRes.output.isNotEmpty) 'output': execRes.output,
            };
          }
        }),
      );
    }

    await _sendJson(res, <String, dynamic>{
      'success': anyWoke,
      'wakeResults': wakeResults,
      if (retryResults != null) 'retryResults': retryResults,
    });
  }

  Future<void> _handleLegacyChat(HttpRequest req, HttpResponse res) async {
    final Stopwatch sw = Stopwatch()..start();
    final Map<String, dynamic>? body = await _readJsonBody(req, res);
    if (body == null) return;
    if (body['messages'] is! List || (body['messages'] as List).isEmpty) {
      await _sendJson(
        res,
        <String, dynamic>{'error': 'messages array is required'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    final String requestedModel = (body['model'] ?? 'gemini-2.5-flash').toString();
    final String role = (body['role'] ?? 'commander').toString();
    final AiModelOption model = aiHub.resolveModel(requestedModel);
    final List<AiChatMessage> msgs = (body['messages'] as List)
        .whereType<Map<dynamic, dynamic>>()
        .map((Map<dynamic, dynamic> m) => AiChatMessage(
              role: m['role'] == 'assistant' || m['role'] == 'model'
                  ? 'assistant'
                  : 'user',
              content: (m['content'] ?? '').toString(),
            ))
        .toList();

    try {
      final String reply = await aiHub.providerClient.completeChat(
        model: model,
        systemInstruction:
            'You are AI NetController $role assistant managing ${Platform.localHostname}.',
        messages: msgs,
        apiKey: aiHub.getApiKeyForProvider(model.provider),
        endpointOverride: aiHub.getEndpointForProvider(model.provider),
      );
      final List<AiActionTag> actions = ToolCallParser.parseActionTags(reply);
      await _sendJson(res, <String, dynamic>{
        'reply': reply,
        'modelUsed': model.id,
        'requestedModel': requestedModel,
        'role': role,
        'actions': actions
            .map((AiActionTag a) => <String, dynamic>{
                  'type': a.action.toLowerCase(),
                  ...a.params,
                })
            .toList(),
        'executionResults': <String, dynamic>{},
        'durationMs': sw.elapsedMilliseconds,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
    } catch (e) {
      await _sendJson(
        res,
        <String, dynamic>{'error': '$e', 'modelUsed': model.id},
        statusCode: HttpStatus.serviceUnavailable,
      );
    }
  }
}
