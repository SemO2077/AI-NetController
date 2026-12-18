import 'dart:convert';
import 'dart:io';

import 'package:ainet_core/ai.dart';
import 'package:test/test.dart';

class _MockAiHttpTransport implements AiHttpTransport {
  final List<({Uri uri, Map<String, dynamic> body, Map<String, String> headers})>
      posts = <({Uri uri, Map<String, dynamic> body, Map<String, String> headers})>[];
  final List<String> replies;
  int _idx = 0;

  _MockAiHttpTransport(this.replies);

  @override
  Future<AiHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 5),
  }) async {
    return AiHttpResponse(
      statusCode: 200,
      body: jsonEncode(<String, dynamic>{
        'models': <Map<String, String>>[
          <String, String>{'name': 'llama3.2:latest'},
        ],
      }),
    );
  }

  @override
  Future<AiHttpResponse> postJson(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 45),
  }) async {
    posts.add((uri: uri, body: body, headers: headers));
    final String text = _idx < replies.length ? replies[_idx++] : '';
    final String host = uri.host;
    if (host.contains('googleapis.com')) {
      return AiHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, dynamic>{
          'candidates': <Map<String, dynamic>>[
            <String, dynamic>{
              'content': <String, dynamic>{
                'parts': <Map<String, String>>[
                  <String, String>{'text': text},
                ],
              },
            },
          ],
        }),
      );
    }
    if (host.contains('anthropic.com')) {
      return AiHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, dynamic>{
          'content': <Map<String, String>>[
            <String, String>{'type': 'text', 'text': text},
          ],
        }),
      );
    }
    if (uri.path.endsWith('/api/chat')) {
      return AiHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, dynamic>{
          'message': <String, String>{'content': text},
        }),
      );
    }
    return AiHttpResponse(
      statusCode: 200,
      body: jsonEncode(<String, dynamic>{
        'choices': <Map<String, dynamic>>[
          <String, dynamic>{
            'message': <String, String>{'content': text},
          },
        ],
      }),
    );
  }
}

void main() {
  group('ToolCallParser', () {
    test('parses case-insensitive [TOOL:...] with nested braces & strips [ACTION:...]', () {
      const String raw = '''
Checking your workstation now.
[tool:{"tool":"SHELL_EXEC","args":{"command":"echo {nested}","meta":{"a":1}}}]
[Tool: {"tool":"memory_save","args":{"fact":"Uses Zen Browser"}}]
[ACTION:WOL target=pc1]
Done!
''';
      final List<AiToolCall> calls = ToolCallParser.parseToolCalls(raw);
      expect(calls.length, 2);
      expect(calls[0].tool, 'shell_exec');
      expect(calls[0].args['command'], 'echo {nested}');
      expect((calls[0].args['meta'] as Map)['a'], 1);
      expect(calls[1].tool, 'memory_save');

      final List<AiActionTag> actions = ToolCallParser.parseActionTags(raw);
      expect(actions.length, 1);
      expect(actions[0].action, 'WOL');
      expect(actions[0].params['target'], 'pc1');

      final String stripped = ToolCallParser.stripToolAndActionTags(raw);
      expect(stripped, 'Checking your workstation now.\n\nDone!');
    });
  });

  group('HostMemoryStore Mutex Serialization', () {
    test('concurrent writes never lose updates', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_mem_test_');
      try {
        final HostMemoryStore store = HostMemoryStore(
          File('${tmp.path}${Platform.pathSeparator}host_memory.json'),
        );
        await Future.wait(<Future<HostAiMemory>>[
          for (int i = 0; i < 20; i++) store.addFact('pc-1', 'Fact #$i'),
        ]);
        final HostAiMemory mem = await store.getHostMemory('pc-1');
        expect(mem.facts.length, 20);
        for (int i = 0; i < 20; i++) {
          expect(mem.facts, contains('Fact #$i'));
        }

        // Cached repeated reads succeed and detect external file modification
        final HostAiMemory cachedMem = await store.getHostMemory('pc-1');
        expect(cachedMem.facts.length, 20);

        final File memFile =
            File('${tmp.path}${Platform.pathSeparator}host_memory.json');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        memFile.writeAsStringSync(
          jsonEncode(<String, dynamic>{
            'pc-1': <String, dynamic>{
              'facts': <String>['Externally updated fact'],
            },
          }),
          flush: true,
        );
        final HostAiMemory invalidated = await store.getHostMemory('pc-1');
        expect(invalidated.facts, equals(<String>['Externally updated fact']));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });

  group('AiProviderClient & Mandatory HTTPS for Non-Loopback Keys', () {
    test('enforces HTTPS for non-loopback API keys across providers', () {
      expect(
        () => AiProviderClient.validateEndpointUri(
          'http://api.openai.com/v1/chat/completions',
          isSelfHosted: false,
          hasApiKey: true,
        ),
        throwsArgumentError,
      );
      expect(
        () => AiProviderClient.validateEndpointUri(
          'http://192.168.1.50:11434/api/chat',
          isSelfHosted: true,
          hasApiKey: true,
        ),
        throwsArgumentError,
      );
      // Loopback HTTP allowed even with token
      expect(
        AiProviderClient.validateEndpointUri(
          'http://127.0.0.1:11434/api/chat',
          isSelfHosted: true,
          hasApiKey: true,
        ).host,
        '127.0.0.1',
      );
    });

    test('dispatches Ollama, Gemini, OpenAI, Anthropic, DeepSeek cleanly', () async {
      final _MockAiHttpTransport transport = _MockAiHttpTransport(<String>[
        'ollama-ok',
        'gemini-ok',
        'openai-ok',
        'anthropic-ok',
        'deepseek-ok',
      ]);
      final AiProviderClient client = AiProviderClient(transport: transport);

      expect(
        await client.completeChat(
          model: const AiModelOption(
            id: 'llama3.2',
            name: 'Llama 3.2',
            provider: AiProviderId.ollama,
            isSelfHosted: true,
          ),
          systemInstruction: 'sys',
          messages: const <AiChatMessage>[
            AiChatMessage(role: 'user', content: 'hi'),
          ],
        ),
        'ollama-ok',
      );

      expect(
        await client.completeChat(
          model: const AiModelOption(
            id: 'gemini-2.5-flash',
            name: 'Gemini',
            provider: AiProviderId.gemini,
          ),
          systemInstruction: 'sys',
          messages: const <AiChatMessage>[
            AiChatMessage(role: 'user', content: 'hi'),
          ],
          apiKey: 'g-key',
        ),
        'gemini-ok',
      );

      expect(
        await client.completeChat(
          model: const AiModelOption(
            id: 'gpt-4o',
            name: 'GPT-4o',
            provider: AiProviderId.openai,
          ),
          systemInstruction: 'sys',
          messages: const <AiChatMessage>[
            AiChatMessage(role: 'user', content: 'hi'),
          ],
          apiKey: 'sk-test',
        ),
        'openai-ok',
      );

      expect(
        await client.completeChat(
          model: const AiModelOption(
            id: 'claude-sonnet-4-20250514',
            name: 'Claude',
            provider: AiProviderId.anthropic,
          ),
          systemInstruction: 'sys',
          messages: const <AiChatMessage>[
            AiChatMessage(role: 'user', content: 'hi'),
          ],
          apiKey: 'sk-ant',
        ),
        'anthropic-ok',
      );

      expect(
        await client.completeChat(
          model: const AiModelOption(
            id: 'deepseek-chat',
            name: 'DeepSeek',
            provider: AiProviderId.deepseek,
          ),
          systemInstruction: 'sys',
          messages: const <AiChatMessage>[
            AiChatMessage(role: 'user', content: 'hi'),
          ],
          apiKey: 'ds-key',
        ),
        'deepseek-ok',
      );
      expect(transport.posts.length, 5);
    });
  });

  group('AiCompanionOrchestrator', () {
    test('executes memory tool, blocks dangerous shell, and returns clean reply', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_orch_test_');
      try {
        final HostMemoryStore store = HostMemoryStore(
          File('${tmp.path}${Platform.pathSeparator}host_memory.json'),
        );
        final _MockAiHttpTransport transport = _MockAiHttpTransport(<String>[
          '[tool:{"tool":"memory_save","args":{"fact":"Primary GPU is RTX 4050"}}]'
              '[tool:{"tool":"shell_exec","args":{"command":"powershell -EncodedCommand ZQBjAGgAbwA="}}]',
          'Memory updated and unsafe command blocked. [ACTION:RESCAN]',
        ]);
        final AiCompanionOrchestrator orch = AiCompanionOrchestrator(
          client: AiProviderClient(transport: transport),
          memoryStore: store,
        );

        final AiOrchestratorResponse resp = await orch.runTurn(
          hostId: 'pc-1',
          model: const AiModelOption(
            id: 'gpt-4o',
            name: 'GPT-4o',
            provider: AiProviderId.openai,
          ),
          systemInstruction: 'Commander',
          history: const <AiChatMessage>[
            AiChatMessage(role: 'user', content: 'Remember GPU and run encoded ps'),
          ],
          apiKey: 'sk-test',
          autonomyMode: AutonomyMode.smartAuto,
        );

        expect(resp.reply, 'Memory updated and unsafe command blocked.');
        expect(resp.executedResults.length, 2);
        expect(resp.executedResults[0].status, 'success');
        expect(resp.executedResults[1].status, 'blocked');
        expect(
          (await store.getHostMemory('pc-1')).facts,
          contains('Primary GPU is RTX 4050'),
        );
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
