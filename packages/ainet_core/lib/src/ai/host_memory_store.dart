import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'ai_models.dart';

/// Mutex-serialized atomic persistent per-host AI memory store (`host_memory.json`).
///
/// Serializes all read-modify-write operations through an async mutex queue and
/// writes via temporary file + atomic rename to prevent concurrent lost updates.
class HostMemoryStore {
  static const int maxFacts = 200;
  static const int maxSessionRules = 100;
  static const int maxFactLength = 500;

  final File file;
  final int Function() _nowMs;
  Future<void> _writeQueue = Future<void>.value();
  static final Random _rnd = Random.secure();
  Map<String, HostAiMemory>? _cachedAll;
  DateTime? _cachedModified;
  int _cachedSize = -1;

  HostMemoryStore(this.file, {int Function()? nowMs})
      : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  static bool isSafeKey(String key) {
    final String k = key.trim();
    return k.isNotEmpty &&
        k != '__proto__' &&
        k != 'constructor' &&
        k != 'prototype';
  }

  /// Runs [fn] sequentially under the store's async mutex.
  Future<T> runMutex<T>(FutureOr<T> Function() fn) {
    final Future<T> next = _writeQueue.then((_) => fn());
    _writeQueue = next.then<void>((_) {}, onError: (_) {});
    return next;
  }

  Map<String, HostAiMemory> _readAllSync() {
    if (!file.existsSync()) {
      _cachedAll = <String, HostAiMemory>{};
      _cachedModified = null;
      _cachedSize = -1;
      return <String, HostAiMemory>{};
    }
    try {
      final FileStat st = file.statSync();
      if (_cachedAll != null &&
          _cachedModified == st.modified &&
          _cachedSize == st.size) {
        return Map<String, HostAiMemory>.from(_cachedAll!);
      }
      final String raw = file.readAsStringSync();
      if (raw.trim().isEmpty) {
        _cachedAll = <String, HostAiMemory>{};
        _cachedModified = st.modified;
        _cachedSize = st.size;
        return <String, HostAiMemory>{};
      }
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, HostAiMemory>{};
      final Map<String, HostAiMemory> out = <String, HostAiMemory>{};
      for (final MapEntry<dynamic, dynamic> entry in decoded.entries) {
        final String key = entry.key.toString();
        if (!isSafeKey(key) || entry.value is! Map) continue;
        out[key] = HostAiMemory.fromJson(entry.value as Map<dynamic, dynamic>);
      }
      _cachedAll = Map<String, HostAiMemory>.unmodifiable(out);
      _cachedModified = st.modified;
      _cachedSize = st.size;
      return out;
    } catch (_) {
      return <String, HostAiMemory>{};
    }
  }

  void _writeAllAtomicSync(Map<String, HostAiMemory> all) {
    final Directory parent = file.parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }
    final int suffix = _rnd.nextInt(0x7FFFFFFF);
    final File tmp = File('${file.path}.tmp.$suffix');
    final Map<String, dynamic> serialized = all.map(
      (String k, HostAiMemory v) => MapEntry<String, dynamic>(k, v.toJson()),
    );
    final String jsonText =
        '${const JsonEncoder.withIndent('  ').convert(serialized)}\n';
    try {
      tmp.writeAsStringSync(jsonText, flush: true);
      tmp.renameSync(file.path);
      final FileStat st = file.statSync();
      _cachedAll = Map<String, HostAiMemory>.unmodifiable(all);
      _cachedModified = st.modified;
      _cachedSize = st.size;
    } catch (_) {
      _cachedAll = null;
      _cachedModified = null;
      _cachedSize = -1;
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  /// Reads all host memory records safely under the store mutex.
  Future<Map<String, HostAiMemory>> readAll() => runMutex(_readAllSync);

  /// Reads memory for a single [hostId].
  Future<HostAiMemory> getHostMemory(String hostId) async {
    if (!isSafeKey(hostId)) return const HostAiMemory();
    final Map<String, HostAiMemory> all = await readAll();
    return all[hostId] ?? const HostAiMemory();
  }

  /// Atomically reads, mutates, and persists [hostId]'s memory record under mutex.
  Future<HostAiMemory> mutateHostMemory(
    String hostId,
    FutureOr<HostAiMemory> Function(HostAiMemory current) mutator,
  ) {
    if (!isSafeKey(hostId)) return Future<HostAiMemory>.value(const HostAiMemory());
    return runMutex(() async {
      final Map<String, HostAiMemory> all = _readAllSync();
      final HostAiMemory current = all[hostId] ?? const HostAiMemory();
      final HostAiMemory next = await mutator(current);
      final HostAiMemory sanitized = _sanitize(next).copyWith(
        updatedAtMs: _nowMs(),
      );
      all[hostId] = sanitized;
      _writeAllAtomicSync(all);
      return sanitized;
    });
  }

  Future<HostAiMemory> setDefaultApp(
    String hostId,
    String category,
    AppCandidate app,
  ) {
    final String catKey = category.trim().toLowerCase();
    return mutateHostMemory(hostId, (HostAiMemory cur) {
      if (!isSafeKey(catKey)) return cur;
      final Map<String, AppCandidate> nextDefs =
          Map<String, AppCandidate>.from(cur.defaults);
      nextDefs[catKey] = AppCandidate(
        id: app.id,
        name: app.name,
        category: catKey,
        executable: app.executable,
        source: app.source,
      );
      return cur.copyWith(defaults: nextDefs);
    });
  }

  Future<HostAiMemory> clearDefaultApp(String hostId, String category) {
    final String catKey = category.trim().toLowerCase();
    return mutateHostMemory(hostId, (HostAiMemory cur) {
      if (!isSafeKey(catKey)) return cur;
      final Map<String, AppCandidate> nextDefs =
          Map<String, AppCandidate>.from(cur.defaults)..remove(catKey);
      return cur.copyWith(defaults: nextDefs);
    });
  }

  Future<HostAiMemory> addFact(String hostId, String fact) {
    final String clean = _clampFact(fact);
    return mutateHostMemory(hostId, (HostAiMemory cur) {
      if (clean.isEmpty) return cur;
      if (cur.facts.any((String f) => f.toLowerCase() == clean.toLowerCase())) {
        return cur;
      }
      final List<String> next = <String>[...cur.facts, clean];
      if (next.length > maxFacts) {
        next.removeRange(0, next.length - maxFacts);
      }
      return cur.copyWith(facts: next);
    });
  }

  Future<HostAiMemory> removeFact(String hostId, String needle) {
    final String cleanNeedle = needle.trim().toLowerCase();
    return mutateHostMemory(hostId, (HostAiMemory cur) {
      if (cleanNeedle.isEmpty) return cur;
      final List<String> next = cur.facts
          .where((String f) => !f.toLowerCase().contains(cleanNeedle))
          .toList(growable: false);
      return cur.copyWith(facts: next);
    });
  }

  Future<HostAiMemory> setSessionRules(String hostId, List<String> rules) {
    return mutateHostMemory(hostId, (HostAiMemory cur) {
      final List<String> next = rules
          .map(_clampFact)
          .where((String s) => s.isNotEmpty)
          .take(maxSessionRules)
          .toList(growable: false);
      return cur.copyWith(session: next);
    });
  }

  static String _clampFact(String raw) {
    final String t = raw.trim();
    if (t.length <= maxFactLength) return t;
    return t.substring(0, maxFactLength);
  }

  static HostAiMemory _sanitize(HostAiMemory mem) {
    final List<String> facts = mem.facts
        .map(_clampFact)
        .where((String s) => s.isNotEmpty)
        .take(maxFacts)
        .toList(growable: false);
    final List<String> sess = mem.session
        .map(_clampFact)
        .where((String s) => s.isNotEmpty)
        .take(maxSessionRules)
        .toList(growable: false);
    return HostAiMemory(
      defaults: Map<String, AppCandidate>.unmodifiable(mem.defaults),
      facts: List<String>.unmodifiable(facts),
      session: List<String>.unmodifiable(sess),
      discoveredApps: List<AppCandidate>.unmodifiable(mem.discoveredApps),
      updatedAtMs: mem.updatedAtMs,
    );
  }
}
