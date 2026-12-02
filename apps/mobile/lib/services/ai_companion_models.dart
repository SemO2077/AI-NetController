/// Immutable data models & built-in multi-provider catalog for the Flutter AI Companion.
library;

enum AiProviderId {
  gemini,
  openai,
  anthropic,
  openrouter,
  groq,
  huggingface,
  deepseek,
  ollama,
  lmstudio,
  llamacpp,
  hostRelay,
  custom,
}

extension AiProviderIdExt on AiProviderId {
  String get wireKey => switch (this) {
        AiProviderId.gemini => 'gemini',
        AiProviderId.openai => 'openai',
        AiProviderId.anthropic => 'anthropic',
        AiProviderId.openrouter => 'openrouter',
        AiProviderId.groq => 'groq',
        AiProviderId.huggingface => 'huggingface',
        AiProviderId.deepseek => 'deepseek',
        AiProviderId.ollama => 'ollama',
        AiProviderId.lmstudio => 'lmstudio',
        AiProviderId.llamacpp => 'llamacpp',
        AiProviderId.hostRelay => 'host_relay',
        AiProviderId.custom => 'custom',
      };

  bool get isSelfHosted =>
      this == AiProviderId.ollama ||
      this == AiProviderId.lmstudio ||
      this == AiProviderId.llamacpp ||
      this == AiProviderId.hostRelay;

  bool get requiresApiKey => !isSelfHosted && this != AiProviderId.custom;

  static AiProviderId fromKey(String raw) {
    final k = raw.trim().toLowerCase();
    for (final v in AiProviderId.values) {
      if (v.wireKey == k) return v;
    }
    return AiProviderId.custom;
  }
}

enum TargetScopeMode { single, selected, all, group }

enum AutonomyMode { askAlways, smartAuto, fullAuto }

class AiProviderDescriptor {
  final AiProviderId id;
  final String name;
  final String category; // cloud_byok | open_source_free | self_hosted
  final String defaultEndpoint;
  final String docsHint;

  const AiProviderDescriptor({
    required this.id,
    required this.name,
    required this.category,
    required this.defaultEndpoint,
    required this.docsHint,
  });
}

class AiModelOption {
  final String id;
  final String name;
  final AiProviderId provider;
  final String description;
  final bool supportsVision;
  final bool isFreeTier;
  final bool isSelfHosted;
  final bool isCustom;
  final String? endpointUrl;
  final String? relayHostIp;
  final int? relayHostPort;
  final String? relayBackend;

  const AiModelOption({
    required this.id,
    required this.name,
    required this.provider,
    required this.description,
    this.supportsVision = false,
    this.isFreeTier = false,
    this.isSelfHosted = false,
    this.isCustom = false,
    this.endpointUrl,
    this.relayHostIp,
    this.relayHostPort,
    this.relayBackend,
  });

  Map<String, dynamic> toMap() => <String, dynamic>{
        'id': id,
        'name': name,
        'provider': provider.wireKey,
        'description': description,
        'supportsVision': supportsVision,
        'isFreeTier': isFreeTier,
        'isSelfHosted': isSelfHosted,
        'isCustom': isCustom,
        if (endpointUrl != null) 'endpointUrl': endpointUrl,
        if (relayHostIp != null) 'relayHostIp': relayHostIp,
        if (relayHostPort != null) 'relayHostPort': relayHostPort,
        if (relayBackend != null) 'relayBackend': relayBackend,
      };

  static AiModelOption? fromMap(Map<dynamic, dynamic> raw) {
    final id = (raw['id'] ?? '').toString().trim();
    final name = (raw['name'] ?? '').toString().trim();
    if (id.isEmpty || name.isEmpty) return null;
    final provider = AiProviderIdExt.fromKey((raw['provider'] ?? 'custom').toString());
    return AiModelOption(
      id: id,
      name: name,
      provider: provider,
      description: (raw['description'] ?? '').toString(),
      supportsVision: raw['supportsVision'] == true,
      isFreeTier: raw['isFreeTier'] == true,
      isSelfHosted: raw['isSelfHosted'] == true || provider.isSelfHosted,
      isCustom: raw['isCustom'] == true,
      endpointUrl: raw['endpointUrl']?.toString(),
      relayHostIp: raw['relayHostIp']?.toString(),
      relayHostPort: raw['relayHostPort'] is num ? (raw['relayHostPort'] as num).toInt() : null,
      relayBackend: raw['relayBackend']?.toString(),
    );
  }
}

class AppCandidate {
  final String id;
  final String name;
  final String category;
  final String executable;
  final String source;

  const AppCandidate({
    required this.id,
    required this.name,
    this.category = 'utility',
    this.executable = '',
    this.source = '',
  });

  Map<String, dynamic> toMap() => <String, dynamic>{
        'id': id,
        'name': name,
        'category': category,
        'executable': executable,
        if (source.isNotEmpty) 'source': source,
      };

  factory AppCandidate.fromMap(Map<dynamic, dynamic> raw) {
    return AppCandidate(
      id: (raw['id'] ?? '').toString(),
      name: (raw['name'] ?? raw['id'] ?? 'App').toString(),
      category: (raw['category'] ?? 'utility').toString(),
      executable: (raw['executable'] ?? '').toString(),
      source: (raw['source'] ?? '').toString(),
    );
  }
}

class HostAiMemory {
  final Map<String, AppCandidate> defaults;
  final List<String> facts;
  final List<String> session;
  final List<AppCandidate> discoveredApps;
  final int updatedAtMs;

  const HostAiMemory({
    this.defaults = const <String, AppCandidate>{},
    this.facts = const <String>[],
    this.session = const <String>[],
    this.discoveredApps = const <AppCandidate>[],
    this.updatedAtMs = 0,
  });

  HostAiMemory copyWith({
    Map<String, AppCandidate>? defaults,
    List<String>? facts,
    List<String>? session,
    List<AppCandidate>? discoveredApps,
    int? updatedAtMs,
  }) =>
      HostAiMemory(
        defaults: defaults ?? this.defaults,
        facts: facts ?? this.facts,
        session: session ?? this.session,
        discoveredApps: discoveredApps ?? this.discoveredApps,
        updatedAtMs: updatedAtMs ?? this.updatedAtMs,
      );

  Map<String, dynamic> toMap() => <String, dynamic>{
        'defaults': defaults.map((k, v) => MapEntry(k, v.toMap())),
        'facts': facts,
        'session': session,
        'discoveredApps': discoveredApps.map((a) => a.toMap()).toList(growable: false),
        'updatedAtMs': updatedAtMs,
      };

  factory HostAiMemory.fromMap(Map<dynamic, dynamic> raw) {
    final Map<String, AppCandidate> defs = <String, AppCandidate>{};
    if (raw['defaults'] is Map) {
      for (final entry in (raw['defaults'] as Map).entries) {
        if (entry.value is Map) {
          defs[entry.key.toString().toLowerCase()] =
              AppCandidate.fromMap(entry.value as Map);
        }
      }
    }
    final dynamic factsRaw = raw['facts'] ?? raw['persistent'];
    final List<String> facts = factsRaw is List
        ? factsRaw.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
        : <String>[];
    final List<String> sess = raw['session'] is List
        ? (raw['session'] as List).map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
        : <String>[];
    final List<AppCandidate> apps = raw['discoveredApps'] is List
        ? (raw['discoveredApps'] as List)
            .whereType<Map>()
            .map((m) => AppCandidate.fromMap(m))
            .toList()
        : <AppCandidate>[];
    final int ts = raw['updatedAtMs'] is num
        ? (raw['updatedAtMs'] as num).toInt()
        : raw['updated_at'] is num
            ? ((raw['updated_at'] as num).toInt() * 1000)
            : 0;
    return HostAiMemory(
      defaults: defs,
      facts: facts,
      session: sess,
      discoveredApps: apps,
      updatedAtMs: ts,
    );
  }
}

class AiHostGroup {
  final String id;
  final String name;
  final List<String> hostIds;

  const AiHostGroup({
    required this.id,
    required this.name,
    required this.hostIds,
  });

  Map<String, dynamic> toMap() => <String, dynamic>{
        'id': id,
        'name': name,
        'hostIds': hostIds,
      };

  factory AiHostGroup.fromMap(Map<dynamic, dynamic> raw) => AiHostGroup(
        id: (raw['id'] ?? '').toString(),
        name: (raw['name'] ?? 'Group').toString(),
        hostIds: raw['hostIds'] is List
            ? (raw['hostIds'] as List).map((e) => e.toString()).toList()
            : <String>[],
      );
}

class AiRoutineModel {
  final String id;
  final String name;
  final String description;
  final String prompt;
  final TargetScopeMode defaultScope;
  final bool isBuiltIn;

  const AiRoutineModel({
    required this.id,
    required this.name,
    required this.description,
    required this.prompt,
    this.defaultScope = TargetScopeMode.selected,
    this.isBuiltIn = false,
  });

  Map<String, dynamic> toMap() => <String, dynamic>{
        'id': id,
        'name': name,
        'description': description,
        'prompt': prompt,
        'defaultScope': defaultScope.name,
        'isBuiltIn': isBuiltIn,
      };

  factory AiRoutineModel.fromMap(Map<dynamic, dynamic> raw) {
    final scopeName = (raw['defaultScope'] ?? 'selected').toString();
    final scope = TargetScopeMode.values.firstWhere(
      (s) => s.name == scopeName,
      orElse: () => TargetScopeMode.selected,
    );
    return AiRoutineModel(
      id: (raw['id'] ?? '').toString(),
      name: (raw['name'] ?? 'Routine').toString(),
      description: (raw['description'] ?? '').toString(),
      prompt: (raw['prompt'] ?? '').toString(),
      defaultScope: scope,
      isBuiltIn: raw['isBuiltIn'] == true,
    );
  }
}

class PerHostActionResult {
  final String hostId;
  final String hostName;
  final String hostIp;
  final String status; // success | needs_choice | offline | blocked | error
  final String summary;
  final String? output;
  final bool wakeable;
  final String? mac;

  const PerHostActionResult({
    required this.hostId,
    required this.hostName,
    required this.hostIp,
    required this.status,
    required this.summary,
    this.output,
    this.wakeable = false,
    this.mac,
  });
}

class DisambiguationCardData {
  final String id;
  final String hostId;
  final String hostName;
  final String category;
  final String? url;
  final List<AppCandidate> choices;
  final bool resolved;
  final String? chosenAppName;

  const DisambiguationCardData({
    required this.id,
    required this.hostId,
    required this.hostName,
    required this.category,
    this.url,
    required this.choices,
    this.resolved = false,
    this.chosenAppName,
  });

  DisambiguationCardData copyWith({bool? resolved, String? chosenAppName}) =>
      DisambiguationCardData(
        id: id,
        hostId: hostId,
        hostName: hostName,
        category: category,
        url: url,
        choices: choices,
        resolved: resolved ?? this.resolved,
        chosenAppName: chosenAppName ?? this.chosenAppName,
      );
}

class AiActionPlanStep {
  final String id;
  final String tool;
  final String label;
  final Map<String, dynamic> args;
  final List<String> targetHostIds;
  final List<String> targetNames;
  final String risk; // safe | moderate | high
  final bool scopeExpansion;
  final String status; // pending | executed | partial | cancelled | failed
  final List<PerHostActionResult> results;

  const AiActionPlanStep({
    required this.id,
    required this.tool,
    required this.label,
    required this.args,
    required this.targetHostIds,
    required this.targetNames,
    required this.risk,
    this.scopeExpansion = false,
    this.status = 'pending',
    this.results = const <PerHostActionResult>[],
  });

  AiActionPlanStep copyWith({
    String? status,
    List<PerHostActionResult>? results,
  }) =>
      AiActionPlanStep(
        id: id,
        tool: tool,
        label: label,
        args: args,
        targetHostIds: targetHostIds,
        targetNames: targetNames,
        risk: risk,
        scopeExpansion: scopeExpansion,
        status: status ?? this.status,
        results: results ?? this.results,
      );
}

class MemoryEventChip {
  final String id;
  final String hostId;
  final String summary;
  final Map<String, dynamic> undoPatch;
  final bool undone;

  const MemoryEventChip({
    required this.id,
    required this.hostId,
    required this.summary,
    this.undoPatch = const <String, dynamic>{},
    this.undone = false,
  });

  MemoryEventChip copyWith({bool? undone}) => MemoryEventChip(
        id: id,
        hostId: hostId,
        summary: summary,
        undoPatch: undoPatch,
        undone: undone ?? this.undone,
      );
}

class VisionAttachment {
  final String hostId;
  final String hostName;
  final String mime;
  final String base64;

  const VisionAttachment({
    required this.hostId,
    required this.hostName,
    this.mime = 'image/jpeg',
    required this.base64,
  });
}

class AiChatMessage {
  final String id;
  final bool isUser;
  final String content;
  final DateTime timestamp;
  final String? modelUsed;
  final int? durationMs;
  final int? stepsExecuted;
  final List<AiActionPlanStep> planSteps;
  final List<DisambiguationCardData> disambiguations;
  final List<MemoryEventChip> memoryEvents;
  final List<VisionAttachment> images;
  final List<({String hostId, String hostName, String mac})> offlineWakeables;

  const AiChatMessage({
    required this.id,
    required this.isUser,
    required this.content,
    required this.timestamp,
    this.modelUsed,
    this.durationMs,
    this.stepsExecuted,
    this.planSteps = const <AiActionPlanStep>[],
    this.disambiguations = const <DisambiguationCardData>[],
    this.memoryEvents = const <MemoryEventChip>[],
    this.images = const <VisionAttachment>[],
    this.offlineWakeables = const <({String hostId, String hostName, String mac})>[],
  });

  AiChatMessage copyWith({
    List<AiActionPlanStep>? planSteps,
    List<DisambiguationCardData>? disambiguations,
    List<MemoryEventChip>? memoryEvents,
    List<VisionAttachment>? images,
  }) =>
      AiChatMessage(
        id: id,
        isUser: isUser,
        content: content,
        timestamp: timestamp,
        modelUsed: modelUsed,
        durationMs: durationMs,
        stepsExecuted: stepsExecuted,
        planSteps: planSteps ?? this.planSteps,
        disambiguations: disambiguations ?? this.disambiguations,
        memoryEvents: memoryEvents ?? this.memoryEvents,
        images: images ?? this.images,
        offlineWakeables: offlineWakeables,
      );
}

const List<AiProviderDescriptor> kDefaultAiProviders = <AiProviderDescriptor>[
  AiProviderDescriptor(
    id: AiProviderId.gemini,
    name: 'Google Gemini',
    category: 'cloud_byok',
    defaultEndpoint: 'https://generativelanguage.googleapis.com',
    docsHint: 'Google AI Studio API key (free tier available)',
  ),
  AiProviderDescriptor(
    id: AiProviderId.openai,
    name: 'OpenAI',
    category: 'cloud_byok',
    defaultEndpoint: 'https://api.openai.com/v1/chat/completions',
    docsHint: 'OpenAI API key (sk-...)',
  ),
  AiProviderDescriptor(
    id: AiProviderId.anthropic,
    name: 'Anthropic Claude',
    category: 'cloud_byok',
    defaultEndpoint: 'https://api.anthropic.com/v1/messages',
    docsHint: 'Anthropic Console key (sk-ant-...)',
  ),
  AiProviderDescriptor(
    id: AiProviderId.openrouter,
    name: 'OpenRouter (Free OSS Tier)',
    category: 'open_source_free',
    defaultEndpoint: 'https://openrouter.ai/api/v1/chat/completions',
    docsHint: 'Includes :free open-source Llama 3.3, Qwen 2.5, DeepSeek-R1 & Gemma 3',
  ),
  AiProviderDescriptor(
    id: AiProviderId.groq,
    name: 'Groq (Fast Free OSS)',
    category: 'open_source_free',
    defaultEndpoint: 'https://api.groq.com/openai/v1/chat/completions',
    docsHint: 'Ultra-fast open-source Llama / DeepSeek free tier',
  ),
  AiProviderDescriptor(
    id: AiProviderId.huggingface,
    name: 'Hugging Face Inference',
    category: 'open_source_free',
    defaultEndpoint: 'https://router.huggingface.co/v1/chat/completions',
    docsHint: 'Open-source models via Hugging Face token (hf_...)',
  ),
  AiProviderDescriptor(
    id: AiProviderId.deepseek,
    name: 'DeepSeek Cloud',
    category: 'cloud_byok',
    defaultEndpoint: 'https://api.deepseek.com/v1/chat/completions',
    docsHint: 'DeepSeek Platform API key',
  ),
  AiProviderDescriptor(
    id: AiProviderId.ollama,
    name: 'Ollama (LAN / Local)',
    category: 'self_hosted',
    defaultEndpoint: 'http://127.0.0.1:11434',
    docsHint: 'Direct LAN Ollama URL (e.g. http://192.168.1.10:11434)',
  ),
  AiProviderDescriptor(
    id: AiProviderId.lmstudio,
    name: 'LM Studio (LAN / Local)',
    category: 'self_hosted',
    defaultEndpoint: 'http://127.0.0.1:1234/v1',
    docsHint: 'Local/LAN LM Studio OpenAI-compatible server',
  ),
  AiProviderDescriptor(
    id: AiProviderId.llamacpp,
    name: 'llama.cpp / vLLM',
    category: 'self_hosted',
    defaultEndpoint: 'http://127.0.0.1:8080/v1',
    docsHint: 'Self-hosted llama-server or vLLM endpoint',
  ),
  AiProviderDescriptor(
    id: AiProviderId.hostRelay,
    name: 'Host-PC AI Relay (WS 0x0B)',
    category: 'self_hosted',
    defaultEndpoint: 'ws://host-agent',
    docsHint: 'Run Ollama / LM Studio on any connected PC over encrypted WebSocket',
  ),
];

const List<AiModelOption> kBuiltInAiModels = <AiModelOption>[
  AiModelOption(
    id: 'gemini-2.5-flash',
    name: 'Gemini 2.5 Flash',
    provider: AiProviderId.gemini,
    description: 'Fast multimodal reasoning + live screen vision',
    supportsVision: true,
  ),
  AiModelOption(
    id: 'gemini-2.5-pro',
    name: 'Gemini 2.5 Pro',
    provider: AiProviderId.gemini,
    description: 'Deep reasoning for multi-PC workflows & audits',
    supportsVision: true,
  ),
  AiModelOption(
    id: 'gpt-4o',
    name: 'OpenAI GPT-4o',
    provider: AiProviderId.openai,
    description: 'Multimodal OpenAI model with screen vision',
    supportsVision: true,
  ),
  AiModelOption(
    id: 'gpt-4o-mini',
    name: 'OpenAI GPT-4o Mini',
    provider: AiProviderId.openai,
    description: 'Fast, low-cost OpenAI assistant with vision',
    supportsVision: true,
  ),
  AiModelOption(
    id: 'claude-sonnet-4-20250514',
    name: 'Claude Sonnet 4',
    provider: AiProviderId.anthropic,
    description: 'Anthropic Claude for systems control & vision',
    supportsVision: true,
  ),
  AiModelOption(
    id: 'deepseek-chat',
    name: 'DeepSeek V3',
    provider: AiProviderId.deepseek,
    description: 'Open-weight DeepSeek cloud model',
  ),
  AiModelOption(
    id: 'meta-llama/llama-3.3-70b-instruct:free',
    name: 'Llama 3.3 70B (OpenRouter Free)',
    provider: AiProviderId.openrouter,
    description: 'Open-source Llama 3.3 on OpenRouter free tier',
    isFreeTier: true,
  ),
  AiModelOption(
    id: 'qwen/qwen-2.5-coder-32b-instruct:free',
    name: 'Qwen 2.5 Coder 32B (OpenRouter Free)',
    provider: AiProviderId.openrouter,
    description: 'Open-source coding & command model (free tier)',
    isFreeTier: true,
  ),
  AiModelOption(
    id: 'deepseek/deepseek-r1:free',
    name: 'DeepSeek-R1 (OpenRouter Free)',
    provider: AiProviderId.openrouter,
    description: 'Open-source reasoning model (free tier)',
    isFreeTier: true,
  ),
  AiModelOption(
    id: 'google/gemma-3-27b-it:free',
    name: 'Gemma 3 27B Vision (OpenRouter Free)',
    provider: AiProviderId.openrouter,
    description: 'Open-source multimodal vision model (free tier)',
    supportsVision: true,
    isFreeTier: true,
  ),
  AiModelOption(
    id: 'llama-3.3-70b-versatile',
    name: 'Llama 3.3 70B (Groq Free)',
    provider: AiProviderId.groq,
    description: 'Ultra-fast open-source Llama 3.3 via Groq',
    isFreeTier: true,
  ),
  AiModelOption(
    id: 'Qwen/Qwen2.5-Coder-32B-Instruct',
    name: 'Qwen 2.5 Coder (Hugging Face)',
    provider: AiProviderId.huggingface,
    description: 'Open-source Qwen via Hugging Face Router',
    isFreeTier: true,
  ),
  AiModelOption(
    id: 'qwen2.5-coder:latest',
    name: 'Qwen 2.5 Coder (Ollama)',
    provider: AiProviderId.ollama,
    description: 'Self-hosted open-source coding & PC control model',
    isSelfHosted: true,
  ),
  AiModelOption(
    id: 'llama3.3:latest',
    name: 'Llama 3.3 (Ollama)',
    provider: AiProviderId.ollama,
    description: 'Self-hosted Meta Llama 3.3 via Ollama',
    isSelfHosted: true,
  ),
  AiModelOption(
    id: 'gemma3:latest',
    name: 'Gemma 3 Vision (Ollama)',
    provider: AiProviderId.ollama,
    description: 'Self-hosted local vision model via Ollama',
    supportsVision: true,
    isSelfHosted: true,
  ),
  AiModelOption(
    id: 'local-model',
    name: 'Active LM Studio Model',
    provider: AiProviderId.lmstudio,
    description: 'Uses whichever GGUF/MLX model is loaded in LM Studio',
    isSelfHosted: true,
  ),
];

const List<AiRoutineModel> kBuiltInAiRoutines = <AiRoutineModel>[
  AiRoutineModel(
    id: 'routine-health-audit',
    name: 'Fleet Health Audit',
    description: 'Inspect CPU, RAM, disk, top processes & anomalies across targeted PCs',
    prompt: 'Run a comprehensive fleet health & anomaly audit on all targeted PCs and suggest fixes.',
    defaultScope: TargetScopeMode.all,
    isBuiltIn: true,
  ),
  AiRoutineModel(
    id: 'routine-open-browser',
    name: 'Open Default Browser',
    description: 'Launch each PC’s remembered browser (or let you pick once)',
    prompt: 'Open the browser on the targeted PC(s) using each PC’s remembered default.',
    defaultScope: TargetScopeMode.selected,
    isBuiltIn: true,
  ),
  AiRoutineModel(
    id: 'routine-morning-workspace',
    name: 'Morning Workspace',
    description: 'Open preferred browser and code editor across targeted PCs',
    prompt: 'Prepare my workspace on the targeted PC(s): open the default browser and default editor.',
    defaultScope: TargetScopeMode.all,
    isBuiltIn: true,
  ),
  AiRoutineModel(
    id: 'routine-mute-all',
    name: 'Mute All PCs',
    description: 'Mute audio across all targeted PCs immediately',
    prompt: 'Mute audio on all targeted PCs now.',
    defaultScope: TargetScopeMode.all,
    isBuiltIn: true,
  ),
  AiRoutineModel(
    id: 'routine-lock-all',
    name: 'Lock Workstations',
    description: 'Lock screen across targeted PCs (asks confirmation in Smart Auto)',
    prompt: 'Lock the screen on all targeted PCs.',
    defaultScope: TargetScopeMode.all,
    isBuiltIn: true,
  ),
];
