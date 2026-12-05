import 'package:meta/meta.dart';

import '../security/command_ast_firewall.dart';
import 'ai_models.dart';
import 'ai_provider_client.dart';
import 'host_memory_store.dart';
import 'tool_call_parser.dart';

/// Outcome of executing a single parsed AI tool call.
@immutable
class AiToolExecutionResult {
  final String tool;
  final String status; // 'success' | 'blocked' | 'requires_confirmation' | 'error'
  final String summary;
  final String output;

  const AiToolExecutionResult({
    required this.tool,
    required this.status,
    required this.summary,
    this.output = '',
  });
}

/// Callback invoked by [AiCompanionOrchestrator] to execute host actions
/// (local execution on Host Daemon or encrypted WS RPC on clients).
typedef AiToolExecutor = Future<AiToolExecutionResult> Function(
  String hostId,
  AiToolCall call,
);

/// Final orchestrator response after tool-calling steps complete.
@immutable
class AiOrchestratorResponse {
  final String reply;
  final List<AiToolCall> parsedToolCalls;
  final List<AiToolExecutionResult> executedResults;
  final List<AiToolCall> pendingConfirmations;
  final int stepsExecuted;

  const AiOrchestratorResponse({
    required this.reply,
    required this.parsedToolCalls,
    required this.executedResults,
    required this.pendingConfirmations,
    required this.stepsExecuted,
  });
}

/// Unified AI Companion orchestrator shared across Host Daemon, Desktop GUI,
/// Android Mobile Companion, and Dart CLI.
class AiCompanionOrchestrator {
  final AiProviderClient client;
  final HostMemoryStore? memoryStore;
  final AiToolExecutor? toolExecutor;
  final int maxSteps;

  static const Set<String> _readOnlyTools = <String>{
    'discover_apps',
    'capture_screen',
    'host_health',
    'clipboard_read',
  };

  static const Set<String> _memoryTools = <String>{
    'memory_save',
    'memory_set_default',
    'memory_forget',
  };

  AiCompanionOrchestrator({
    required this.client,
    this.memoryStore,
    this.toolExecutor,
    this.maxSteps = 4,
  });

  /// Classifies a parsed [call] into a [ToolRiskTier] using [CommandAstFirewall]
  /// for shell commands.
  static ToolRiskTier classifyToolRisk(
    AiToolCall call, {
    bool scopeExpansion = false,
  }) {
    if (scopeExpansion) return ToolRiskTier.high;
    if (_readOnlyTools.contains(call.tool) ||
        _memoryTools.contains(call.tool) ||
        call.tool == 'launch_app') {
      return ToolRiskTier.safe;
    }
    if (call.tool == 'shell_exec') {
      final String cmd = (call.args['command'] ?? '').toString();
      final FirewallInspectionResult res =
          CommandAstFirewall.inspectAndSanitize(cmd);
      if (res.isBlocked || res.requiresBiometric) {
        return ToolRiskTier.high;
      }
      return ToolRiskTier.moderate;
    }
    if (call.tool == 'wake_host' || call.tool == 'clipboard_write') {
      return ToolRiskTier.moderate;
    }
    return ToolRiskTier.high;
  }

  /// Returns `true` if [call] can execute automatically under [autonomyMode].
  static bool canAutoExecute(
    AiToolCall call,
    AutonomyMode autonomyMode, {
    bool scopeExpansion = false,
  }) {
    if (scopeExpansion) return false;
    final ToolRiskTier risk = classifyToolRisk(call);
    return switch (autonomyMode) {
      AutonomyMode.askAlways => false,
      AutonomyMode.smartAuto => risk == ToolRiskTier.safe,
      AutonomyMode.fullAuto => risk != ToolRiskTier.high,
    };
  }

  /// Runs a multi-step AI companion turn with tool parsing, firewall gating,
  /// optional memory updates, and tag stripping.
  Future<AiOrchestratorResponse> runTurn({
    required String hostId,
    required AiModelOption model,
    required String systemInstruction,
    required List<AiChatMessage> history,
    String? apiKey,
    String? endpointOverride,
    AutonomyMode autonomyMode = AutonomyMode.smartAuto,
    double temperature = 0.4,
  }) async {
    final List<AiChatMessage> convo = List<AiChatMessage>.from(history);
    final List<AiToolCall> allParsed = <AiToolCall>[];
    final List<AiToolExecutionResult> executed = <AiToolExecutionResult>[];
    final List<AiToolCall> pending = <AiToolCall>[];

    String finalReply = '';
    int step = 0;

    for (; step < maxSteps; step++) {
      final String rawText = await client.completeChat(
        model: model,
        systemInstruction: systemInstruction,
        messages: convo,
        apiKey: apiKey,
        endpointOverride: endpointOverride,
        temperature: temperature,
      );
      final List<AiToolCall> calls = ToolCallParser.parseToolCalls(rawText);
      finalReply = ToolCallParser.stripToolAndActionTags(rawText);

      if (calls.isEmpty) {
        step++;
        break;
      }

      allParsed.addAll(calls);
      final List<String> observations = <String>[];

      for (final AiToolCall call in calls) {
        if (call.tool == 'shell_exec') {
          final String cmd = (call.args['command'] ?? '').toString();
          final FirewallInspectionResult fw =
              CommandAstFirewall.inspectAndSanitize(cmd);
          if (fw.isBlocked) {
            final AiToolExecutionResult blocked = AiToolExecutionResult(
              tool: call.tool,
              status: 'blocked',
              summary: 'Blocked by CommandAstFirewall: ${fw.reason}',
            );
            executed.add(blocked);
            observations.add('${call.tool}: ${blocked.summary}');
            continue;
          }
        }

        if (!canAutoExecute(call, autonomyMode)) {
          pending.add(call);
          observations.add(
            '${call.tool}: held for operator confirmation (${classifyToolRisk(call).name})',
          );
          continue;
        }

        final AiToolExecutionResult? memRes =
            await _tryHandleMemoryTool(hostId, call);
        if (memRes != null) {
          executed.add(memRes);
          observations.add('${call.tool}: ${memRes.summary}');
          continue;
        }

        if (toolExecutor != null) {
          final AiToolExecutionResult res = await toolExecutor!(hostId, call);
          executed.add(res);
          observations.add(
            '${call.tool}: ${res.status} - ${res.summary}${res.output.isNotEmpty ? ' | ${res.output}' : ''}',
          );
        } else {
          pending.add(call);
          observations.add('${call.tool}: no toolExecutor configured');
        }
      }

      if (observations.isEmpty || pending.isNotEmpty && executed.isEmpty) {
        step++;
        break;
      }

      convo.add(AiChatMessage(role: 'assistant', content: rawText));
      convo.add(
        AiChatMessage(
          role: 'user',
          content:
              '[SYSTEM TOOL OBSERVATIONS — Step ${step + 1}/$maxSteps]\n${observations.join('\n')}',
        ),
      );
    }

    return AiOrchestratorResponse(
      reply: finalReply,
      parsedToolCalls: List<AiToolCall>.unmodifiable(allParsed),
      executedResults: List<AiToolExecutionResult>.unmodifiable(executed),
      pendingConfirmations: List<AiToolCall>.unmodifiable(pending),
      stepsExecuted: step,
    );
  }

  Future<AiToolExecutionResult?> _tryHandleMemoryTool(
    String hostId,
    AiToolCall call,
  ) async {
    final HostMemoryStore? store = memoryStore;
    if (store == null) return null;

    if (call.tool == 'memory_save') {
      final String fact = (call.args['fact'] ?? '').toString().trim();
      if (fact.isEmpty) {
        return const AiToolExecutionResult(
          tool: 'memory_save',
          status: 'error',
          summary: 'Missing fact text',
        );
      }
      await store.addFact(hostId, fact);
      return AiToolExecutionResult(
        tool: 'memory_save',
        status: 'success',
        summary: 'Saved fact: $fact',
      );
    }

    if (call.tool == 'memory_forget') {
      final String needle = (call.args['fact'] ?? '').toString().trim();
      await store.removeFact(hostId, needle);
      return AiToolExecutionResult(
        tool: 'memory_forget',
        status: 'success',
        summary: 'Removed matching facts for "$needle"',
      );
    }

    if (call.tool == 'memory_set_default') {
      final String category = (call.args['category'] ?? '').toString().trim();
      final String appId = (call.args['app_id'] ?? '').toString().trim();
      final String appName =
          (call.args['app_name'] ?? appId).toString().trim();
      if (category.isEmpty || appId.isEmpty) {
        return const AiToolExecutionResult(
          tool: 'memory_set_default',
          status: 'error',
          summary: 'Missing category or app_id',
        );
      }
      await store.setDefaultApp(
        hostId,
        category,
        AppCandidate(id: appId, name: appName, category: category),
      );
      return AiToolExecutionResult(
        tool: 'memory_set_default',
        status: 'success',
        summary: 'Set default $category app to $appName',
      );
    }

    return null;
  }
}
