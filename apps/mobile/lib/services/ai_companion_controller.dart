import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:hive_flutter/hive_flutter.dart';

import '../protocol/binary_protocol.dart';
import '../security/network_validators.dart';
import '../security/secure_secret_store.dart';
import 'ai_companion_models.dart';
import 'ai_provider_client.dart';
import 'hive_box_guard.dart';
import 'host_connection_client.dart';

const String kAiCompanionBoxName = 'ai_companion_v1';
const int kAiCompanionSchemaVersion = 2;

/// Lightweight host descriptor passed from FleetNotifier into AiCompanionController
/// so this service stays cleanly decoupled from `main.dart`.
class AiTargetHost {
  final String id;
  final String name;
  final String ip;
  final int wsPort;
  final String mac;
  final bool isOnline;
  final int cpuUsage;
  final int ramUsage;
  final int diskUsage;
  final String osName;
  final String sharedSecret;
  final bool useTls;
  final String certFingerprint;

  const AiTargetHost({
    required this.id,
    required this.name,
    required this.ip,
    this.wsPort = 8765,
    this.mac = '00:00:00:00:00:00',
    this.isOnline = false,
    this.cpuUsage = 0,
    this.ramUsage = 0,
    this.diskUsage = 0,
    this.osName = '',
    this.sharedSecret = '',
    this.useTls = false,
    this.certFingerprint = '',
  });
}

class AiCompanionState {
  final String selectedModelId;
  final TargetScopeMode scope;
  final List<String> selectedHostIds;
  final String activeGroupId;
  final AutonomyMode autonomy;
  final Map<String, String> providerEndpoints;
  final List<AiModelOption> customModels;
  final List<AiModelOption> discoveredModels;
  final Map<String, HostAiMemory> memoryByHost;
  final List<AiHostGroup> groups;
  final List<AiRoutineModel> customRoutines;
  final List<AiChatMessage> messages;
  final bool isBusy;
  final bool attachVisionNext;
  final List<VisionAttachment> stagedImages;
  final String? pendingDraftPrompt;
  final String? statusBanner;

  const AiCompanionState({
    this.selectedModelId = 'gemini-2.5-flash',
    this.scope = TargetScopeMode.single,
    this.selectedHostIds = const <String>[],
    this.activeGroupId = '',
    this.autonomy = AutonomyMode.smartAuto,
    this.providerEndpoints = const <String, String>{},
    this.customModels = const <AiModelOption>[],
    this.discoveredModels = const <AiModelOption>[],
    this.memoryByHost = const <String, HostAiMemory>{},
    this.groups = const <AiHostGroup>[],
    this.customRoutines = const <AiRoutineModel>[],
    this.messages = const <AiChatMessage>[],
    this.isBusy = false,
    this.attachVisionNext = false,
    this.stagedImages = const <VisionAttachment>[],
    this.pendingDraftPrompt,
    this.statusBanner,
  });

  List<AiModelOption> get allModels {
    final Set<String> seen = <String>{};
    final List<AiModelOption> out = <AiModelOption>[];
    for (final m in [...kBuiltInAiModels, ...customModels, ...discoveredModels]) {
      if (seen.add(m.id)) out.add(m);
    }
    return out;
  }

  List<AiRoutineModel> get allRoutines => <AiRoutineModel>[
        ...kBuiltInAiRoutines,
        ...customRoutines,
      ];

  AiModelOption get activeModel => allModels.firstWhere(
        (m) => m.id == selectedModelId,
        orElse: () => kBuiltInAiModels.first,
      );

  AiCompanionState copyWith({
    String? selectedModelId,
    TargetScopeMode? scope,
    List<String>? selectedHostIds,
    String? activeGroupId,
    AutonomyMode? autonomy,
    Map<String, String>? providerEndpoints,
    List<AiModelOption>? customModels,
    List<AiModelOption>? discoveredModels,
    Map<String, HostAiMemory>? memoryByHost,
    List<AiHostGroup>? groups,
    List<AiRoutineModel>? customRoutines,
    List<AiChatMessage>? messages,
    bool? isBusy,
    bool? attachVisionNext,
    List<VisionAttachment>? stagedImages,
    String? pendingDraftPrompt,
    bool clearDraftPrompt = false,
    String? statusBanner,
    bool clearStatusBanner = false,
  }) =>
      AiCompanionState(
        selectedModelId: selectedModelId ?? this.selectedModelId,
        scope: scope ?? this.scope,
        selectedHostIds: selectedHostIds ?? this.selectedHostIds,
        activeGroupId: activeGroupId ?? this.activeGroupId,
        autonomy: autonomy ?? this.autonomy,
        providerEndpoints: providerEndpoints ?? this.providerEndpoints,
        customModels: customModels ?? this.customModels,
        discoveredModels: discoveredModels ?? this.discoveredModels,
        memoryByHost: memoryByHost ?? this.memoryByHost,
        groups: groups ?? this.groups,
        customRoutines: customRoutines ?? this.customRoutines,
        messages: messages ?? this.messages,
        isBusy: isBusy ?? this.isBusy,
        attachVisionNext: attachVisionNext ?? this.attachVisionNext,
        stagedImages: stagedImages ?? this.stagedImages,
        pendingDraftPrompt:
            clearDraftPrompt ? null : (pendingDraftPrompt ?? this.pendingDraftPrompt),
        statusBanner:
            clearStatusBanner ? null : (statusBanner ?? this.statusBanner),
      );
}

final aiCompanionProvider =
    StateNotifierProvider<AiCompanionController, AiCompanionState>((ref) {
  return AiCompanionController();
});

class AiCompanionController extends StateNotifier<AiCompanionState> {
  AiCompanionController()
      : super(
          AiCompanionState(
            messages: <AiChatMessage>[
              AiChatMessage(
                id: 'welcome',
                isUser: false,
                content:
                    'Hello! I am your **AI NetController Companion**.\n\nControl **1 PC, selected PCs, or all PCs at once**, remember defaults per PC individually (like Zen, Chrome, or Firefox), inspect live screens, run health audits, and use your own API keys or self-hosted open-source models.',
                timestamp: DateTime.now(),
                modelUsed: 'gemini-2.5-flash',
              ),
            ],
          ),
        ) {
    _hydrateFuture = _hydrate();
    unawaited(_hydrateFuture);
  }

  Box<dynamic>? _box;
  Future<void>? _hydrateFuture;
  int _idSeq = 0;

  bool _dirtySelectedModel = false;
  bool _dirtyScope = false;
  bool _dirtyAutonomy = false;
  bool _dirtyActiveGroup = false;
  bool _dirtyGroups = false;
  bool _dirtyCustomRoutines = false;
  final Set<String> _dirtyEndpoints = <String>{};
  final Set<String> _dirtyCustomModels = <String>{};
  final Set<String> _deletedCustomModels = <String>{};
  final Set<String> _dirtyMemoryHosts = <String>{};

  @visibleForTesting
  Future<void> get hydrationReady => _hydrateFuture ?? Future<void>.value();

  static const int _maxStoredMessages = 80;
  static const int _maxMessagesWithVision = 6;
  static final RegExp _visionNameRe =
      RegExp(r'llava|vision|gemma3|vl', caseSensitive: false);

  String _nextId(String prefix) =>
      '$prefix-${DateTime.now().microsecondsSinceEpoch}-${++_idSeq}';

  List<AiChatMessage> _trimMessages(List<AiChatMessage> list) {
    final List<AiChatMessage> capped = list.length > _maxStoredMessages
        ? list.sublist(list.length - _maxStoredMessages)
        : List<AiChatMessage>.from(list);
    // Strip large base64 vision payloads from older turns to bound heap memory.
    final int cutoff = capped.length - _maxMessagesWithVision;
    if (cutoff > 0) {
      for (int i = 0; i < cutoff; i++) {
        if (capped[i].images.isNotEmpty) {
          capped[i] = capped[i].copyWith(images: const <VisionAttachment>[]);
        }
      }
    }
    return capped;
  }

  bool _schemaVersionPersisted = false;

  Future<Box<dynamic>?> _ensureBox() async {
    if (_box != null && _box!.isOpen) return _box;
    try {
      final box = await HiveBoxGuard.openBoxSafely<dynamic>(kAiCompanionBoxName);
      if (!box.isOpen) return null;
      final dynamic rawSchema = box.get('schemaVersion');
      final int existingSchema =
          (rawSchema is num && rawSchema.isFinite) ? rawSchema.toInt() : 1;
      _schemaVersionPersisted = existingSchema >= kAiCompanionSchemaVersion;
      if (box.isNotEmpty && !_schemaVersionPersisted && box.isOpen) {
        // Persist migrated schema marker only when non-empty data exists so
        // empty widget-test boxes do not hold a FakeAsync write lock on close.
        await box.put('schemaVersion', kAiCompanionSchemaVersion);
        _schemaVersionPersisted = true;
      }
      _box = box;
      return _box;
    } catch (e) {
      debugPrint('[AiCompanionController] Failed to open Hive box: $e');
      return null;
    }
  }

  Future<void> _hydrate() async {
    final box = await _ensureBox();
    if (box == null || !box.isOpen || !mounted) return;
    try {

    final String? savedModel = box.get('selected_model')?.toString();
    final String? savedScope = box.get('scope')?.toString();
    final String? savedAuto = box.get('autonomy')?.toString();

    final Map<String, String> endpoints = Map<String, String>.from(state.providerEndpoints);
    final dynamic rawEps = box.get('provider_endpoints');
    if (rawEps is Map) {
      rawEps.forEach((k, v) {
        final key = k.toString();
        if (!_dirtyEndpoints.contains(key)) {
          endpoints.putIfAbsent(key, () => v.toString());
        }
      });
    }

    final List<AiModelOption> customModels = <AiModelOption>[];
    final Set<String> seenModels = <String>{};
    for (final m in state.customModels) {
      if (seenModels.add(m.id)) customModels.add(m);
    }
    final dynamic rawCm = box.get('custom_models');
    if (rawCm is List) {
      for (final item in rawCm) {
        if (item is Map) {
          final parsed = AiModelOption.fromMap(item);
          if (parsed != null &&
              !_deletedCustomModels.contains(parsed.id) &&
              !_dirtyCustomModels.contains(parsed.id) &&
              seenModels.add(parsed.id)) {
            customModels.add(parsed);
          }
        }
      }
    }

    final Map<String, HostAiMemory> memMap = <String, HostAiMemory>{};
    final dynamic rawMem = box.get('memory_by_host');
    if (rawMem is Map) {
      rawMem.forEach((k, v) {
        final hostId = k.toString();
        if (v is Map && !_dirtyMemoryHosts.contains(hostId)) {
          memMap[hostId] = HostAiMemory.fromMap(v);
        }
      });
    }
    state.memoryByHost.forEach((k, v) {
      memMap[k] = v;
    });

    final List<AiHostGroup> groups = <AiHostGroup>[];
    final Set<String> seenGroups = <String>{};
    for (final g in state.groups) {
      if (seenGroups.add(g.id)) groups.add(g);
    }
    if (!_dirtyGroups) {
      final dynamic rawGrps = box.get('groups');
      if (rawGrps is List) {
        for (final g in rawGrps) {
          if (g is Map) {
            final parsed = AiHostGroup.fromMap(g);
            if (seenGroups.add(parsed.id)) groups.add(parsed);
          }
        }
      }
    }

    final List<AiRoutineModel> customRoutines = <AiRoutineModel>[];
    final Set<String> seenRoutines = <String>{};
    for (final r in state.customRoutines) {
      if (seenRoutines.add(r.id)) customRoutines.add(r);
    }
    if (!_dirtyCustomRoutines) {
      final dynamic rawRtn = box.get('custom_routines');
      if (rawRtn is List) {
        for (final r in rawRtn) {
          if (r is Map) {
            final parsed = AiRoutineModel.fromMap(r);
            if (seenRoutines.add(parsed.id)) customRoutines.add(parsed);
          }
        }
      }
    }

    state = state.copyWith(
      selectedModelId:
          (!_dirtySelectedModel && savedModel != null) ? savedModel : state.selectedModelId,
      scope: (!_dirtyScope && !_dirtyActiveGroup && savedScope != null)
          ? TargetScopeMode.values.firstWhere(
              (s) => s.name == savedScope,
              orElse: () => state.scope,
            )
          : state.scope,
      autonomy: (!_dirtyAutonomy && savedAuto != null)
          ? AutonomyMode.values.firstWhere(
              (a) => a.name == savedAuto,
              orElse: () => state.autonomy,
            )
          : state.autonomy,
      providerEndpoints: endpoints,
      customModels: customModels,
      memoryByHost: memMap,
      groups: groups,
      customRoutines: customRoutines,
    );
    } on HiveError catch (e) {
      debugPrint('[AiCompanionController] Hydration aborted (box closed): $e');
    }
  }

  Future<void> _persistKey(String key, dynamic val) async {
    final box = await _ensureBox();
    if (box != null && box.isOpen) {
      if (!_schemaVersionPersisted) {
        await box.put('schemaVersion', kAiCompanionSchemaVersion);
        _schemaVersionPersisted = true;
      }
      await box.put(key, val);
    }
  }

  // -------------------------------------------------------------------
  // SETTINGS, PROVIDERS, ENCRYPTED API KEYS & LOCAL DISCOVERY
  // -------------------------------------------------------------------
  void selectModel(String modelId) {
    _dirtySelectedModel = true;
    state = state.copyWith(selectedModelId: modelId);
    unawaited(_persistKey('selected_model', modelId));
  }

  void setScope(TargetScopeMode mode) {
    _dirtyScope = true;
    state = state.copyWith(scope: mode);
    unawaited(_persistKey('scope', mode.name));
  }

  void setSelectedHostIds(List<String> ids) {
    state = state.copyWith(selectedHostIds: List<String>.unmodifiable(ids));
  }

  void toggleHostSelection(String hostId) {
    if (state.scope == TargetScopeMode.single) {
      state = state.copyWith(selectedHostIds: <String>[hostId]);
      return;
    }
    final next = List<String>.from(state.selectedHostIds);
    if (next.contains(hostId)) {
      if (next.length > 1) next.remove(hostId);
    } else {
      next.add(hostId);
    }
    state = state.copyWith(selectedHostIds: next);
  }

  void setActiveGroup(String groupId) {
    _dirtyActiveGroup = true;
    _dirtyScope = true;
    state = state.copyWith(activeGroupId: groupId, scope: TargetScopeMode.group);
  }

  void cycleAutonomy() {
    _dirtyAutonomy = true;
    final next = switch (state.autonomy) {
      AutonomyMode.askAlways => AutonomyMode.smartAuto,
      AutonomyMode.smartAuto => AutonomyMode.fullAuto,
      AutonomyMode.fullAuto => AutonomyMode.askAlways,
    };
    state = state.copyWith(autonomy: next);
    unawaited(_persistKey('autonomy', next.name));
  }

  void toggleAttachVision() {
    state = state.copyWith(attachVisionNext: !state.attachVisionNext);
  }

  void stageContextLaunch({
    List<String>? targetHostIds,
    TargetScopeMode? scope,
    String? draftPrompt,
    VisionAttachment? image,
    bool attachVision = false,
  }) {
    state = state.copyWith(
      scope: scope ?? state.scope,
      selectedHostIds: targetHostIds ?? state.selectedHostIds,
      pendingDraftPrompt: draftPrompt,
      attachVisionNext: attachVision,
      stagedImages: image != null ? <VisionAttachment>[image] : state.stagedImages,
    );
  }

  void clearStagedInputs() {
    state = state.copyWith(
      clearDraftPrompt: true,
      attachVisionNext: false,
      stagedImages: const <VisionAttachment>[],
    );
  }

  void clearConversation() {
    state = state.copyWith(
      messages: <AiChatMessage>[
        AiChatMessage(
          id: 'fresh-${DateTime.now().millisecondsSinceEpoch}',
          isUser: false,
          content: 'Conversation cleared. Ready to control your PCs!',
          timestamp: DateTime.now(),
          modelUsed: state.selectedModelId,
        ),
      ],
    );
  }

  Future<void> saveProviderConfig(
    AiProviderId provider, {
    String? apiKey,
    bool clearApiKey = false,
    String? endpointUrl,
  }) async {
    if (clearApiKey) {
      await appSecretStore.deleteAiApiKey(provider.wireKey);
    } else if (apiKey != null && apiKey.trim().isNotEmpty) {
      await appSecretStore.saveAiApiKey(provider.wireKey, apiKey.trim());
    }
    if (!mounted) return;
    if (endpointUrl != null) {
      final trimmedEp = endpointUrl.trim();
      _dirtyEndpoints.add(provider.wireKey);
      final nextEps = Map<String, String>.from(state.providerEndpoints);
      if (trimmedEp.isEmpty) {
        nextEps.remove(provider.wireKey);
      } else {
        // Validate custom endpoint URL against SSRF / scheme rules before saving
        AiProviderClient.validateEndpointUri(
          trimmedEp,
          isSelfHosted: provider.isSelfHosted,
        );
        nextEps[provider.wireKey] = trimmedEp;
      }
      state = state.copyWith(
        providerEndpoints: nextEps,
        statusBanner: 'Saved ${provider.wireKey} configuration securely.',
      );
      await _persistKey('provider_endpoints', nextEps);
    } else {
      // Force UI rebuild for Keystore status badge refresh
      state = state.copyWith(statusBanner: 'Saved ${provider.wireKey} configuration securely.');
    }
  }

  Future<void> addCustomModel(AiModelOption model, {String? apiKey}) async {
    if (model.endpointUrl != null && model.endpointUrl!.trim().isNotEmpty) {
      AiProviderClient.validateEndpointUri(
        model.endpointUrl!.trim(),
        isSelfHosted: model.provider.isSelfHosted || model.isSelfHosted,
      );
    }
    if (apiKey != null && apiKey.trim().isNotEmpty) {
      await appSecretStore.saveAiApiKey('model:${model.id}', apiKey.trim());
    }
    if (!mounted) return;
    _dirtyCustomModels.add(model.id);
    _deletedCustomModels.remove(model.id);
    _dirtySelectedModel = true;
    final next = [
      ...state.customModels.where((m) => m.id != model.id),
      model,
    ];
    state = state.copyWith(customModels: next, selectedModelId: model.id);
    await _persistKey('custom_models', next.map((m) => m.toMap()).toList());
    await _persistKey('selected_model', model.id);
  }

  Future<void> deleteCustomModel(String modelId) async {
    await appSecretStore.deleteAiApiKey('model:$modelId');
    if (!mounted) return;
    _deletedCustomModels.add(modelId);
    _dirtyCustomModels.remove(modelId);
    final next = state.customModels.where((m) => m.id != modelId).toList();
    state = state.copyWith(customModels: next);
    await _persistKey('custom_models', next.map((m) => m.toMap()).toList());
  }

  Future<int> discoverSelfHostedAndRelayModels(List<AiTargetHost> hosts) async {
    final ollamaEp =
        state.providerEndpoints['ollama'] ?? 'http://127.0.0.1:11434';
    final lmsEp =
        state.providerEndpoints['lmstudio'] ?? 'http://127.0.0.1:1234/v1';

    final Future<List<AiModelOption>> localFuture =
        AiProviderClient.discoverSelfHostedModels(
      ollamaBaseUrl: ollamaEp,
      lmStudioBaseUrl: lmsEp,
    );

    // Query up to 4 connected PCs in parallel over encrypted WebSocket OP_LLM_STREAM (0x0B)
    final relayFutures = hosts
        .where((h) => h.isOnline && h.sharedSecret.trim().isNotEmpty)
        .take(4)
        .map((host) async {
      final List<AiModelOption> relayFound = <AiModelOption>[];
      try {
        final client = _acquireClient(host);
        client.retain();
        try {
          final list = await client.listHostRelayModels();
          for (final m in list) {
            final mid = (m['id'] ?? '').toString().trim();
            if (mid.isEmpty) continue;
            relayFound.add(AiModelOption(
              id: 'relay@${host.id}/$mid',
              name: '$mid (via ${host.name})',
              provider: AiProviderId.hostRelay,
              description: 'Encrypted WebSocket AI Relay on ${host.name}',
              supportsVision: _visionNameRe.hasMatch(mid),
              isSelfHosted: true,
              relayHostIp: host.ip,
              relayHostPort: host.wsPort,
              relayBackend: (m['backend'] ?? 'ollama').toString(),
            ));
          }
        } finally {
          client.release();
        }
      } catch (_) {}
      return relayFound;
    }).toList(growable: false);

    final List<List<AiModelOption>> batches = await Future.wait<List<AiModelOption>>([
      localFuture,
      ...relayFutures,
    ]);
    final List<AiModelOption> found = <AiModelOption>[
      for (final batch in batches) ...batch,
    ];

    if (!mounted) return found.length;
    state = state.copyWith(
      discoveredModels: found,
      statusBanner: found.isNotEmpty
          ? 'Discovered ${found.length} self-hosted / Host-PC Relay model(s).'
          : 'No active local Ollama / LM Studio found on LAN or connected PCs.',
    );
    return found.length;
  }

  // -------------------------------------------------------------------
  // GROUPS & ROUTINES
  // -------------------------------------------------------------------
  Future<void> saveGroup(String name, List<String> hostIds) async {
    if (!mounted) return;
    _dirtyGroups = true;
    _dirtyActiveGroup = true;
    _dirtyScope = true;
    final grp = AiHostGroup(
      id: _nextId('grp'),
      name: name.trim(),
      hostIds: List<String>.from(hostIds.toSet()),
    );
    final next = [...state.groups, grp];
    state = state.copyWith(groups: next, activeGroupId: grp.id, scope: TargetScopeMode.group);
    await _persistKey('groups', next.map((g) => g.toMap()).toList());
  }

  Future<void> deleteGroup(String id) async {
    if (!mounted) return;
    _dirtyGroups = true;
    final next = state.groups.where((g) => g.id != id).toList();
    state = state.copyWith(
      groups: next,
      activeGroupId: state.activeGroupId == id ? '' : state.activeGroupId,
    );
    await _persistKey('groups', next.map((g) => g.toMap()).toList());
  }

  Future<void> saveCustomRoutine(AiRoutineModel routine) async {
    if (!mounted) return;
    _dirtyCustomRoutines = true;
    final next = [
      ...state.customRoutines.where((r) => r.id != routine.id),
      routine,
    ];
    state = state.copyWith(customRoutines: next);
    await _persistKey('custom_routines', next.map((r) => r.toMap()).toList());
  }

  Future<void> deleteCustomRoutine(String id) async {
    if (!mounted) return;
    _dirtyCustomRoutines = true;
    final next = state.customRoutines.where((r) => r.id != id).toList();
    state = state.copyWith(customRoutines: next);
    await _persistKey('custom_routines', next.map((r) => r.toMap()).toList());
  }

  // -------------------------------------------------------------------
  // HYBRID HOST-SYNCED + HIVE-CACHED PER-PC MEMORY
  // -------------------------------------------------------------------
  HostConnectionClient _acquireClient(AiTargetHost host) {
    return HostConnectionPool.instance.acquire(
      hostIp: host.ip,
      port: host.wsPort,
      sharedSecret: host.sharedSecret,
      useTls: host.useTls,
      certFingerprint: host.certFingerprint.isEmpty ? null : host.certFingerprint,
    );
  }

  HostAiMemory getMemoryFor(String hostId) =>
      state.memoryByHost[hostId] ?? const HostAiMemory();

  Future<void> _saveMemoryLocal(String hostId, HostAiMemory mem) async {
    if (!mounted) return;
    _dirtyMemoryHosts.add(hostId);
    final nextMap = Map<String, HostAiMemory>.from(state.memoryByHost)
      ..[hostId] = mem.copyWith(updatedAtMs: DateTime.now().millisecondsSinceEpoch);
    state = state.copyWith(memoryByHost: nextMap);
    await _persistKey(
      'memory_by_host',
      nextMap.map((k, v) => MapEntry(k, v.toMap())),
    );
  }

  Future<bool> syncHostMemory(AiTargetHost host) async {
    if (host.sharedSecret.trim().isEmpty) return false;
    try {
      final client = _acquireClient(host);
      client.retain();
      try {
        final rpc = await client.getHostMemory(includeApps: true);
        if (rpc['ok'] != true || rpc['memory'] is! Map) return false;
        final local = getMemoryFor(host.id);
        final remote = HostAiMemory.fromMap(rpc['memory'] as Map);
        final List<AppCandidate> apps = rpc['apps'] is List
            ? (rpc['apps'] as List).whereType<Map>().map(AppCandidate.fromMap).toList()
            : local.discoveredApps;
        final mergedDefaults = remote.updatedAtMs >= local.updatedAtMs
            ? {...local.defaults, ...remote.defaults}
            : {...remote.defaults, ...local.defaults};
        final mergedFacts = <String>{...local.facts, ...remote.facts}.toList();
        await _saveMemoryLocal(
          host.id,
          HostAiMemory(
            defaults: mergedDefaults,
            facts: mergedFacts,
            session: remote.session.isNotEmpty ? remote.session : local.session,
            discoveredApps: apps,
          ),
        );
        return true;
      } finally {
        client.release();
      }
    } catch (_) {
      return false;
    }
  }

  Future<bool> updateHostMemoryHybrid(
    String hostId,
    Map<String, dynamic> patch, {
    AiTargetHost? host,
  }) async {
    final curr = getMemoryFor(hostId);
    final op = (patch['op'] ?? 'merge').toString();
    final nextDefs = Map<String, AppCandidate>.from(curr.defaults);
    final nextFacts = List<String>.from(curr.facts);

    if (op == 'set_default' && patch['category'] != null && patch['app'] is Map) {
      nextDefs[patch['category'].toString().toLowerCase()] =
          AppCandidate.fromMap(patch['app'] as Map);
    } else if (op == 'clear_default' && patch['category'] != null) {
      nextDefs.remove(patch['category'].toString().toLowerCase());
    } else if (op == 'add_fact' && (patch['fact'] ?? '').toString().trim().isNotEmpty) {
      final f = patch['fact'].toString().trim();
      if (!nextFacts.any((x) => x.toLowerCase() == f.toLowerCase())) {
        nextFacts.add(f);
      }
    } else if (op == 'remove_fact' && (patch['fact'] ?? '').toString().trim().isNotEmpty) {
      final needle = patch['fact'].toString().trim().toLowerCase();
      nextFacts.removeWhere((x) => x.toLowerCase().contains(needle));
    }

    await _saveMemoryLocal(hostId, curr.copyWith(defaults: nextDefs, facts: nextFacts));

    if (hostId != '__global__' && host != null && host.sharedSecret.isNotEmpty) {
      try {
        final client = _acquireClient(host);
        client.retain();
        try {
          final res = await client.updateHostMemory(patch);
          return res['ok'] == true;
        } finally {
          client.release();
        }
      } catch (_) {}
    }
    return false;
  }

  // -------------------------------------------------------------------
  // TARGET RESOLUTION & SYSTEM PROMPT
  // -------------------------------------------------------------------
  List<AiTargetHost> resolveActiveTargets(
    List<AiTargetHost> allHosts, {
    String? userMessage,
    TargetScopeMode? scopeOverride,
    List<String>? selectedIdsOverride,
  }) {
    final msg = userMessage ?? '';
    final mentions = RegExp(r'@([A-Za-z0-9._-]+)')
        .allMatches(msg)
        .map((m) => (m.group(1) ?? '').toLowerCase())
        .toList();
    if (mentions.isNotEmpty) {
      if (mentions.contains('all') || mentions.contains('fleet')) {
        return List<AiTargetHost>.from(allHosts);
      }
      final Map<String, AiTargetHost> matched = <String, AiTargetHost>{};
      for (final tok in mentions) {
        for (final g in state.groups) {
          if (g.name.toLowerCase().replaceAll(' ', '-') == tok ||
              g.name.toLowerCase() == tok) {
            for (final h in allHosts.where((x) => g.hostIds.contains(x.id))) {
              matched[h.id] = h;
            }
          }
        }
        for (final h in allHosts) {
          if (h.id.toLowerCase() == tok ||
              h.name.toLowerCase().replaceAll(' ', '-') == tok ||
              h.name.toLowerCase() == tok) {
            matched[h.id] = h;
          }
        }
      }
      if (matched.isNotEmpty) return matched.values.toList();
    }

    final effScope = scopeOverride ?? state.scope;
    final effIds = selectedIdsOverride ?? state.selectedHostIds;

    switch (effScope) {
      case TargetScopeMode.all:
        return List<AiTargetHost>.from(allHosts);
      case TargetScopeMode.group:
        final grp = state.groups.where((g) => g.id == state.activeGroupId);
        if (grp.isNotEmpty) {
          final idSet = grp.first.hostIds.toSet();
          return allHosts.where((h) => idSet.contains(h.id)).toList();
        }
        return const <AiTargetHost>[];
      case TargetScopeMode.selected:
        final idSet = effIds.toSet();
        return allHosts.where((h) => idSet.contains(h.id)).toList();
      case TargetScopeMode.single:
        if (allHosts.isEmpty) return const <AiTargetHost>[];
        final id = effIds.isNotEmpty ? effIds.first : allHosts.first.id;
        final match = allHosts.where((h) => h.id == id);
        return <AiTargetHost>[match.isNotEmpty ? match.first : allHosts.first];
    }
  }

  String _buildSystemPrompt(
    List<AiTargetHost> allHosts,
    List<AiTargetHost> activeTargets,
  ) {
    final globalMem = getMemoryFor('__global__');
    final buf = StringBuffer()
      ..writeln('You are AI NetController Companion on mobile, controlling one, selected, or all LAN PCs while honoring each PC’s individual persistent memory.')
      ..writeln('Active Scope: ${state.scope.name.toUpperCase()} (${activeTargets.map((h) => h.id).join(', ')})')
      ..writeln('Autonomy Mode: ${state.autonomy.name}')
      ..writeln('\n[FLEET & PER-PC MEMORY]');
    for (final h in allHosts) {
      final tag = activeTargets.any((a) => a.id == h.id) ? '[TARGETED]' : '[unselected]';
      final mem = getMemoryFor(h.id);
      final defs = mem.defaults.isEmpty
          ? 'none'
          : mem.defaults.entries.map((e) => '${e.key}=${e.value.name}(${e.value.id})').join(', ');
      final facts = mem.facts.isEmpty ? 'none' : mem.facts.take(8).join('; ');
      buf.writeln('- $tag id="${h.id}" name="${h.name}" ip=${h.ip} os=${h.osName} online=${h.isOnline} cpu=${h.cpuUsage}% ram=${h.ramUsage}%');
      buf.writeln('  Defaults: $defs | Facts: $facts');
    }
    if (globalMem.facts.isNotEmpty) {
      buf.writeln('\n[GLOBAL FLEET MEMORY]: ${globalMem.facts.join('; ')}');
    }
    buf.writeln('''
\n[TOOL CALLING PROTOCOL]
Emit JSON tool blocks on their own line when taking actions:
[TOOL:{"tool":"<name>","args":{...}}]

Tools:
- launch_app: {"targets":"ACTIVE"|["HOST_ID"],"category":"browser"|"editor"|"terminal"|"media"|"utility","app_id?":"zen","url?":"https://...","remember?":true}
  IMPORTANT: For "open the browser", ALWAYS call launch_app with {"targets":"ACTIVE","category":"browser"} (never shell_exec). The PC uses its saved default or returns a clickable choice list!
- discover_apps: {"targets":"ACTIVE"|["HOST_ID"],"category?":"browser"}
- shell_exec: {"targets":"ACTIVE"|["HOST_ID"],"command":"..."}
- media_control: {"targets":"ACTIVE"|["HOST_ID"],"command":"play_pause"|"volume_up"|"volume_down"|"mute"|"next"|"prev"|"lock_pc"}
- keyboard_type: {"targets":"ACTIVE"|["HOST_ID"],"text":"...","press_enter":true}
- keyboard_hotkey: {"targets":"ACTIVE"|["HOST_ID"],"keys":["ctrl","shift","esc"]}
- capture_screen: {"targets":"ACTIVE"|["HOST_ID"]}
- host_health: {"targets":"ACTIVE"|["HOST_ID"]}
- clipboard_read: {"targets":"ACTIVE"|["HOST_ID"]}
- clipboard_write: {"targets":"ACTIVE"|["HOST_ID"],"text":"..."}
- wol_wake: {"targets":"ACTIVE"|["HOST_ID"]}
- memory_set_default: {"target":"HOST_ID","category":"browser","app_id":"zen","app_name":"Zen Browser"}
- memory_save: {"target":"HOST_ID"|"GLOBAL","fact":"..."}
- memory_forget: {"target":"HOST_ID"|"GLOBAL","query":"...","category?":"browser"}''');
    return buf.toString();
  }

  List<({String tool, Map<String, dynamic> args})> _parseToolCalls(String text) {
    final List<({String tool, Map<String, dynamic> args})> out = [];
    const marker = '[TOOL:';
    int pos = 0;
    while (pos < text.length) {
      final idx = text.indexOf(marker, pos);
      if (idx < 0) break;
      final jsonStart = text.indexOf('{', idx + marker.length);
      if (jsonStart < 0) break;
      int depth = 0;
      bool inStr = false;
      bool escaped = false;
      int endIdx = -1;
      for (int i = jsonStart; i < text.length; i++) {
        final ch = text[i];
        if (inStr) {
          if (escaped) {
            escaped = false;
          } else if (ch == r'\') {
            escaped = true;
          } else if (ch == '"') {
            inStr = false;
          }
        } else {
          if (ch == '"') {
            inStr = true;
          } else if (ch == '{') {
            depth++;
          } else if (ch == '}') {
            depth--;
            if (depth == 0) {
              endIdx = i;
              break;
            }
          }
        }
      }
      if (endIdx > jsonStart) {
        try {
          final parsed = jsonDecode(text.substring(jsonStart, endIdx + 1));
          if (parsed is Map && parsed['tool'] is String) {
            out.add((
              tool: parsed['tool'].toString().trim().toLowerCase(),
              args: parsed['args'] is Map
                  ? Map<String, dynamic>.from(parsed['args'] as Map)
                  : <String, dynamic>{},
            ));
          }
        } catch (_) {}
        pos = endIdx + 1;
      } else {
        break;
      }
    }
    return out.take(8).toList();
  }

  /// Strips balanced `[TOOL:{...}]` blocks (including nested JSON objects/brackets).
  String _stripToolTags(String text) {
    const marker = '[TOOL:';
    final StringBuffer out = StringBuffer();
    int pos = 0;
    while (pos < text.length) {
      final idx = text.indexOf(marker, pos);
      if (idx < 0) {
        out.write(text.substring(pos));
        break;
      }
      final jsonStart = text.indexOf('{', idx + marker.length);
      if (jsonStart < 0) {
        out.write(text.substring(pos));
        break;
      }
      int depth = 0;
      bool inStr = false;
      bool escaped = false;
      int endIdx = -1;
      for (int i = jsonStart; i < text.length; i++) {
        final ch = text[i];
        if (inStr) {
          if (escaped) {
            escaped = false;
          } else if (ch == r'\') {
            escaped = true;
          } else if (ch == '"') {
            inStr = false;
          }
        } else {
          if (ch == '"') {
            inStr = true;
          } else if (ch == '{') {
            depth++;
          } else if (ch == '}') {
            depth--;
            if (depth == 0) {
              endIdx = i;
              break;
            }
          }
        }
      }
      if (endIdx > jsonStart) {
        out.write(text.substring(pos, idx));
        int nextPos = endIdx + 1;
        if (nextPos < text.length && text[nextPos] == ']') {
          nextPos++;
        }
        pos = nextPos;
      } else {
        out.write(text.substring(pos));
        break;
      }
    }
    return out
        .toString()
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  /// Validates an optional `launch_app` URL so only `http://` and `https://`
  /// destinations with a non-empty host can ever be passed to a remote host PC.
  static String? sanitizeLaunchUrl(String? rawUrl) {
    if (rawUrl == null) return null;
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.trim().isEmpty) {
      return null;
    }
    return uri.toString();
  }

  // -------------------------------------------------------------------
  // PARALLEL MULTI-PC TOOL EXECUTION & WOL
  // -------------------------------------------------------------------
  static Future<bool> sendWolMagicPacket(String mac) async {
    final macBytes = NetworkValidators.parseMacBytes(mac);
    if (macBytes == null) return false;
    final List<int> pkt = <int>[
      ...List<int>.filled(6, 0xFF),
      for (int i = 0; i < 16; i++) ...macBytes,
    ];
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock.broadcastEnabled = true;
      sock.send(pkt, InternetAddress('255.255.255.255'), 9);
      return true;
    } catch (_) {
      return false;
    } finally {
      sock?.close();
    }
  }

  Future<
      ({
        List<PerHostActionResult> results,
        List<DisambiguationCardData> disambiguations,
        List<MemoryEventChip> memoryEvents,
        List<VisionAttachment> images,
      })> executeToolOnTargets({
    required String tool,
    required Map<String, dynamic> args,
    required List<AiTargetHost> targets,
    required List<AiTargetHost> allHosts,
  }) async {
    final List<DisambiguationCardData> disambigs = <DisambiguationCardData>[];
    final List<MemoryEventChip> memEvents = <MemoryEventChip>[];
    final List<VisionAttachment> images = <VisionAttachment>[];

    // Memory tools
    if (tool == 'memory_save' ||
        tool == 'memory_set_default' ||
        tool == 'memory_forget') {
      final rawTarget = (args['target'] ?? (targets.isNotEmpty ? targets.first.id : '__global__'))
          .toString()
          .trim();
      final isGlobal = rawTarget.toUpperCase() == 'GLOBAL' || rawTarget == '__global__';
      final hostMatch = isGlobal
          ? null
          : allHosts.where((h) =>
              h.id.toLowerCase() == rawTarget.toLowerCase() ||
              h.name.toLowerCase() == rawTarget.toLowerCase());
      final AiTargetHost? hostObj =
          hostMatch != null && hostMatch.isNotEmpty ? hostMatch.first : (targets.isNotEmpty ? targets.first : null);
      final String memId = isGlobal ? '__global__' : (hostObj?.id ?? rawTarget);
      final String memLabel = isGlobal ? 'All PCs (Global)' : (hostObj?.name ?? memId);

      if (tool == 'memory_set_default') {
        final cat = (args['category'] ?? 'browser').toString().toLowerCase();
        final prev = getMemoryFor(memId).defaults[cat];
        final appMap = <String, dynamic>{
          'id': (args['app_id'] ?? args['app_name'] ?? 'app').toString().toLowerCase(),
          'name': (args['app_name'] ?? args['app_id'] ?? 'App').toString(),
          'category': cat,
        };
        final synced = await updateHostMemoryHybrid(
          memId,
          {'op': 'set_default', 'category': cat, 'app': appMap},
          host: hostObj,
        );
        memEvents.add(MemoryEventChip(
          id: _nextId('mem'),
          hostId: memId,
          summary: 'Default $cat on $memLabel → ${appMap['name']}',
          undoPatch: prev != null
              ? {'op': 'set_default', 'category': cat, 'app': prev.toMap()}
              : {'op': 'clear_default', 'category': cat},
        ));
        return (
          results: [
            PerHostActionResult(
              hostId: memId,
              hostName: memLabel,
              hostIp: hostObj?.ip ?? 'local',
              status: 'success',
              summary: 'Saved default $cat (${synced ? 'synced to PC' : 'cached locally'})',
            )
          ],
          disambiguations: disambigs,
          memoryEvents: memEvents,
          images: images,
        );
      }

      if (tool == 'memory_save') {
        final fact = (args['fact'] ?? '').toString().trim();
        final synced = await updateHostMemoryHybrid(
          memId,
          {'op': 'add_fact', 'fact': fact},
          host: hostObj,
        );
        memEvents.add(MemoryEventChip(
          id: _nextId('mem'),
          hostId: memId,
          summary: 'Remembered on $memLabel: "$fact"',
          undoPatch: {'op': 'remove_fact', 'fact': fact},
        ));
        return (
          results: [
            PerHostActionResult(
              hostId: memId,
              hostName: memLabel,
              hostIp: hostObj?.ip ?? 'local',
              status: 'success',
              summary: 'Saved memory (${synced ? 'synced to PC' : 'cached locally'})',
            )
          ],
          disambiguations: disambigs,
          memoryEvents: memEvents,
          images: images,
        );
      }

      final cat = (args['category'] ?? '').toString().toLowerCase();
      final query = (args['query'] ?? '').toString().trim();
      if (cat.isNotEmpty) {
        await updateHostMemoryHybrid(memId, {'op': 'clear_default', 'category': cat}, host: hostObj);
      } else if (query.isNotEmpty) {
        await updateHostMemoryHybrid(memId, {'op': 'remove_fact', 'fact': query}, host: hostObj);
      }
      memEvents.add(MemoryEventChip(
        id: _nextId('mem'),
        hostId: memId,
        summary: 'Removed memory on $memLabel',
      ));
      return (
        results: [
          PerHostActionResult(
            hostId: memId,
            hostName: memLabel,
            hostIp: hostObj?.ip ?? 'local',
            status: 'success',
            summary: 'Updated memory on $memLabel',
          )
        ],
        disambiguations: disambigs,
        memoryEvents: memEvents,
        images: images,
      );
    }

    // Parallel fan-out across targeted PCs
    final List<PerHostActionResult> results = await Future.wait(
      targets.map((host) async {
        if (tool == 'wol_wake') {
          final ok = await sendWolMagicPacket(host.mac);
          return PerHostActionResult(
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: ok ? 'success' : 'error',
            summary: ok ? 'Sent WoL Magic Packet (${host.mac})' : 'Invalid or missing MAC address',
          );
        }

        if (!host.isOnline) {
          final wakeable = NetworkValidators.parseMacBytes(host.mac) != null;
          return PerHostActionResult(
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'offline',
            summary: '${host.name} is offline/sleeping',
            wakeable: wakeable,
            mac: host.mac,
          );
        }

        if (host.sharedSecret.trim().isEmpty) {
          return PerHostActionResult(
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'error',
            summary: 'Pair ${host.name} first before controlling it.',
          );
        }

        final client = _acquireClient(host);
        client.retain();
        try {
          if (tool == 'discover_apps') {
            final rpc = await client.discoverApps(
              category: args['category']?.toString(),
              forceRefresh: true,
            );
            if (rpc['ok'] != true) {
              return PerHostActionResult(
                hostId: host.id,
                hostName: host.name,
                hostIp: host.ip,
                status: 'error',
                summary: (rpc['error'] ?? 'App scan failed').toString(),
              );
            }
            final apps = (rpc['apps'] as List? ?? const [])
                .whereType<Map>()
                .map(AppCandidate.fromMap)
                .toList();
            final currMem = getMemoryFor(host.id);
            await _saveMemoryLocal(host.id, currMem.copyWith(discoveredApps: apps));
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'success',
              summary: 'Found ${apps.length} installed apps',
              output: apps.map((a) => '${a.name} (${a.id}/${a.category})').join(', '),
            );
          }

          if (tool == 'launch_app') {
            final cat = args['category']?.toString().toLowerCase();
            final String? rawUrl = args['url']?.toString();
            String? safeUrl;
            if (rawUrl != null && rawUrl.trim().isNotEmpty) {
              safeUrl = sanitizeLaunchUrl(rawUrl);
              if (safeUrl == null) {
                return PerHostActionResult(
                  hostId: host.id,
                  hostName: host.name,
                  hostIp: host.ip,
                  status: 'blocked',
                  summary: 'Blocked unsafe launch URL (only http:// and https:// allowed).',
                );
              }
            }
            String? appId = args['app_id']?.toString();
            String? appName = args['app_name']?.toString();
            if ((appId == null || appId.isEmpty) &&
                (appName == null || appName.isEmpty) &&
                cat != null) {
              final saved = getMemoryFor(host.id).defaults[cat];
              if (saved != null) {
                appId = saved.id;
                appName = saved.name;
              }
            }
            final rpc = await client.launchApp(
              category: cat,
              appId: appId,
              appName: appName,
              url: safeUrl,
              remember: args['remember'] == true,
            );
            if (rpc['needs_choice'] == true && rpc['choices'] is List) {
              final choices = (rpc['choices'] as List)
                  .whereType<Map>()
                  .map(AppCandidate.fromMap)
                  .toList();
              disambigs.add(DisambiguationCardData(
                id: _nextId('choice-${host.id}'),
                hostId: host.id,
                hostName: host.name,
                category: (rpc['category'] ?? cat ?? 'browser').toString(),
                url: sanitizeLaunchUrl((rpc['url'] ?? safeUrl)?.toString()),
                choices: choices,
              ));
              return PerHostActionResult(
                hostId: host.id,
                hostName: host.name,
                hostIp: host.ip,
                status: 'needs_choice',
                summary: 'Multiple ${rpc['category'] ?? cat ?? 'apps'} found — choose default below',
              );
            }
            if (rpc['blocked_by_view_only'] == true) {
              return PerHostActionResult(
                hostId: host.id,
                hostName: host.name,
                hostIp: host.ip,
                status: 'blocked',
                summary: (rpc['error'] ?? 'Blocked by View-Only Mode').toString(),
              );
            }
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: rpc['ok'] == true ? 'success' : 'error',
              summary: (rpc['summary'] ?? rpc['error'] ?? 'Launch finished').toString(),
            );
          }

          if (tool == 'capture_screen') {
            final rpc = await client.captureVisionSnapshot();
            if (rpc['ok'] == true && (rpc['image_base64'] ?? '').toString().isNotEmpty) {
              images.add(VisionAttachment(
                hostId: host.id,
                hostName: host.name,
                mime: (rpc['mime'] ?? 'image/jpeg').toString(),
                base64: rpc['image_base64'].toString(),
              ));
              return PerHostActionResult(
                hostId: host.id,
                hostName: host.name,
                hostIp: host.ip,
                status: 'success',
                summary: 'Captured live screen snapshot',
              );
            }
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'error',
              summary: (rpc['error'] ?? 'Snapshot failed').toString(),
            );
          }

          if (tool == 'host_health') {
            final rpc = await client.getHealthSnapshot();
            if (rpc['ok'] == true && rpc['health'] is Map) {
              final h = rpc['health'] as Map;
              final anom = (h['anomalies'] as List? ?? const []).join('; ');
              return PerHostActionResult(
                hostId: host.id,
                hostName: host.name,
                hostIp: host.ip,
                status: 'success',
                summary:
                    'CPU ${h['cpu_percent'] ?? '?'}% · RAM ${h['ram_percent'] ?? '?'}% · Disk ${h['disk_percent'] ?? '?'}%${anom.isNotEmpty ? ' · ⚠ $anom' : ' · Healthy'}',
                output: jsonEncode(h),
              );
            }
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'error',
              summary: (rpc['error'] ?? 'Health probe failed').toString(),
            );
          }

          if (tool == 'clipboard_read') {
            final rpc = await client.readHostClipboard();
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: rpc['ok'] == true ? 'success' : 'error',
              summary: rpc['ok'] == true
                  ? 'Read ${(rpc['text'] ?? '').toString().length} chars'
                  : (rpc['error'] ?? 'Clipboard read failed').toString(),
              output: (rpc['text'] ?? '').toString(),
            );
          }

          if (tool == 'clipboard_write') {
            final rpc = await client.writeHostClipboard((args['text'] ?? '').toString());
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: rpc['ok'] == true ? 'success' : 'error',
              summary: rpc['ok'] == true
                  ? 'Pushed clipboard text'
                  : (rpc['error'] ?? 'Clipboard write failed').toString(),
            );
          }

          if (tool == 'shell_exec') {
            final res = await client.executeCommand((args['command'] ?? '').toString());
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: res.isSuccess ? 'success' : 'error',
              summary: 'Exit ${res.exitCode}: ${res.command}',
              output: res.output.length > 2500 ? res.output.substring(0, 2500) : res.output,
            );
          }

          if (tool == 'media_control') {
            await client.ensureConnected();
            final ok = client.sendAudioCommand((args['command'] ?? 'play_pause').toString());
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: ok ? 'success' : 'error',
              summary: ok ? 'Sent media command: ${args['command']}' : 'Failed to send audio packet',
            );
          }

          if (tool == 'keyboard_type' || tool == 'keyboard_hotkey') {
            await client.ensureConnected();
            final payload = tool == 'keyboard_type'
                ? <String, dynamic>{
                    'action': 'type',
                    'text': (args['text'] ?? '').toString(),
                    'press_enter': args['press_enter'] != false,
                  }
                : <String, dynamic>{
                    'action': 'hotkey',
                    'keys': args['keys'] is List ? args['keys'] : <String>['ctrl', 'c'],
                  };
            final ok = client.sendEncrypted(
              BinaryOpcode.input,
              utf8.encode(jsonEncode(payload)),
            );
            return PerHostActionResult(
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: ok ? 'success' : 'error',
              summary: ok ? 'Delivered $tool' : 'Failed to transmit input',
            );
          }

          return PerHostActionResult(
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'error',
            summary: 'Unsupported tool: $tool',
          );
        } catch (e) {
          return PerHostActionResult(
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'error',
            summary: e.toString(),
          );
        } finally {
          client.release();
        }
      }),
    );

    return (
      results: results,
      disambiguations: disambigs,
      memoryEvents: memEvents,
      images: images,
    );
  }

  // -------------------------------------------------------------------
  // MAIN AGENTIC CHAT LOOP (UP TO 5 BOUNDED STEPS)
  // -------------------------------------------------------------------

  /// Evaluates whether a tool call may execute automatically under [autonomy].
  /// Destructive `shell_exec` commands (matching [NetworkValidators.inspectCommandRisk])
  /// and scope-expanding calls ALWAYS require explicit operator approval — even in `fullAuto`.
  static bool shouldAutoRunTool({
    required String tool,
    required Map<String, dynamic> args,
    required AutonomyMode autonomy,
    required bool scopeExpansion,
  }) {
    if (scopeExpansion) return false;
    if (tool == 'shell_exec') {
      final String cmd = (args['command'] ?? '').toString();
      if (NetworkValidators.inspectCommandRisk(cmd) != null) {
        return false;
      }
    }
    final bool isReadOnly = const {
      'discover_apps',
      'capture_screen',
      'host_health',
      'clipboard_read',
    }.contains(tool);
    if (isReadOnly) return true;
    if (autonomy == AutonomyMode.fullAuto) return true;
    final bool isSafeSmartAuto = tool.startsWith('memory_') ||
        tool == 'launch_app' ||
        tool == 'wol_wake' ||
        (tool == 'media_control' &&
            args['command']?.toString().toLowerCase() != 'lock_pc');
    return autonomy == AutonomyMode.smartAuto && isSafeSmartAuto;
  }

  /// Resolves the target Host PC for an encrypted `hostRelay` model, strictly
  /// preferring the configured `relayHostIp` (+ `relayHostPort`) before falling back.
  static AiTargetHost? resolveRelayHost(
    AiModelOption model,
    List<AiTargetHost> allHosts,
  ) {
    final String? desiredIp = model.relayHostIp?.trim();
    if (desiredIp != null && desiredIp.isNotEmpty) {
      for (final h in allHosts) {
        if (h.ip.trim() == desiredIp &&
            (model.relayHostPort == null || h.wsPort == model.relayHostPort)) {
          return h;
        }
      }
      for (final h in allHosts) {
        if (h.ip.trim() == desiredIp) return h;
      }
    }
    for (final h in allHosts) {
      if (h.isOnline && h.sharedSecret.trim().isNotEmpty) return h;
    }
    for (final h in allHosts) {
      if (h.isOnline) return h;
    }
    return null;
  }

  Future<void> sendMessage(
    String rawText, {
    required List<AiTargetHost> allHosts,
    TargetScopeMode? scopeOverride,
  }) async {
    final text = rawText.trim();
    if (text.isEmpty || state.isBusy || !mounted) return;

    final startWatch = Stopwatch()..start();
    final activeTargets = resolveActiveTargets(
      allHosts,
      userMessage: text,
      scopeOverride: scopeOverride,
    );
    final onlineTargets = activeTargets.where((h) => h.isOnline).toList();
    final offlineWakeables = activeTargets
        .where((h) => !h.isOnline && NetworkValidators.parseMacBytes(h.mac) != null)
        .map((h) => (hostId: h.id, hostName: h.name, mac: h.mac))
        .toList();

    final List<VisionAttachment> initialImages = List<VisionAttachment>.from(state.stagedImages);
    final bool grabScreen = state.attachVisionNext;
    state = state.copyWith(
      isBusy: true,
      attachVisionNext: false,
      stagedImages: const <VisionAttachment>[],
      clearDraftPrompt: true,
      clearStatusBanner: true,
    );

    if (grabScreen && onlineTargets.isNotEmpty) {
      final snapOut = await executeToolOnTargets(
        tool: 'capture_screen',
        args: const <String, dynamic>{},
        targets: onlineTargets.take(2).toList(),
        allHosts: allHosts,
      );
      if (!mounted) return;
      initialImages.addAll(snapOut.images);
    }

    final userMsg = AiChatMessage(
      id: _nextId('u'),
      isUser: true,
      content: text,
      timestamp: DateTime.now(),
      images: initialImages,
    );
    final historyWithUser = _trimMessages([...state.messages, userMsg]);
    state = state.copyWith(messages: historyWithUser);

    HostConnectionClient? relayClient;
    try {
      final model = state.activeModel;
      final String? apiKey = appSecretStore.getAiApiKey('model:${model.id}') ??
          appSecretStore.getAiApiKey(model.provider.wireKey);
      final String? epOverride = state.providerEndpoints[model.provider.wireKey];
      if (model.provider == AiProviderId.hostRelay) {
        final relayHost = resolveRelayHost(model, allHosts);
        if (relayHost != null) {
          relayClient = _acquireClient(relayHost)..retain();
        }
      }

      final systemPrompt = _buildSystemPrompt(allHosts, activeTargets);
      final List<Map<String, dynamic>> workingMsgs = historyWithUser
          .skip(historyWithUser.length > 16 ? historyWithUser.length - 16 : 0)
          .map((m) => <String, dynamic>{
                'role': m.isUser ? 'user' : 'assistant',
                'content': m.content,
                if (m.images.isNotEmpty)
                  'images': m.images
                      .map((i) => <String, dynamic>{'mime': i.mime, 'base64': i.base64})
                      .toList(),
              })
          .toList();

      final List<AiActionPlanStep> planSteps = <AiActionPlanStep>[];
      final List<DisambiguationCardData> disambigs = <DisambiguationCardData>[];
      final List<MemoryEventChip> memEvents = <MemoryEventChip>[];
      final List<VisionAttachment> capturedImgs = List<VisionAttachment>.from(initialImages);
      final Set<String> activeIdSet = activeTargets.map((h) => h.id).toSet();
      final bool mentionedExplicitly = RegExp(r'@[A-Za-z0-9._-]+').hasMatch(text);

      String finalReply = '';
      int stepsExecuted = 0;
      const int maxSteps = 5;

      for (int step = 0; step < maxSteps; step++) {
        stepsExecuted = step + 1;
        final rawReply = await AiProviderClient.completeChat(
          model: model,
          systemInstruction: systemPrompt,
          messages: workingMsgs,
          apiKey: apiKey,
          providerEndpointOverride: epOverride,
          relayClient: relayClient,
        );
        if (!mounted) return;
        final calls = _parseToolCalls(rawReply);
        if (calls.isEmpty) {
          finalReply = _stripToolTags(rawReply);
          break;
        }

        final List<String> observations = <String>[];
        final List<VisionAttachment> stepImgs = <VisionAttachment>[];
        bool queuedPlan = false;
        bool hasDisambig = false;

        for (final call in calls) {
          List<AiTargetHost> callTargets = activeTargets;
          bool scopeExpansion = false;
          final rawT = call.args['targets'] ??
              (call.args['target'] != null ? [call.args['target']] : 'ACTIVE');
          if (rawT is List && rawT.isNotEmpty && rawT.first != 'ACTIVE') {
            final matched = <AiTargetHost>[];
            for (final tid in rawT) {
              final s = tid.toString().trim().toLowerCase();
              for (final h in allHosts) {
                if (h.id.toLowerCase() == s || h.name.toLowerCase() == s) {
                  matched.add(h);
                  break;
                }
              }
            }
            if (matched.isNotEmpty) {
              callTargets = matched;
              scopeExpansion = !mentionedExplicitly &&
                  matched.any((h) => !activeIdSet.contains(h.id));
            }
          }

          final bool isSafeSmartAuto = const {
                'discover_apps',
                'capture_screen',
                'host_health',
                'clipboard_read',
              }.contains(call.tool) ||
              call.tool.startsWith('memory_') ||
              call.tool == 'launch_app' ||
              call.tool == 'wol_wake' ||
              (call.tool == 'media_control' &&
                  call.args['command']?.toString().toLowerCase() != 'lock_pc');
          final bool autoRun = shouldAutoRunTool(
            tool: call.tool,
            args: call.args,
            autonomy: state.autonomy,
            scopeExpansion: scopeExpansion,
          );

          final String stepId = _nextId('step');
          final String label = _formatLabel(call.tool, call.args);

          if (!autoRun) {
            queuedPlan = true;
            planSteps.add(AiActionPlanStep(
              id: stepId,
              tool: call.tool,
              label: label,
              args: call.args,
              targetHostIds: callTargets.map((h) => h.id).toList(),
              targetNames: callTargets.map((h) => h.name).toList(),
              risk: scopeExpansion || call.tool == 'shell_exec' ? 'high' : 'moderate',
              scopeExpansion: scopeExpansion,
              status: 'pending',
            ));
            observations.add('[QUEUED FOR APPROVAL] $label');
            continue;
          }

          final out = await executeToolOnTargets(
            tool: call.tool,
            args: call.args,
            targets: callTargets,
            allHosts: allHosts,
          );
          if (!mounted) return;
          disambigs.addAll(out.disambiguations);
          memEvents.addAll(out.memoryEvents);
          capturedImgs.addAll(out.images);
          stepImgs.addAll(out.images);
          if (out.disambiguations.isNotEmpty) hasDisambig = true;

          final allOk = out.results.every((r) => r.status == 'success');
          final anyOk = out.results.any((r) => r.status == 'success');
          planSteps.add(AiActionPlanStep(
            id: stepId,
            tool: call.tool,
            label: label,
            args: call.args,
            targetHostIds: callTargets.map((h) => h.id).toList(),
            targetNames: callTargets.map((h) => h.name).toList(),
            risk: isSafeSmartAuto ? 'safe' : 'moderate',
            status: allOk ? 'executed' : (anyOk ? 'partial' : 'failed'),
            results: out.results,
          ));

          observations.add(
            '[TOOL RESULT: ${call.tool}]\n'
            '${out.results.map((r) => '- ${r.hostName}: ${r.status.toUpperCase()} — ${r.summary}${r.output != null ? '\n  ${r.output!.length > 900 ? r.output!.substring(0, 900) : r.output!}' : ''}').join('\n')}',
          );
        }

        if (queuedPlan || hasDisambig || step == maxSteps - 1) {
          final cleaned = _stripToolTags(rawReply);
          finalReply = cleaned.isNotEmpty
              ? cleaned
              : hasDisambig
                  ? 'Multiple apps detected. Pick which one to open and remember as default below:'
                  : queuedPlan
                      ? 'Review the execution plan below and tap Execute to confirm:'
                      : observations.join('\n\n');
          break;
        }

        workingMsgs.add(<String, dynamic>{'role': 'assistant', 'content': rawReply});
        workingMsgs.add(<String, dynamic>{
          'role': 'user',
          'content':
              '[SYSTEM TOOL OBSERVATIONS — Step ${step + 1}/$maxSteps]\n${observations.join('\n\n')}\nSummarize results concisely or call another tool only if required.',
          if (stepImgs.isNotEmpty)
            'images': stepImgs
                .map((i) => <String, dynamic>{'mime': i.mime, 'base64': i.base64})
                .toList(),
        });
      }

      startWatch.stop();
      if (!mounted) return;
      final botMsg = AiChatMessage(
        id: _nextId('b'),
        isUser: false,
        content: finalReply.isEmpty ? 'Done.' : finalReply,
        timestamp: DateTime.now(),
        modelUsed: model.name,
        durationMs: startWatch.elapsedMilliseconds,
        stepsExecuted: stepsExecuted,
        planSteps: planSteps,
        disambiguations: disambigs,
        memoryEvents: memEvents,
        images: capturedImgs,
        offlineWakeables: offlineWakeables,
      );
      state = state.copyWith(
        messages: _trimMessages([...state.messages, botMsg]),
        isBusy: false,
      );
    } catch (e) {
      if (!mounted) return;
      state = state.copyWith(
        messages: _trimMessages([
          ...state.messages,
          AiChatMessage(
            id: _nextId('e'),
            isUser: false,
            content: '⚠️ AI Engine error: $e',
            timestamp: DateTime.now(),
            modelUsed: state.selectedModelId,
          ),
        ]),
        isBusy: false,
      );
    } finally {
      relayClient?.release();
    }
  }

  Future<void> resolveChoiceCard({
    required String messageId,
    required DisambiguationCardData card,
    required AppCandidate chosen,
    required bool remember,
    required List<AiTargetHost> allHosts,
  }) async {
    final hostMatch = allHosts.where((h) => h.id == card.hostId);
    if (hostMatch.isEmpty) return;
    final host = hostMatch.first;

    final out = await executeToolOnTargets(
      tool: 'launch_app',
      args: <String, dynamic>{
        'category': card.category,
        'app_id': chosen.id,
        'app_name': chosen.name,
        if (card.url != null) 'url': card.url,
        'remember': remember,
      },
      targets: <AiTargetHost>[host],
      allHosts: allHosts,
    );
    if (!mounted) return;

    final bool launched =
        out.results.isNotEmpty && out.results.first.status == 'success';
    if (!launched) {
      state = state.copyWith(
        statusBanner: out.results.isNotEmpty
            ? out.results.first.summary
            : 'Failed to launch ${chosen.name} on ${host.name}.',
      );
      return;
    }

    MemoryEventChip? chip;
    if (remember) {
      // `launch_app` with `remember: true` already persisted the default on the
      // host agent; update local cache only to avoid a duplicate host RPC.
      await updateHostMemoryHybrid(
        host.id,
        {'op': 'set_default', 'category': card.category, 'app': chosen.toMap()},
      );
      if (!mounted) return;
      chip = MemoryEventChip(
        id: _nextId('mem'),
        hostId: host.id,
        summary: 'Default ${card.category} on ${host.name} → ${chosen.name}',
        undoPatch: {'op': 'clear_default', 'category': card.category},
      );
    }

    state = state.copyWith(
      statusBanner: out.results.first.summary,
      messages: state.messages.map((m) {
        if (m.id != messageId) return m;
        return m.copyWith(
          disambiguations: m.disambiguations
              .map((d) => d.id == card.id
                  ? d.copyWith(resolved: true, chosenAppName: chosen.name)
                  : d)
              .toList(),
          memoryEvents: chip != null ? [...m.memoryEvents, chip] : m.memoryEvents,
        );
      }).toList(),
    );
  }

  Future<void> executeApprovedPlanStep({
    required String messageId,
    required AiActionPlanStep step,
    required List<String> selectedHostIds,
    required List<AiTargetHost> allHosts,
  }) async {
    final targets = allHosts.where((h) => selectedHostIds.contains(h.id)).toList();
    if (targets.isEmpty) return;
    final out = await executeToolOnTargets(
      tool: step.tool,
      args: step.args,
      targets: targets,
      allHosts: allHosts,
    );
    if (!mounted) return;
    final allOk = out.results.every((r) => r.status == 'success');
    final anyOk = out.results.any((r) => r.status == 'success');
    state = state.copyWith(
      messages: state.messages.map((m) {
        if (m.id != messageId) return m;
        return m.copyWith(
          planSteps: m.planSteps
              .map((ps) => ps.id == step.id
                  ? ps.copyWith(
                      status: allOk ? 'executed' : (anyOk ? 'partial' : 'failed'),
                      results: out.results,
                    )
                  : ps)
              .toList(),
          disambiguations: [...m.disambiguations, ...out.disambiguations],
          memoryEvents: [...m.memoryEvents, ...out.memoryEvents],
        );
      }).toList(),
    );
  }

  void cancelPlanStep(String messageId, String stepId) {
    if (!mounted) return;
    state = state.copyWith(
      messages: state.messages.map((m) {
        if (m.id != messageId) return m;
        return m.copyWith(
          planSteps: m.planSteps
              .map((ps) => ps.id == stepId ? ps.copyWith(status: 'cancelled') : ps)
              .toList(),
        );
      }).toList(),
    );
  }

  Future<void> undoMemoryEvent(
    String messageId,
    MemoryEventChip chip,
    List<AiTargetHost> allHosts,
  ) async {
    if (chip.undoPatch.isEmpty) return;
    final hostMatch = allHosts.where((h) => h.id == chip.hostId);
    await updateHostMemoryHybrid(
      chip.hostId,
      chip.undoPatch,
      host: hostMatch.isNotEmpty ? hostMatch.first : null,
    );
    if (!mounted) return;
    state = state.copyWith(
      messages: state.messages.map((m) {
        if (m.id != messageId) return m;
        return m.copyWith(
          memoryEvents: m.memoryEvents
              .map((e) => e.id == chip.id ? e.copyWith(undone: true) : e)
              .toList(),
        );
      }).toList(),
    );
  }

  Future<void> wakeOfflineTargets(
    List<({String hostId, String hostName, String mac})> offlineTargets,
  ) async {
    int sent = 0;
    for (final t in offlineTargets) {
      if (await sendWolMagicPacket(t.mac)) sent++;
    }
    if (!mounted) return;
    state = state.copyWith(
      statusBanner: 'Sent Wake-on-LAN Magic Packet to $sent sleeping PC(s).',
    );
  }

  Future<void> relayClipboard({
    AiTargetHost? sourceHost,
    String? customText,
    required List<AiTargetHost> targets,
  }) async {
    String text = customText ?? '';
    if (text.isEmpty && sourceHost != null) {
      final readRes = await executeToolOnTargets(
        tool: 'clipboard_read',
        args: const <String, dynamic>{},
        targets: [sourceHost],
        allHosts: [sourceHost],
      );
      if (!mounted) return;
      text = readRes.results.isNotEmpty ? (readRes.results.first.output ?? '') : '';
    }
    if (text.isEmpty) {
      if (!mounted) return;
      state = state.copyWith(statusBanner: 'No clipboard content to push.');
      return;
    }
    final writeRes = await executeToolOnTargets(
      tool: 'clipboard_write',
      args: {'text': text},
      targets: targets,
      allHosts: targets,
    );
    if (!mounted) return;
    final okCount = writeRes.results.where((r) => r.status == 'success').length;
    state = state.copyWith(
      statusBanner: 'Synced clipboard to $okCount/${targets.length} PC(s).',
    );
  }

  String _formatLabel(String tool, Map<String, dynamic> args) {
    return switch (tool) {
      'launch_app' =>
        'Open ${args['app_name'] ?? args['app_id'] ?? args['category'] ?? 'app'}',
      'discover_apps' => 'Scan installed ${args['category'] ?? 'apps'}',
      'shell_exec' => 'Shell: ${args['command'] ?? ''}',
      'media_control' => 'Media: ${(args['command'] ?? '').toString().toUpperCase()}',
      'keyboard_type' => 'Type: "${args['text'] ?? ''}"',
      'keyboard_hotkey' => 'Hotkey: ${args['keys']}',
      'capture_screen' => 'Capture live screen snapshot',
      'host_health' => 'Collect live health metrics',
      'clipboard_read' => 'Read host clipboard',
      'clipboard_write' => 'Push clipboard text',
      'wol_wake' => 'Wake-on-LAN',
      'memory_set_default' => 'Remember default ${args['category']}',
      'memory_save' => 'Remember fact',
      'memory_forget' => 'Forget memory',
      _ => tool,
    };
  }
}
