import 'package:meta/meta.dart';

/// Supported AI inference providers.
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
    final String k = raw.trim().toLowerCase();
    for (final AiProviderId v in AiProviderId.values) {
      if (v.wireKey == k) return v;
    }
    return AiProviderId.custom;
  }
}

enum AutonomyMode { askAlways, smartAuto, fullAuto }

enum ToolRiskTier { safe, moderate, high }

@immutable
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

@immutable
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

  const AiModelOption({
    required this.id,
    required this.name,
    required this.provider,
    this.description = '',
    this.supportsVision = false,
    this.isFreeTier = false,
    this.isSelfHosted = false,
    this.isCustom = false,
    this.endpointUrl,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'provider': provider.wireKey,
        'description': description,
        'supportsVision': supportsVision,
        'isFreeTier': isFreeTier,
        'isSelfHosted': isSelfHosted,
        'isCustom': isCustom,
        if (endpointUrl != null) 'endpointUrl': endpointUrl,
      };

  static AiModelOption? fromJson(Map<dynamic, dynamic> raw) {
    final String id = (raw['id'] ?? '').toString().trim();
    final String name = (raw['name'] ?? '').toString().trim();
    if (id.isEmpty || name.isEmpty) return null;
    final AiProviderId provider =
        AiProviderIdExt.fromKey((raw['provider'] ?? 'custom').toString());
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
    );
  }
}

@immutable
class AiChatMessage {
  final String role; // 'system' | 'user' | 'assistant'
  final String content;
  final List<({String base64Data, String mimeType})> images;

  const AiChatMessage({
    required this.role,
    required this.content,
    this.images = const <({String base64Data, String mimeType})>[],
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'role': role,
        'content': content,
        if (images.isNotEmpty)
          'images': images
              .map(
                (({String base64Data, String mimeType}) i) => <String, String>{
                  'base64': i.base64Data,
                  'mime': i.mimeType,
                },
              )
              .toList(growable: false),
      };
}

@immutable
class AiToolCall {
  final String tool;
  final Map<String, dynamic> args;

  const AiToolCall({
    required this.tool,
    required this.args,
  });
}

@immutable
class AiActionTag {
  final String action;
  final Map<String, String> params;

  const AiActionTag({
    required this.action,
    required this.params,
  });
}

@immutable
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

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'category': category,
        if (executable.isNotEmpty) 'executable': executable,
        if (source.isNotEmpty) 'source': source,
      };

  factory AppCandidate.fromJson(Map<dynamic, dynamic> raw) {
    return AppCandidate(
      id: (raw['id'] ?? '').toString(),
      name: (raw['name'] ?? raw['id'] ?? 'App').toString(),
      category: (raw['category'] ?? 'utility').toString(),
      executable: (raw['executable'] ?? '').toString(),
      source: (raw['source'] ?? '').toString(),
    );
  }
}

@immutable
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

  Map<String, dynamic> toJson() => <String, dynamic>{
        'defaults': defaults.map((String k, AppCandidate v) => MapEntry(k, v.toJson())),
        'persistent': facts,
        'session': session,
        'discoveredApps':
            discoveredApps.map((AppCandidate a) => a.toJson()).toList(growable: false),
        'updatedAt': updatedAtMs,
      };

  factory HostAiMemory.fromJson(Map<dynamic, dynamic> raw) {
    final Map<String, AppCandidate> defs = <String, AppCandidate>{};
    if (raw['defaults'] is Map) {
      for (final MapEntry<dynamic, dynamic> entry in (raw['defaults'] as Map).entries) {
        final String key = entry.key.toString().trim().toLowerCase();
        if (key.isEmpty ||
            key == '__proto__' ||
            key == 'constructor' ||
            key == 'prototype') {
          continue;
        }
        if (entry.value is Map) {
          defs[key] = AppCandidate.fromJson(entry.value as Map);
        }
      }
    }
    final dynamic factsRaw = raw['facts'] ?? raw['persistent'];
    final List<String> facts = factsRaw is List
        ? factsRaw
            .map((dynamic e) => e.toString().trim())
            .where((String e) => e.isNotEmpty)
            .take(200)
            .toList(growable: false)
        : const <String>[];
    final List<String> sess = raw['session'] is List
        ? (raw['session'] as List)
            .map((dynamic e) => e.toString().trim())
            .where((String e) => e.isNotEmpty)
            .take(100)
            .toList(growable: false)
        : const <String>[];
    final List<AppCandidate> apps = raw['discoveredApps'] is List
        ? (raw['discoveredApps'] as List)
            .whereType<Map<dynamic, dynamic>>()
            .map(AppCandidate.fromJson)
            .toList(growable: false)
        : const <AppCandidate>[];
    final int ts = raw['updatedAtMs'] is num
        ? (raw['updatedAtMs'] as num).toInt()
        : raw['updatedAt'] is num
            ? (raw['updatedAt'] as num).toInt()
            : raw['updated_at'] is num
                ? ((raw['updated_at'] as num).toInt() * 1000)
                : 0;
    return HostAiMemory(
      defaults: Map<String, AppCandidate>.unmodifiable(defs),
      facts: List<String>.unmodifiable(facts),
      session: List<String>.unmodifiable(sess),
      discoveredApps: List<AppCandidate>.unmodifiable(apps),
      updatedAtMs: ts,
    );
  }
}

const List<AiProviderDescriptor> kDefaultAiProviders = <AiProviderDescriptor>[
  AiProviderDescriptor(
    id: AiProviderId.gemini,
    name: 'Google Gemini',
    category: 'cloud_byok',
    defaultEndpoint: 'https://generativelanguage.googleapis.com',
    docsHint: 'Google AI Studio API key',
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
    docsHint: 'Anthropic Console API key (sk-ant-...)',
  ),
  AiProviderDescriptor(
    id: AiProviderId.deepseek,
    name: 'DeepSeek Cloud',
    category: 'cloud_byok',
    defaultEndpoint: 'https://api.deepseek.com/v1/chat/completions',
    docsHint: 'DeepSeek Platform API key',
  ),
  AiProviderDescriptor(
    id: AiProviderId.openrouter,
    name: 'OpenRouter',
    category: 'open_source_free',
    defaultEndpoint: 'https://openrouter.ai/api/v1/chat/completions',
    docsHint: 'OpenRouter API key',
  ),
  AiProviderDescriptor(
    id: AiProviderId.groq,
    name: 'Groq',
    category: 'open_source_free',
    defaultEndpoint: 'https://api.groq.com/openai/v1/chat/completions',
    docsHint: 'Groq API key (gsk_...)',
  ),
  AiProviderDescriptor(
    id: AiProviderId.huggingface,
    name: 'Hugging Face Inference',
    category: 'open_source_free',
    defaultEndpoint: 'https://router.huggingface.co/v1/chat/completions',
    docsHint: 'Hugging Face token (hf_...)',
  ),
  AiProviderDescriptor(
    id: AiProviderId.ollama,
    name: 'Ollama (Local / LAN)',
    category: 'self_hosted',
    defaultEndpoint: 'http://127.0.0.1:11434',
    docsHint: 'Self-hosted Ollama server',
  ),
  AiProviderDescriptor(
    id: AiProviderId.lmstudio,
    name: 'LM Studio (Local / LAN)',
    category: 'self_hosted',
    defaultEndpoint: 'http://127.0.0.1:1234/v1',
    docsHint: 'Self-hosted LM Studio server',
  ),
  AiProviderDescriptor(
    id: AiProviderId.llamacpp,
    name: 'llama.cpp / vLLM',
    category: 'self_hosted',
    defaultEndpoint: 'http://127.0.0.1:8080/v1',
    docsHint: 'Self-hosted OpenAI-compatible server',
  ),
];

const List<AiModelOption> kDefaultBuiltinModels = <AiModelOption>[
  AiModelOption(
    id: 'gemini-2.5-flash',
    name: 'Gemini 2.5 Flash',
    provider: AiProviderId.gemini,
    description: 'Fast multimodal reasoning + screen vision',
    supportsVision: true,
  ),
  AiModelOption(
    id: 'gpt-4o',
    name: 'OpenAI GPT-4o',
    provider: AiProviderId.openai,
    description: 'Flagship multimodal reasoning',
    supportsVision: true,
  ),
  AiModelOption(
    id: 'claude-sonnet-4-20250514',
    name: 'Claude Sonnet 4',
    provider: AiProviderId.anthropic,
    description: 'Anthropic reasoning + tool use',
    supportsVision: true,
  ),
  AiModelOption(
    id: 'deepseek-chat',
    name: 'DeepSeek V3',
    provider: AiProviderId.deepseek,
    description: 'Fast general-purpose DeepSeek model',
  ),
];
