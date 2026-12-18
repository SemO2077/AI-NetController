/// AI Companion Hub Service bridging `packages/ainet_core` (`AiProviderClient`,
/// `AiCompanionOrchestrator`, `HostMemoryStore`, `ToolCallParser`) with persisted
/// provider keys, custom models, host groups, and routines for `/api/ai/*` & `/api/chat`.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ainet_core/ai.dart';
import 'package:ainet_core/security.dart'
    show UrlValidationResult, validateExternalHttpUrl;
import 'package:path/path.dart' as p;

import '../native/native_api.dart';

class _ProviderConfig {
  _ProviderConfig({
    this.apiKey = '',
    this.endpointUrl,
    this.enabled = true,
  });

  String apiKey;
  String? endpointUrl;
  bool enabled;

  Map<String, dynamic> toDiskJson(NativeApi nativeApi) => <String, dynamic>{
        if (apiKey.isNotEmpty) 'apiKey': nativeApi.dpapiSeal(apiKey) ?? apiKey,
        if (endpointUrl != null && endpointUrl!.isNotEmpty)
          'endpointUrl': endpointUrl,
        'enabled': enabled,
      };
}

class AiHubService {
  AiHubService({
    required this.appDataDir,
    required this.nativeApi,
    required this.memoryStore,
    AiProviderClient? providerClient,
    this.onLog,
  }) : _providerClientOverride = providerClient;

  final Directory appDataDir;
  final NativeApi nativeApi;
  final HostMemoryStore memoryStore;
  final AiProviderClient? _providerClientOverride;
  final void Function(String level, String message)? onLog;
  AiProviderClient? _providerClient;
  AiProviderClient get providerClient =>
      _providerClient ??= (_providerClientOverride ?? AiProviderClient());

  void close() {
    _providerClient?.close();
    _providerClient = null;
  }

  bool _loaded = false;
  final Map<AiProviderId, _ProviderConfig> _providers =
      <AiProviderId, _ProviderConfig>{};
  final List<AiModelOption> _customModels = <AiModelOption>[];
  final List<Map<String, dynamic>> _groups = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> _routines = <Map<String, dynamic>>[];

  File get _stateFile => File(p.join(appDataDir.path, 'ai_hub_state.json'));

  void _ensureLoaded() {
    if (_loaded) return;
    _loaded = true;
    _loadState();
  }

  void _loadState() {
    // Seed from environment variables
    const Map<AiProviderId, List<String>> envKeys = <AiProviderId, List<String>>{
      AiProviderId.gemini: <String>['GEMINI_API_KEY', 'API_KEY'],
      AiProviderId.openai: <String>['OPENAI_API_KEY'],
      AiProviderId.anthropic: <String>['ANTHROPIC_API_KEY'],
      AiProviderId.openrouter: <String>['OPENROUTER_API_KEY'],
      AiProviderId.groq: <String>['GROQ_API_KEY'],
      AiProviderId.deepseek: <String>['DEEPSEEK_API_KEY'],
      AiProviderId.huggingface: <String>['HF_TOKEN', 'HUGGINGFACE_API_KEY'],
    };
    for (final AiProviderDescriptor desc in kDefaultAiProviders) {
      String key = '';
      for (final String envName in envKeys[desc.id] ?? const <String>[]) {
        final String v = (Platform.environment[envName] ?? '').trim();
        if (v.isNotEmpty) {
          key = v;
          break;
        }
      }
      _providers[desc.id] = _ProviderConfig(
        apiKey: key,
        endpointUrl: desc.defaultEndpoint,
        enabled: true,
      );
    }

    if (!_stateFile.existsSync()) return;
    try {
      final Object? raw = jsonDecode(_stateFile.readAsStringSync());
      if (raw is! Map) return;
      if (raw['providers'] is Map) {
        for (final MapEntry<dynamic, dynamic> e
            in (raw['providers'] as Map).entries) {
          final AiProviderId pid = AiProviderIdExt.fromKey(e.key.toString());
          if (e.value is Map) {
            final Map<dynamic, dynamic> m = e.value as Map;
            final _ProviderConfig cfg =
                _providers.putIfAbsent(pid, () => _ProviderConfig());
            if (m['apiKey'] is String && (m['apiKey'] as String).isNotEmpty) {
              final String rawKey = m['apiKey'] as String;
              final String? unsealed = nativeApi.dpapiUnseal(rawKey);
              if (unsealed != null) {
                cfg.apiKey = unsealed;
              } else if (!rawKey.startsWith('dpapi_v1:')) {
                cfg.apiKey = rawKey;
              } else {
                cfg.apiKey = '';
                onLog?.call(
                  'WARN',
                  'Failed to DPAPI-unseal stored API key for ${pid.wireKey}; leaving empty.',
                );
              }
            }
            if (m['endpointUrl'] is String &&
                (m['endpointUrl'] as String).isNotEmpty) {
              cfg.endpointUrl = m['endpointUrl'] as String;
            }
            if (m['enabled'] is bool) cfg.enabled = m['enabled'] as bool;
          }
        }
      }
      if (raw['customModels'] is List) {
        for (final Object? m in raw['customModels'] as List) {
          if (m is Map) {
            final AiModelOption? opt = AiModelOption.fromJson(m);
            if (opt != null) _customModels.add(opt);
          }
        }
      }
      if (raw['groups'] is List) {
        for (final Object? g in raw['groups'] as List) {
          if (g is Map) _groups.add(Map<String, dynamic>.from(g));
        }
      }
      if (raw['routines'] is List) {
        for (final Object? r in raw['routines'] as List) {
          if (r is Map) _routines.add(Map<String, dynamic>.from(r));
        }
      }
    } catch (_) {}
  }

  void _saveState() {
    if (!appDataDir.existsSync()) appDataDir.createSync(recursive: true);
    final Map<String, dynamic> disk = <String, dynamic>{
      'providers': _providers.map(
        (AiProviderId k, _ProviderConfig v) =>
            MapEntry<String, dynamic>(k.wireKey, v.toDiskJson(nativeApi)),
      ),
      'customModels':
          _customModels.map((AiModelOption m) => m.toJson()).toList(),
      'groups': _groups,
      'routines': _routines,
    };
    final File tmp = File(
        '${_stateFile.path}.tmp.$pid.${Random.secure().nextInt(0x7FFFFFFF)}');
    try {
      tmp.writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(disk)}\n',
        flush: true,
      );
      tmp.renameSync(_stateFile.path);
    } catch (e) {
      onLog?.call('WARN', 'Failed to persist AI hub state: $e');
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
    }
  }

  List<Map<String, dynamic>> getPublicProviders() {
    _ensureLoaded();
    return kDefaultAiProviders.map((AiProviderDescriptor desc) {
      final _ProviderConfig? cfg = _providers[desc.id];
      final bool hasKey = desc.id.isSelfHosted ||
          (cfg != null && cfg.apiKey.trim().isNotEmpty);
      return <String, dynamic>{
        'id': desc.id.wireKey,
        'name': desc.name,
        'category': desc.category,
        'endpointUrl': cfg?.endpointUrl ?? desc.defaultEndpoint,
        'defaultEndpoint': desc.defaultEndpoint,
        'docsHint': desc.docsHint,
        'enabled': cfg?.enabled ?? true,
        'hasApiKey': hasKey,
        'isSelfHosted': desc.id.isSelfHosted,
      };
    }).toList();
  }

  List<Map<String, dynamic>> getAllModelsPublic() {
    _ensureLoaded();
    final List<AiModelOption> all = <AiModelOption>[
      ...kDefaultBuiltinModels,
      ..._customModels,
    ];
    return all.map((AiModelOption m) {
      final _ProviderConfig? cfg = _providers[m.provider];
      final bool hasKey = m.isSelfHosted ||
          (cfg != null && cfg.apiKey.trim().isNotEmpty);
      return <String, dynamic>{
        ...m.toJson(),
        'contextWindow': '128k',
        'hasApiKey': hasKey,
        'hasCustomApiKey': hasKey,
        'isBuiltIn': !m.isCustom,
      };
    }).toList();
  }

  AiModelOption resolveModel(String? modelId) {
    _ensureLoaded();
    final String clean = (modelId ?? '').trim();
    for (final AiModelOption m in <AiModelOption>[
      ..._customModels,
      ...kDefaultBuiltinModels,
    ]) {
      if (m.id == clean) return m;
    }
    return kDefaultBuiltinModels.first;
  }

  String getApiKeyForProvider(AiProviderId id) {
    _ensureLoaded();
    return _providers[id]?.apiKey.trim() ?? '';
  }

  String? getEndpointForProvider(AiProviderId id) {
    _ensureLoaded();
    return _providers[id]?.endpointUrl;
  }

  Future<({bool ok, String? error})> updateProviderConfig(
    String providerKey, {
    String? apiKey,
    bool clearApiKey = false,
    String? endpointUrl,
    bool? enabled,
  }) async {
    _ensureLoaded();
    final AiProviderId pid = AiProviderIdExt.fromKey(providerKey);
    if (endpointUrl != null && endpointUrl.trim().isNotEmpty) {
      final UrlValidationResult check = await validateExternalHttpUrl(
        endpointUrl.trim(),
        allowLoopback: pid.isSelfHosted || pid == AiProviderId.custom,
      );
      if (!check.valid) {
        return (ok: false, error: check.error ?? 'Invalid provider endpoint URL');
      }
    }
    final _ProviderConfig cfg =
        _providers.putIfAbsent(pid, () => _ProviderConfig());
    if (clearApiKey) {
      cfg.apiKey = '';
    } else if (apiKey != null && apiKey.trim().isNotEmpty) {
      cfg.apiKey = apiKey.trim();
    }
    if (endpointUrl != null && endpointUrl.trim().isNotEmpty) {
      cfg.endpointUrl = endpointUrl.trim();
    }
    if (enabled != null) {
      cfg.enabled = enabled;
    }
    _saveState();
    return (ok: true, error: null);
  }

  Future<({bool ok, AiModelOption? model, String? error})> addOrUpdateCustomModel({
    required String id,
    required String name,
    required String provider,
    String description = '',
    bool supportsVision = false,
    String? endpointUrl,
    String? apiKey,
  }) async {
    _ensureLoaded();
    final String cleanId = id.trim();
    final String cleanName = name.trim();
    if (cleanId.isEmpty || cleanName.isEmpty) {
      return (ok: false, model: null, error: 'Model ID and Name are required');
    }
    final AiProviderId pid = AiProviderIdExt.fromKey(provider);
    if (endpointUrl != null && endpointUrl.trim().isNotEmpty) {
      final UrlValidationResult check = await validateExternalHttpUrl(
        endpointUrl.trim(),
        allowLoopback: pid.isSelfHosted || pid == AiProviderId.custom,
      );
      if (!check.valid) {
        return (ok: false, model: null, error: check.error ?? 'Invalid endpoint URL');
      }
    }
    if (apiKey != null && apiKey.trim().isNotEmpty) {
      _providers.putIfAbsent(pid, () => _ProviderConfig()).apiKey = apiKey.trim();
    }
    final AiModelOption opt = AiModelOption(
      id: cleanId,
      name: cleanName,
      provider: pid,
      description: description,
      supportsVision: supportsVision,
      isSelfHosted: pid.isSelfHosted,
      isCustom: true,
      endpointUrl: endpointUrl?.trim(),
    );
    _customModels.removeWhere((AiModelOption m) => m.id == cleanId);
    _customModels.add(opt);
    _saveState();
    return (ok: true, model: opt, error: null);
  }

  ({bool ok, String? error}) deleteCustomModel(String id) {
    _ensureLoaded();
    final int before = _customModels.length;
    _customModels.removeWhere((AiModelOption m) => m.id == id);
    if (_customModels.length == before) {
      return (ok: false, error: "Custom model '$id' not found");
    }
    _saveState();
    return (ok: true, error: null);
  }

  List<Map<String, dynamic>> getGroups() {
    _ensureLoaded();
    return List<Map<String, dynamic>>.unmodifiable(_groups);
  }

  List<Map<String, dynamic>> saveGroup({
    String? id,
    required String name,
    required List<dynamic> hostIds,
    String? color,
  }) {
    _ensureLoaded();
    final String gid = (id != null && id.trim().isNotEmpty)
        ? id.trim()
        : 'grp-${Random.secure().nextInt(0xFFFFFF).toRadixString(16)}';
    final Map<String, dynamic> entry = <String, dynamic>{
      'id': gid,
      'name': name.trim(),
      'hostIds': hostIds.map((Object? e) => e.toString()).toList(),
      'color': (color ?? '#8b5cf6').toString(),
    };
    _groups.removeWhere((Map<String, dynamic> g) => g['id'] == gid);
    _groups.add(entry);
    _saveState();
    return getGroups();
  }

  List<Map<String, dynamic>> deleteGroup(String id) {
    _ensureLoaded();
    _groups.removeWhere((Map<String, dynamic> g) => g['id'] == id);
    _saveState();
    return getGroups();
  }

  List<Map<String, dynamic>> getRoutines() {
    _ensureLoaded();
    return List<Map<String, dynamic>>.unmodifiable(_routines);
  }

  List<Map<String, dynamic>> saveRoutine({
    String? id,
    required String name,
    required String prompt,
    String? description,
    String? defaultScope,
    List<dynamic>? targetHostIds,
    String? targetGroupId,
    String? icon,
  }) {
    _ensureLoaded();
    final String rid = (id != null && id.trim().isNotEmpty)
        ? id.trim()
        : 'rtn-${Random.secure().nextInt(0xFFFFFF).toRadixString(16)}';
    final Map<String, dynamic> entry = <String, dynamic>{
      'id': rid,
      'name': name.trim(),
      'description': (description ?? '').trim(),
      'prompt': prompt.trim(),
      'defaultScope': (defaultScope ?? 'single').toString(),
      'targetHostIds':
          (targetHostIds ?? const <dynamic>[]).map((Object? e) => e.toString()).toList(),
      if (targetGroupId != null) 'targetGroupId': targetGroupId,
      'icon': (icon ?? 'zap').toString(),
    };
    _routines.removeWhere((Map<String, dynamic> r) => r['id'] == rid);
    _routines.add(entry);
    _saveState();
    return getRoutines();
  }

  List<Map<String, dynamic>> deleteRoutine(String id) {
    _ensureLoaded();
    _routines.removeWhere((Map<String, dynamic> r) => r['id'] == id);
    _saveState();
    return getRoutines();
  }

  Future<Map<String, dynamic>> discoverLocalModels({
    String? ollamaUrl,
  }) async {
    final String base = (ollamaUrl != null && ollamaUrl.trim().isNotEmpty)
        ? ollamaUrl.trim()
        : (getEndpointForProvider(AiProviderId.ollama) ??
            'http://127.0.0.1:11434');
    final List<AiModelOption> discovered = await providerClient
        .discoverOllamaModels(baseUrl: base)
        .catchError((_) => <AiModelOption>[]);
    return <String, dynamic>{
      'discovered': discovered.map((AiModelOption m) => m.toJson()).toList(),
      'models': getAllModelsPublic(),
      'ollamaEndpoint': base,
    };
  }

  Future<({bool ok, int latencyMs, String? status, String? error})> testModel(
    String modelId,
  ) async {
    final Stopwatch sw = Stopwatch()..start();
    final AiModelOption model = resolveModel(modelId);
    final String key = getApiKeyForProvider(model.provider);
    if (model.provider.requiresApiKey && key.isEmpty) {
      sw.stop();
      return (
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        status: null,
        error: 'API key not configured for provider ${model.provider.wireKey}',
      );
    }
    try {
      await providerClient.completeChat(
        model: model,
        systemInstruction: 'Health probe.',
        messages: const <AiChatMessage>[
          AiChatMessage(role: 'user', content: 'Reply OK'),
        ],
        apiKey: key,
        endpointOverride: getEndpointForProvider(model.provider),
      );
      sw.stop();
      return (
        ok: true,
        latencyMs: sw.elapsedMilliseconds,
        status: 'online',
        error: null,
      );
    } catch (e) {
      sw.stop();
      return (
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        status: null,
        error: '$e',
      );
    }
  }

  Future<AiOrchestratorResponse> runAgenticChat({
    required List<AiChatMessage> messages,
    required String modelId,
    required List<String> targetHostIds,
    required AutonomyMode autonomyMode,
    required AiToolExecutor toolExecutor,
    String systemInstruction = '',
  }) async {
    final AiModelOption model = resolveModel(modelId);
    final AiCompanionOrchestrator orchestrator = AiCompanionOrchestrator(
      client: providerClient,
      memoryStore: memoryStore,
      toolExecutor: toolExecutor,
    );
    final String primaryHostId = targetHostIds.isNotEmpty
        ? targetHostIds.first
        : Platform.localHostname;
    return orchestrator.runTurn(
      hostId: primaryHostId,
      model: model,
      systemInstruction: systemInstruction,
      history: messages,
      autonomyMode: autonomyMode,
      apiKey: getApiKeyForProvider(model.provider),
      endpointOverride: getEndpointForProvider(model.provider),
    );
  }
}
