import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../security/network_validators.dart';
import 'ai_models.dart';

/// Response returned by [AiHttpTransport].
@immutable
class AiHttpResponse {
  final int statusCode;
  final String body;

  const AiHttpResponse({
    required this.statusCode,
    required this.body,
  });
}

/// Abstract HTTP transport for [AiProviderClient] (enables deterministic mock testing).
abstract interface class AiHttpTransport {
  Future<AiHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 5),
  });

  Future<AiHttpResponse> postJson(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 45),
  });
}

/// Lightweight HTTP transport backed by `package:http` with strict redirect & size bounds.
class PackageHttpAiTransport implements AiHttpTransport {
  static const int maxGetBytes = 1024 * 1024;
  static const int maxPostBytes = 4 * 1024 * 1024;

  final http.Client _client;
  final bool _ownsClient;

  PackageHttpAiTransport({http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;

  @override
  Future<AiHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final http.Request req = http.Request('GET', uri)
      ..followRedirects = false
      ..headers.addAll(headers);
    final http.StreamedResponse streamed =
        await _client.send(req).timeout(timeout);
    if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
      await streamed.stream.drain<void>().catchError((_) {});
      throw StateError('HTTP redirect blocked for AI endpoint.');
    }
    final String body = await _readBounded(streamed, maxGetBytes, timeout);
    return AiHttpResponse(statusCode: streamed.statusCode, body: body);
  }

  @override
  Future<AiHttpResponse> postJson(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final http.Request req = http.Request('POST', uri)
      ..followRedirects = false
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..headers.addAll(headers)
      ..body = jsonEncode(body);
    final http.StreamedResponse streamed =
        await _client.send(req).timeout(timeout);
    if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
      await streamed.stream.drain<void>().catchError((_) {});
      throw StateError('HTTP redirect blocked for AI endpoint.');
    }
    final String respBody = await _readBounded(streamed, maxPostBytes, timeout);
    return AiHttpResponse(statusCode: streamed.statusCode, body: respBody);
  }

  static Future<String> _readBounded(
    http.StreamedResponse resp,
    int maxBytes,
    Duration timeout,
  ) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    await for (final List<int> chunk in resp.stream.timeout(timeout)) {
      if (builder.length + chunk.length > maxBytes) {
        throw StateError('AI provider response exceeded $maxBytes byte limit.');
      }
      builder.add(chunk);
    }
    return utf8.decode(builder.takeBytes(), allowMalformed: true);
  }

  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }
}

/// Lightweight direct-HTTP AI provider client (Ollama, Gemini, OpenAI,
/// Anthropic, DeepSeek, OpenRouter, Groq, HuggingFace, LM Studio, llama.cpp).
///
/// Enforces mandatory HTTPS for all non-loopback endpoints when API keys are used
/// and blocks SSRF metadata/link-local/unspecified addresses.
class AiProviderClient {
  final AiHttpTransport _transport;

  AiProviderClient({AiHttpTransport? transport})
      : _transport = transport ?? PackageHttpAiTransport();

  /// Closes the underlying HTTP client when owned by the default transport.
  void close() {
    if (_transport case final PackageHttpAiTransport httpTransport) {
      httpTransport.close();
    }
  }

  /// Returns `true` if [uri] targets a loopback host (`127.0.0.1`, `::1`, `localhost`).
  static bool isLoopbackUri(Uri uri) {
    String h = uri.host.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']')) {
      h = h.substring(1, h.length - 1);
    }
    if (h == 'localhost' || h == '127.0.0.1' || h == '::1') {
      return true;
    }
    final InternetAddress? addr = InternetAddress.tryParse(h);
    if (addr == null) return false;
    return addr.isLoopback;
  }

  /// Validates an AI provider endpoint URL against SSRF and HTTPS-for-keys policies.
  static Uri validateEndpointUri(
    String rawUrl, {
    required bool isSelfHosted,
    bool hasApiKey = false,
  }) {
    final UrlValidationResult syntax = validateExternalHttpUrlSyntax(
      rawUrl,
      requireHttps: false,
      allowLoopback: true,
    );
    if (!syntax.valid || syntax.uri == null) {
      throw ArgumentError(syntax.error ?? 'Invalid AI endpoint URL');
    }
    final Uri uri = syntax.uri!;
    final bool loopback = isLoopbackUri(uri);
    if (!isSelfHosted && uri.scheme.toLowerCase() != 'https') {
      throw ArgumentError('Cloud AI endpoints must use https://');
    }
    if (hasApiKey && !loopback && uri.scheme.toLowerCase() != 'https') {
      throw ArgumentError(
        'Non-loopback AI endpoints using an API key must use https://',
      );
    }
    return uri;
  }

  /// Completes a chat turn against [model] and returns the assistant text.
  Future<String> completeChat({
    required AiModelOption model,
    required String systemInstruction,
    required List<AiChatMessage> messages,
    String? apiKey,
    String? endpointOverride,
    double temperature = 0.4,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final AiProviderId prov = model.provider;
    final String key = (apiKey ?? '').trim();

    if (prov == AiProviderId.gemini) {
      if (key.isEmpty) {
        throw StateError('Gemini API key is required.');
      }
      final String base = (endpointOverride ??
              model.endpointUrl ??
              'https://generativelanguage.googleapis.com')
          .trim()
          .replaceAll(RegExp(r'/+$'), '');
      final Uri uri = validateEndpointUri(
        '$base/v1beta/models/${Uri.encodeComponent(model.id)}:generateContent',
        isSelfHosted: false,
        hasApiKey: true,
      );
      final List<Map<String, dynamic>> contents = messages.map((AiChatMessage m) {
        final List<Map<String, dynamic>> parts = <Map<String, dynamic>>[
          <String, dynamic>{'text': m.content},
        ];
        for (final ({String base64Data, String mimeType}) img in m.images.take(3)) {
          if (img.base64Data.isNotEmpty) {
            parts.add(<String, dynamic>{
              'inlineData': <String, dynamic>{
                'mimeType': img.mimeType,
                'data': img.base64Data,
              },
            });
          }
        }
        return <String, dynamic>{
          'role': m.role == 'assistant' ? 'model' : 'user',
          'parts': parts,
        };
      }).toList(growable: false);

      final Map<String, dynamic> resp = await _postAndDecode(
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
        timeout: timeout,
      );
      final Object? candidates = resp['candidates'];
      if (candidates is List && candidates.isNotEmpty) {
        final Object? first = candidates.first;
        if (first is Map) {
          final Object? content = first['content'];
          if (content is Map && content['parts'] is List) {
            return (content['parts'] as List)
                .whereType<Map<dynamic, dynamic>>()
                .map((Map<dynamic, dynamic> p) => (p['text'] ?? '').toString())
                .join();
          }
        }
      }
      return '';
    }

    if (prov == AiProviderId.anthropic) {
      if (key.isEmpty) {
        throw StateError('Anthropic API key is required.');
      }
      final Uri uri = validateEndpointUri(
        endpointOverride ??
            model.endpointUrl ??
            'https://api.anthropic.com/v1/messages',
        isSelfHosted: false,
        hasApiKey: true,
      );
      final List<Map<String, dynamic>> anthMsgs = messages.map((AiChatMessage m) {
        final String role = m.role == 'assistant' ? 'assistant' : 'user';
        if (m.images.isNotEmpty) {
          final List<Map<String, dynamic>> blocks = <Map<String, dynamic>>[];
          for (final ({String base64Data, String mimeType}) img in m.images.take(3)) {
            if (img.base64Data.isNotEmpty) {
              blocks.add(<String, dynamic>{
                'type': 'image',
                'source': <String, dynamic>{
                  'type': 'base64',
                  'media_type': img.mimeType,
                  'data': img.base64Data,
                },
              });
            }
          }
          blocks.add(<String, dynamic>{'type': 'text', 'text': m.content});
          return <String, dynamic>{'role': role, 'content': blocks};
        }
        return <String, dynamic>{'role': role, 'content': m.content};
      }).toList(growable: false);

      final Map<String, dynamic> resp = await _postAndDecode(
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
        timeout: timeout,
      );
      final Object? content = resp['content'];
      if (content is List) {
        return content
            .whereType<Map<dynamic, dynamic>>()
            .where((Map<dynamic, dynamic> b) => b['type'] == 'text')
            .map((Map<dynamic, dynamic> b) => (b['text'] ?? '').toString())
            .join();
      }
      return '';
    }

    if (prov == AiProviderId.ollama) {
      final String base = (endpointOverride ??
              model.endpointUrl ??
              'http://127.0.0.1:11434')
          .trim()
          .replaceAll(RegExp(r'/+$'), '');
      final Uri uri = validateEndpointUri(
        '$base/api/chat',
        isSelfHosted: true,
        hasApiKey: key.isNotEmpty,
      );
      final List<Map<String, dynamic>> ollamaMsgs = <Map<String, dynamic>>[
        <String, dynamic>{'role': 'system', 'content': systemInstruction},
        ...messages.map((AiChatMessage m) => <String, dynamic>{
              'role': m.role == 'assistant' ? 'assistant' : 'user',
              'content': m.content,
              if (m.images.isNotEmpty)
                'images': m.images
                    .take(3)
                    .map((({String base64Data, String mimeType}) i) => i.base64Data)
                    .where((String s) => s.isNotEmpty)
                    .toList(growable: false),
            }),
      ];
      final Map<String, dynamic> resp = await _postAndDecode(
        uri,
        <String, dynamic>{
          'model': model.id,
          'stream': false,
          'options': <String, dynamic>{'temperature': temperature},
          'messages': ollamaMsgs,
        },
        headers: key.isNotEmpty
            ? <String, String>{'Authorization': 'Bearer $key'}
            : const <String, String>{},
        timeout: timeout,
      );
      final Object? msg = resp['message'];
      return (msg is Map && msg['content'] != null)
          ? msg['content'].toString()
          : '';
    }

    // OpenAI-compatible: OpenAI, DeepSeek, OpenRouter, Groq, HuggingFace, LM Studio, llama.cpp, Custom.
    if (prov.requiresApiKey && key.isEmpty) {
      throw StateError('API key for ${prov.wireKey} is required.');
    }
    final String defaultEp = kDefaultAiProviders
        .firstWhere(
          (AiProviderDescriptor p) => p.id == prov,
          orElse: () => kDefaultAiProviders[1],
        )
        .defaultEndpoint;
    String ep = (endpointOverride ?? model.endpointUrl ?? defaultEp)
        .trim()
        .replaceAll(RegExp(r'/+$'), '');
    if ((prov == AiProviderId.lmstudio || prov == AiProviderId.llamacpp) &&
        !ep.endsWith('/chat/completions')) {
      ep = ep.endsWith('/v1')
          ? '$ep/chat/completions'
          : '$ep/v1/chat/completions';
    }
    final Uri uri = validateEndpointUri(
      ep,
      isSelfHosted: prov.isSelfHosted || prov == AiProviderId.custom,
      hasApiKey: key.isNotEmpty,
    );

    final String realModelId = model.id.contains('::')
        ? model.id.split('::').skip(1).join('::')
        : model.id;

    final List<Map<String, dynamic>> oaiMsgs = <Map<String, dynamic>>[
      <String, dynamic>{'role': 'system', 'content': systemInstruction},
      ...messages.map((AiChatMessage m) {
        final String role = m.role == 'assistant' ? 'assistant' : 'user';
        if (m.images.isNotEmpty && model.supportsVision) {
          final List<Map<String, dynamic>> parts = <Map<String, dynamic>>[
            <String, dynamic>{'type': 'text', 'text': m.content},
            for (final ({String base64Data, String mimeType}) img in m.images.take(3))
              if (img.base64Data.isNotEmpty)
                <String, dynamic>{
                  'type': 'image_url',
                  'image_url': <String, dynamic>{
                    'url': 'data:${img.mimeType};base64,${img.base64Data}',
                  },
                },
          ];
          return <String, dynamic>{'role': role, 'content': parts};
        }
        return <String, dynamic>{'role': role, 'content': m.content};
      }),
    ];

    final Map<String, String> headers = <String, String>{};
    if (key.isNotEmpty) headers['Authorization'] = 'Bearer $key';

    final Map<String, dynamic> resp = await _postAndDecode(
      uri,
      <String, dynamic>{
        'model': realModelId,
        'messages': oaiMsgs,
        'temperature': temperature,
      },
      headers: headers,
      timeout: timeout,
    );
    final Object? choices = resp['choices'];
    if (choices is List && choices.isNotEmpty) {
      final Object? first = choices.first;
      if (first is Map) {
        final Object? message = first['message'];
        if (message is Map && message['content'] != null) {
          return message['content'].toString();
        }
      }
    }
    return (resp['reply'] ?? '').toString();
  }

  /// Discovers installed Ollama models from `/api/tags`.
  Future<List<AiModelOption>> discoverOllamaModels({
    String baseUrl = 'http://127.0.0.1:11434',
  }) async {
    final String base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final Uri uri = validateEndpointUri(
      '$base/api/tags',
      isSelfHosted: true,
      hasApiKey: false,
    );
    final AiHttpResponse resp = await _transport.get(uri);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      return const <AiModelOption>[];
    }
    final Object? decoded = jsonDecode(resp.body);
    if (decoded is! Map || decoded['models'] is! List) {
      return const <AiModelOption>[];
    }
    final List<AiModelOption> out = <AiModelOption>[];
    for (final Object? m in decoded['models'] as List) {
      if (m is! Map) continue;
      final String id = (m['name'] ?? m['model'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      out.add(
        AiModelOption(
          id: id,
          name: '$id (Ollama)',
          provider: AiProviderId.ollama,
          description: 'Discovered Ollama model ($base)',
          isSelfHosted: true,
          endpointUrl: base,
        ),
      );
    }
    return out;
  }

  Future<Map<String, dynamic>> _postAndDecode(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String> headers = const <String, String>{},
    required Duration timeout,
  }) async {
    final AiHttpResponse resp = await _transport.postJson(
      uri,
      body,
      headers: headers,
      timeout: timeout,
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      final String snippet =
          resp.body.length > 220 ? resp.body.substring(0, 220) : resp.body;
      throw StateError('Provider HTTP ${resp.statusCode}: $snippet');
    }
    final Object? decoded = jsonDecode(resp.body);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return <String, dynamic>{'raw': decoded};
  }
}
