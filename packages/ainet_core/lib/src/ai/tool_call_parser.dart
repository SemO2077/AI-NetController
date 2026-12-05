import 'dart:convert';

import 'ai_models.dart';

/// Parses case-insensitive `[TOOL:{...}]` and `[ACTION:...]` directives from LLM output.
abstract final class ToolCallParser {
  static final RegExp _toolMarkerRe = RegExp(r'\[tool\s*:', caseSensitive: false);
  static final RegExp _actionBlockRe = RegExp(
    r'\[action\s*:\s*([^\]]+)\]',
    caseSensitive: false,
  );
  static final RegExp _actionParamRe = RegExp(
    r'''([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|(\S+))''',
  );

  /// Scans balanced `{...}` JSON objects while ignoring braces inside string literals.
  static int scanBalancedJsonEnd(String text, int startIdx) {
    int depth = 0;
    bool inStr = false;
    bool esc = false;
    for (int i = startIdx; i < text.length; i++) {
      final String ch = text[i];
      if (inStr) {
        if (esc) {
          esc = false;
        } else if (ch == '\\') {
          esc = true;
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
            return i;
          }
        }
      }
    }
    return -1;
  }

  /// Extracts up to [maxCalls] `[TOOL:{...}]` directives case-insensitively.
  static List<AiToolCall> parseToolCalls(String text, {int maxCalls = 8}) {
    final List<AiToolCall> calls = <AiToolCall>[];
    int pos = 0;
    while (pos < text.length && calls.length < maxCalls) {
      final Match? m = _toolMarkerRe.matchAsPrefix(text, pos) ??
          _findNextMatch(_toolMarkerRe, text, pos);
      if (m == null) break;

      final int markerEnd = m.end;
      final int jsonStart = text.indexOf('{', markerEnd);
      if (jsonStart < 0) break;
      if (text.substring(markerEnd, jsonStart).trim().isNotEmpty) {
        pos = markerEnd;
        continue;
      }

      final int endIdx = scanBalancedJsonEnd(text, jsonStart);
      if (endIdx <= jsonStart) break;

      final String rawJson = text.substring(jsonStart, endIdx + 1);
      try {
        final Object? parsed = jsonDecode(rawJson);
        if (parsed is Map && parsed['tool'] is String) {
          final String toolName =
              (parsed['tool'] as String).trim().toLowerCase();
          if (toolName.isNotEmpty) {
            final Map<String, dynamic> args = parsed['args'] is Map
                ? Map<String, dynamic>.from(parsed['args'] as Map)
                : <String, dynamic>{};
            calls.add(AiToolCall(tool: toolName, args: args));
          }
        }
      } catch (_) {
        // Ignore malformed JSON tool block.
      }
      pos = endIdx + 1;
    }
    return List<AiToolCall>.unmodifiable(calls);
  }

  /// Extracts case-insensitive `[ACTION:NAME key=val ...]` directives.
  static List<AiActionTag> parseActionTags(String text, {int maxTags = 8}) {
    final List<AiActionTag> tags = <AiActionTag>[];
    for (final Match m in _actionBlockRe.allMatches(text)) {
      if (tags.length >= maxTags) break;
      final String body = (m.group(1) ?? '').trim();
      if (body.isEmpty) continue;
      final int firstSpace = body.indexOf(RegExp(r'\s'));
      final String actionName = (firstSpace < 0
              ? body
              : body.substring(0, firstSpace))
          .trim()
          .toUpperCase();
      if (actionName.isEmpty) continue;
      final Map<String, String> params = <String, String>{};
      if (firstSpace >= 0) {
        final String rest = body.substring(firstSpace + 1);
        for (final Match pm in _actionParamRe.allMatches(rest)) {
          final String key = pm.group(1)!.trim();
          final String val =
              pm.group(2) ?? pm.group(3) ?? pm.group(4) ?? '';
          params[key] = val;
        }
      }
      tags.add(AiActionTag(action: actionName, params: params));
    }
    return List<AiActionTag>.unmodifiable(tags);
  }

  /// Strips all `[TOOL:...]` and `[ACTION:...]` blocks from user-visible text.
  static String stripToolAndActionTags(String text) {
    final StringBuffer out = StringBuffer();
    int pos = 0;
    while (pos < text.length) {
      final Match? m = _findNextMatch(_toolMarkerRe, text, pos);
      if (m == null) {
        out.write(text.substring(pos));
        break;
      }
      final int idx = m.start;
      final int markerEnd = m.end;
      final int jsonStart = text.indexOf('{', markerEnd);
      if (jsonStart < 0 ||
          text.substring(markerEnd, jsonStart).trim().isNotEmpty) {
        out.write(text.substring(pos, markerEnd));
        pos = markerEnd;
        continue;
      }
      final int endIdx = scanBalancedJsonEnd(text, jsonStart);
      if (endIdx < 0) {
        out.write(text.substring(pos, markerEnd));
        pos = markerEnd;
        continue;
      }
      int closeEnd = endIdx + 1;
      while (closeEnd < text.length &&
          (text[closeEnd] == ' ' ||
              text[closeEnd] == '\t' ||
              text[closeEnd] == '\r' ||
              text[closeEnd] == '\n')) {
        closeEnd++;
      }
      if (closeEnd < text.length && text[closeEnd] == ']') {
        closeEnd++;
      }
      out.write(text.substring(pos, idx));
      pos = closeEnd;
    }

    return out
        .toString()
        .replaceAll(_actionBlockRe, '')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  static Match? _findNextMatch(RegExp re, String text, int start) {
    final Iterable<Match> matches = re.allMatches(text, start);
    return matches.isEmpty ? null : matches.first;
  }
}
