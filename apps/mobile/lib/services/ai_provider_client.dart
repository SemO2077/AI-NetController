import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'ai_companion_models.dart';
import 'host_connection_client.dart';

/// Multi-provider HTTP & Host-Relay LLM client using stdlib `dart:io` `HttpClient`
/// (zero additional pubspec dependencies). Supports text + base64 screen vision across:
/// Gemini, OpenAI, Anthropic, OpenRouter (:free OSS), Groq, Hugging Face, DeepSeek,
/// Ollama, LM Studio, llama.cpp, Custom OpenAI-compatible, and Host-PC Encrypted WS Relay.
class AiProviderClient {
  static const Duration _defaultTimeout = Duration(seconds: 45);
  static const int _maxPostResponseBytes = 4 * 1024 * 1024; // 4 MiB cap
  static const int _maxGetResponseBytes = 1 * 1024 * 1024; // 1 MiB cap

  static Future<String> _readBoundedUtf8(
    HttpClientResponse resp, {
    required int maxBytes,
    required Duration timeout,
  }) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    int total = 0;
    await for (final List<int> chunk in resp.timeout(timeout)) {
      total += chunk.length;
      if (total > maxBytes) {
        throw StateError('AI provider response exceeded ${maxBytes ~/ 1024} KB limit.');
      }
      builder.add(chunk);
    }
    return utf8.decode(builder.takeBytes(), allowMalformed: true);
  }

  static Future<Map<String, dynamic>> _postJson(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = _defaultTimeout,
  }) async {
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final HttpClientRequest req = await client.postUrl(uri).timeout(timeout);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
      headers.forEach((k, v) => req.headers.set(k, v));
      final List<int> encoded = utf8.encode(jsonEncode(body));
      req.contentLength = encoded.length;
      req.add(encoded);

      final HttpClientResponse resp = await req.close().timeout(timeout);
      final String raw = await _readBoundedUtf8(
        resp,
        maxBytes: _maxPostResponseBytes,
        timeout: timeout,
      );
      if (resp.statusCode >= 300 && resp.statusCode < 400) {
        throw StateError('HTTP redirect blocked for AI endpoint.');
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final String snippet = raw.length > 220 ? raw.substring(0, 220) : raw;
        throw StateError('Provider HTTP ${resp.statusCode}: $snippet');
      }
      final dynamic decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      return <String, dynamic>{'raw': decoded};
    } finally {
      client.close(force: true);
    }
  }

  static Future<Map<String, dynamic>?> _getJson(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final HttpClient client = HttpClient()..connectionTimeout = timeout;
    try {
      final HttpClientRequest req = await client.getUrl(uri).timeout(timeout);
      req.followRedirects = false;
      headers.forEach((k, v) => req.headers.set(k, v));
      final HttpClientResponse resp = await req.close().timeout(timeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
      final String raw = await _readBoundedUtf8(
        resp,
        maxBytes: _maxGetResponseBytes,
        timeout: timeout,
      );
      final dynamic decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Validates and normalizes an AI provider endpoint URL, blocking SSRF targets
  /// (cloud IMDS, IPv4/IPv6 link-local, unspecified addresses, and embedded credentials).
  static Uri validateEndpointUri(String rawUrl, {required bool isSelfHosted}) {
    final Uri? uri = Uri.tryParse(rawUrl.trim());
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.trim().isEmpty) {
      throw ArgumentError('Invalid endpoint URL: must start with http:// or https://');
    }
    if (uri.userInfo.isNotEmpty) {
      throw ArgumentError('Credentials in endpoint URL are not permitted.');
    }
    if (!isSelfHosted && uri.scheme != 'https') {
      throw ArgumentError('Cloud AI endpoints must use https://');
    }
    String h = uri.host.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']')) {
      h = h.substring(1, h.length - 1);
    }
    final int pct = h.indexOf('%');
    if (pct >= 0) {
      h = h.substring(0, pct);
    }
    if (h == '169.254.169.254' ||
        h.startsWith('169.254.') ||
        h == '100.100.100.200' ||
        h == '0.0.0.0' ||
        h == '::' ||
        h == '0:0:0:0:0:0:0:0' ||
        h.startsWith('fe80:') ||
        h.startsWith('fe9') ||
        h.startsWith('fea') ||
        h.startsWith('feb') ||
        h == 'fd00:ec2::254' ||
        h.startsWith('::ffff:169.254.') ||
        h == '::ffff:0.0.0.0' ||
        h == '::ffff:100.100.100.200' ||
        h == 'metadata.google.internal' ||
        h.endsWith('.internal')) {
      throw ArgumentError('Restricted metadata or link-local endpoint blocked.');
    }
    // Also reject numeric IPv4/IPv6 parsed forms of link-local / unspecified addresses
    final InternetAddress? parsedAddr = InternetAddress.tryParse(h);
    if (parsedAddr != null) {
      final rawBytes = parsedAddr.rawAddress;
      if (parsedAddr.type == InternetAddressType.IPv4 && rawBytes.length == 4) {
        if ((rawBytes[0] == 169 && rawBytes[1] == 254) ||
            (rawBytes[0] == 0) ||
            (rawBytes[0] == 100 &&
                rawBytes[1] == 100 &&
                rawBytes[2] == 100 &&
                rawBytes[3] == 200)) {
          throw ArgumentError('Restricted metadata or link-local endpoint blocked.');
        }
      } else if (parsedAddr.type == InternetAddressType.IPv6 && rawBytes.length == 16) {
        final bool isLinkLocal = rawBytes[0] == 0xFE && (rawBytes[1] & 0xC0) == 0x80;
        final bool isAllZero = rawBytes.every((b) => b == 0);
        // IPv4-mapped ::ffff:a.b.c.d
        bool isV4Mapped = true;
        for (int i = 0; i < 10; i++) {
          if (rawBytes[i] != 0) {
            isV4Mapped = false;
            break;
          }
        }
        if (isV4Mapped && rawBytes[10] == 0xFF && rawBytes[11] == 0xFF) {
          if ((rawBytes[12] == 169 && rawBytes[13] == 254) ||
              rawBytes[12] == 0 ||
              (rawBytes[12] == 100 &&
                  rawBytes[13] == 100 &&
                  rawBytes[14] == 100 &&
                  rawBytes[15] == 200)) {
            throw ArgumentError('Restricted metadata or link-local endpoint blocked.');
          }
        }
        if (isLinkLocal || isAllZero) {
          throw ArgumentError('Restricted metadata or link-local endpoint blocked.');
        }
      }
    }
    return uri;
  }

  static Uri _validateEndpointUri(String rawUrl, {required bool isSelfHosted}) =>
      validateEndpointUri(rawUrl, isSelfHosted: isSelfHosted);

  /// Sends a multi-turn conversation (with optional vision frames) to the chosen AI provider.
  static Future<String> completeChat({
    required AiModelOption model,
    required String systemInstruction,
    required List<Map<String, dynamic>> messages,
    String? apiKey,
    String? providerEndpointOverride,
    HostConnectionClient? relayClient,
    double temperature = 0.4,
  }) async {
    final AiProviderId prov = model.provider;

    // 1. Host-PC Encrypted WS Relay (OP_LLM_STREAM 0x0B)
    if (prov == AiProviderId.hostRelay) {
      if (relayClient == null) {
        throw StateError('No connected Host PC available for AI Relay.');
      }
      final String realModel = model.id.startsWith('relay@')
          ? model.id.split('/').skip(1).join('/')
          : model.id;
      final List<Map<String, dynamic>> relayMsgs = <Map<String, dynamic>>[
        <String, dynamic>{'role': 'system', 'content': systemInstruction},
        ...messages.map((m) => <String, dynamic>{
              'role': m['role'] == 'assistant' ? 'assistant' : 'user',
              'content': (m['content'] ?? '').toString(),
              if (m['images'] is List && (m['images'] as List).isNotEmpty)
                'images': (m['images'] as List)
                    .map((i) => i is Map ? i['base64']?.toString() ?? '' : i.toString())
                    .where((s) => s.isNotEmpty)
                    .toList(growable: false),
            }),
      ];
      return relayClient.chatOverHostRelay(
        model: realModel,
        messages: relayMsgs,
        backend: model.relayBackend ?? 'ollama',
      );
    }

    // 2. Google Gemini REST API
    if (prov == AiProviderId.gemini) {
      final String key = (apiKey ?? '').trim();
      if (key.isEmpty) {
        throw StateError('Gemini API key is not configured. Open Models & Keys to add it.');
      }
      final Uri uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/${Uri.encodeComponent(model.id)}:generateContent',
      );
      final List<Map<String, dynamic>> contents = messages.map((m) {
        final List<Map<String, dynamic>> parts = <Map<String, dynamic>>[
          <String, dynamic>{'text': (m['content'] ?? '').toString()},
        ];
        if (m['images'] is List) {
          for (final dynamic img in (m['images'] as List).take(3)) {
            if (img is Map && (img['base64'] ?? '').toString().isNotEmpty) {
              parts.add(<String, dynamic>{
                'inlineData': <String, dynamic>{
                  'mimeType': (img['mime'] ?? 'image/jpeg').toString(),
                  'data': img['base64'].toString(),
                },
              });
            }
          }
        }
        return <String, dynamic>{
          'role': m['role'] == 'assistant' ? 'model' : 'user',
          'parts': parts,
        };
      }).toList(growable: false);

      final Map<String, dynamic> resp = await _postJson(
        uri,
        <String, dynamic>{
          'systemInstruction': <String, dynamic>{
            'parts': <Map<String, dynamic>>[
              <String, dynamic>{'text': systemInstruction},
            ],
          },
          'contents': contents,
          'generationConfig': <String, dynamic>{'temperature': temperature},
        },
        headers: <String, String>{'x-goog-api-key': key},
      );
      final dynamic candidates = resp['candidates'];
      if (candidates is List && candidates.isNotEmpty) {
        final dynamic first = candidates.first;
        if (first is Map) {
          final dynamic content = first['content'];
          if (content is Map && content['parts'] is List) {
            return (content['parts'] as List)
                .whereType<Map>()
                .map((p) => (p['text'] ?? '').toString())
                .join();
          }
        }
      }
      return '';
    }

    // 3. Anthropic Claude Messages API
    if (prov == AiProviderId.anthropic) {
      final String key = (apiKey ?? '').trim();
      if (key.isEmpty) {
        throw StateError('Anthropic API key is not configured. Open Models & Keys to add it.');
      }
      final Uri uri = _validateEndpointUri(
        providerEndpointOverride ?? 'https://api.anthropic.com/v1/messages',
        isSelfHosted: false,
      );
      final List<Map<String, dynamic>> anthMsgs = messages.map((m) {
        final String role = m['role'] == 'assistant' ? 'assistant' : 'user';
        final dynamic imgs = m['images'];
        if (imgs is List && imgs.isNotEmpty) {
          final List<Map<String, dynamic>> blocks = <Map<String, dynamic>>[];
          for (final dynamic img in imgs.take(3)) {
            if (img is Map && (img['base64'] ?? '').toString().isNotEmpty) {
              blocks.add(<String, dynamic>{
                'type': 'image',
                'source': <String, dynamic>{
                  'type': 'base64',
                  'media_type': (img['mime'] ?? 'image/jpeg').toString(),
                  'data': img['base64'].toString(),
                },
              });
            }
          }
          blocks.add(<String, dynamic>{'type': 'text', 'text': (m['content'] ?? '').toString()});
          return <String, dynamic>{'role': role, 'content': blocks};
        }
        return <String, dynamic>{'role': role, 'content': (m['content'] ?? '').toString()};
      }).toList(growable: false);

      final Map<String, dynamic> resp = await _postJson(
        uri,
        <String, dynamic>{
          'model': model.id,
          'max_tokens': 2048,
          'temperature': temperature,
          'system': systemInstruction,
          'messages': anthMsgs,
        },
        headers: <String, String>{
          'x-api-key': key,
          'anthropic-version': '2023-06-01',
        },
      );
      final dynamic content = resp['content'];
      if (content is List) {
        return content
            .whereType<Map>()
            .where((b) => b['type'] == 'text')
            .map((b) => (b['text'] ?? '').toString())
            .join();
      }
      return '';
    }

    // 4. Direct Self-Hosted Ollama (/api/chat)
    if (prov == AiProviderId.ollama) {
      final String base = (model.endpointUrl ?? providerEndpointOverride ?? 'http://127.0.0.1:11434')
          .trim()
          .replaceAll(RegExp(r'/+$'), '');
      final Uri uri = _validateEndpointUri('$base/api/chat', isSelfHosted: true);
      final List<Map<String, dynamic>> ollamaMsgs = <Map<String, dynamic>>[
        <String, dynamic>{'role': 'system', 'content': systemInstruction},
        ...messages.map((m) => <String, dynamic>{
              'role': m['role'] == 'assistant' ? 'assistant' : 'user',
              'content': (m['content'] ?? '').toString(),
              if (m['images'] is List && (m['images'] as List).isNotEmpty)
                'images': (m['images'] as List)
                    .whereType<Map>()
                    .map((i) => (i['base64'] ?? '').toString())
                    .where((s) => s.isNotEmpty)
                    .toList(growable: false),
            }),
      ];
      final Map<String, dynamic> resp = await _postJson(
        uri,
        <String, dynamic>{
          'model': model.id,
          'stream': false,
          'options': <String, dynamic>{'temperature': temperature},
          'messages': ollamaMsgs,
        },
      );
      final dynamic msg = resp['message'];
      return (msg is Map && msg['content'] != null) ? msg['content'].toString() : '';
    }

    // 5. OpenAI-Compatible (OpenAI, OpenRouter, Groq, Hugging Face, DeepSeek, LM Studio, llama.cpp, Custom)
    final String key = (apiKey ?? '').trim();
    if (prov.requiresApiKey && key.isEmpty) {
      throw StateError('API key for ${prov.wireKey} is not configured. Open Models & Keys to add it.');
    }

    String defaultEp = kDefaultAiProviders
        .firstWhere(
          (p) => p.id == prov,
          orElse: () => kDefaultAiProviders.first,
        )
        .defaultEndpoint;
    String ep = (model.endpointUrl ?? providerEndpointOverride ?? defaultEp)
        .trim()
        .replaceAll(RegExp(r'/+$'), '');
    if ((prov == AiProviderId.lmstudio || prov == AiProviderId.llamacpp) &&
        !ep.endsWith('/chat/completions')) {
      ep = ep.endsWith('/v1') ? '$ep/chat/completions' : '$ep/v1/chat/completions';
    }
    final Uri uri = _validateEndpointUri(ep, isSelfHosted: prov.isSelfHosted);

    final String realModelId =
        model.id.contains('::') ? model.id.split('::').skip(1).join('::') : model.id;
    final List<Map<String, dynamic>> oaiMsgs = <Map<String, dynamic>>[
      <String, dynamic>{'role': 'system', 'content': systemInstruction},
      ...messages.map((m) {
        final String role = m['role'] == 'assistant' ? 'assistant' : 'user';
        final dynamic imgs = m['images'];
        if (imgs is List && imgs.isNotEmpty && model.supportsVision) {
          final List<Map<String, dynamic>> parts = <Map<String, dynamic>>[
            <String, dynamic>{'type': 'text', 'text': (m['content'] ?? '').toString()},
          ];
          for (final dynamic img in imgs.take(3)) {
            if (img is Map && (img['base64'] ?? '').toString().isNotEmpty) {
              parts.add(<String, dynamic>{
                'type': 'image_url',
                'image_url': <String, dynamic>{
                  'url': 'data:${img['mime'] ?? 'image/jpeg'};base64,${img['base64']}',
                },
              });
            }
          }
          return <String, dynamic>{'role': role, 'content': parts};
        }
        return <String, dynamic>{'role': role, 'content': (m['content'] ?? '').toString()};
      }),
    ];

    final Map<String, String> headers = <String, String>{};
    if (key.isNotEmpty) headers['Authorization'] = 'Bearer $key';
    if (prov == AiProviderId.openrouter) {
      headers['HTTP-Referer'] = 'https://ai-netcontroller.local';
      headers['X-Title'] = 'AI NetController Mobile';
    }

    final Map<String, dynamic> resp = await _postJson(
      uri,
      <String, dynamic>{
        'model': realModelId,
        'messages': oaiMsgs,
        'temperature': temperature,
      },
      headers: headers,
    );
    final dynamic choices = resp['choices'];
    if (choices is List && choices.isNotEmpty) {
      final dynamic first = choices.first;
      if (first is Map) {
        final dynamic message = first['message'];
        if (message is Map && message['content'] != null) {
          return message['content'].toString();
        }
      }
    }
    return (resp['reply'] ?? '').toString();
  }

  static final RegExp _visionModelNameRe = RegExp(
    r'llava|vision|gemma3|vl|moondream',
    caseSensitive: false,
  );

  /// Auto-discovers installed models from local/LAN Ollama and LM Studio endpoints in parallel.
  static Future<List<AiModelOption>> discoverSelfHostedModels({
    required String ollamaBaseUrl,
    required String lmStudioBaseUrl,
  }) async {
    Future<List<AiModelOption>> probeOllama() async {
      final List<AiModelOption> out = <AiModelOption>[];
      try {
        final base = ollamaBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
        final uri = _validateEndpointUri('$base/api/tags', isSelfHosted: true);
        final data = await _getJson(uri);
        if (data != null && data['models'] is List) {
          for (final dynamic m in data['models'] as List) {
            if (m is! Map) continue;
            final String mid = (m['name'] ?? m['model'] ?? '').toString().trim();
            if (mid.isEmpty) continue;
            out.add(AiModelOption(
              id: mid,
              name: '$mid (Ollama)',
              provider: AiProviderId.ollama,
              description: 'Discovered Ollama model ($base)',
              supportsVision: _visionModelNameRe.hasMatch(mid),
              isSelfHosted: true,
              endpointUrl: base,
            ));
          }
        }
      } catch (_) {}
      return out;
    }

    Future<List<AiModelOption>> probeLmStudio() async {
      final List<AiModelOption> out = <AiModelOption>[];
      try {
        final base = lmStudioBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
        final ep = base.endsWith('/v1') ? '$base/models' : '$base/v1/models';
        final uri = _validateEndpointUri(ep, isSelfHosted: true);
        final data = await _getJson(uri);
        if (data != null && data['data'] is List) {
          for (final dynamic m in data['data'] as List) {
            if (m is! Map) continue;
            final String mid = (m['id'] ?? '').toString().trim();
            if (mid.isEmpty) continue;
            out.add(AiModelOption(
              id: 'lmstudio::$mid',
              name: '$mid (LM Studio)',
              provider: AiProviderId.lmstudio,
              description: 'Discovered LM Studio model ($base)',
              isSelfHosted: true,
              endpointUrl: base,
            ));
          }
        }
      } catch (_) {}
      return out;
    }

    final results = await Future.wait<List<AiModelOption>>([
      probeOllama(),
      probeLmStudio(),
    ]);
    return <AiModelOption>[...results[0], ...results[1]];
  }
}
