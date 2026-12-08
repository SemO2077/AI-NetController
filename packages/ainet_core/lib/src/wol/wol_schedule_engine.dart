import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';

import '../security/network_validators.dart';
import 'wol_broadcaster.dart';
import 'wol_packet.dart';

/// Persisted Wake-on-LAN schedule record matching `apps/web/server.ts`.
@immutable
class WolSchedule {
  final String id;
  final String name;
  final String time; // HH:mm (24h)
  final List<String> days; // ['mon', 'tue', ...] or empty for every day
  final String targetType; // 'single' | 'all' | 'tag' | 'selected'
  final String? targetHostId;
  final String? mac;
  final List<String> targetMacs;
  final String? secureOn;
  final String? broadcastIp;
  final int port;
  final bool enabled;

  const WolSchedule({
    required this.id,
    required this.name,
    required this.time,
    this.days = const <String>[],
    this.targetType = 'single',
    this.targetHostId,
    this.mac,
    this.targetMacs = const <String>[],
    this.secureOn,
    this.broadcastIp,
    this.port = 9,
    this.enabled = true,
  });

  List<String> resolvedMacs() {
    final Set<String> out = <String>{};
    if (mac != null && mac!.trim().isNotEmpty) {
      final String? norm = NetworkValidators.normalizeMac(mac!);
      if (norm != null) out.add(norm);
    }
    for (final String m in targetMacs) {
      final String? norm = NetworkValidators.normalizeMac(m);
      if (norm != null) out.add(norm);
    }
    return out.toList(growable: false);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'time': time,
        'days': days,
        'targetType': targetType,
        if (targetHostId != null) 'targetHostId': targetHostId,
        if (mac != null) 'mac': mac,
        if (targetMacs.isNotEmpty) 'targetMacs': targetMacs,
        if (secureOn != null) 'secureOn': secureOn,
        if (broadcastIp != null) 'broadcastIp': broadcastIp,
        'port': port,
        'enabled': enabled,
      };

  factory WolSchedule.fromJson(Map<dynamic, dynamic> json) {
    final List<String> parsedDays = json['days'] is List
        ? (json['days'] as List)
            .map((Object? d) => d.toString().trim().toLowerCase())
            .where((String d) => d.isNotEmpty)
            .map((String d) => d.length > 3 ? d.substring(0, 3) : d)
            .toList(growable: false)
        : const <String>[];
    final List<String> parsedTargetMacs = json['targetMacs'] is List
        ? (json['targetMacs'] as List)
            .map((Object? m) => m is Map ? (m['mac'] ?? '').toString() : m.toString())
            .map((String s) => s.trim())
            .where((String s) => s.isNotEmpty)
            .toList(growable: false)
        : const <String>[];
    final int rawPort = json['port'] is num ? (json['port'] as num).toInt() : 9;
    return WolSchedule(
      id: (json['id'] ?? '').toString().trim(),
      name: (json['name'] ?? 'Scheduled Wake').toString().trim(),
      time: (json['time'] ?? '').toString().trim(),
      days: parsedDays,
      targetType: (json['targetType'] ?? 'single').toString().trim(),
      targetHostId: json['targetHostId']?.toString(),
      mac: json['mac']?.toString() ?? json['targetMac']?.toString(),
      targetMacs: parsedTargetMacs,
      secureOn: json['secureOn']?.toString(),
      broadcastIp: json['broadcastIp']?.toString(),
      port: NetworkValidators.isValidPort(rawPort) ? rawPort : 9,
      enabled: json['enabled'] != false,
    );
  }
}

/// Persistent Wake-on-LAN schedule engine with atomic JSON persistence and
/// per-minute deduplicated execution.
class WolScheduleEngine {
  static const List<String> _weekdayKeys = <String>[
    'mon',
    'tue',
    'wed',
    'thu',
    'fri',
    'sat',
    'sun',
  ];
  static final Random _rnd = Random.secure();

  final File storageFile;
  final WolBroadcaster broadcaster;
  final DateTime Function() _clock;
  final Map<String, String> _firedMinuteKey = <String, String>{};
  Timer? _timer;
  bool _tickRunning = false;
  List<WolSchedule>? _cachedSchedules;
  DateTime? _cachedModified;
  int _cachedSize = -1;

  WolScheduleEngine({
    required this.storageFile,
    WolBroadcaster? broadcaster,
    DateTime Function()? clock,
  })  : broadcaster = broadcaster ?? const WolBroadcaster(),
        _clock = clock ?? DateTime.now;

  List<WolSchedule> loadSchedules() {
    if (!storageFile.existsSync()) {
      _cachedSchedules = const <WolSchedule>[];
      _cachedModified = null;
      _cachedSize = -1;
      return const <WolSchedule>[];
    }
    try {
      final FileStat st = storageFile.statSync();
      if (_cachedSchedules != null &&
          _cachedModified == st.modified &&
          _cachedSize == st.size) {
        return _cachedSchedules!;
      }
      final String raw = storageFile.readAsStringSync();
      if (raw.trim().isEmpty) {
        _cachedSchedules = const <WolSchedule>[];
        _cachedModified = st.modified;
        _cachedSize = st.size;
        return const <WolSchedule>[];
      }
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <WolSchedule>[];
      final List<WolSchedule> parsed = decoded
          .whereType<Map<dynamic, dynamic>>()
          .map(WolSchedule.fromJson)
          .where((WolSchedule s) => s.id.isNotEmpty)
          .toList(growable: false);
      _cachedSchedules = parsed;
      _cachedModified = st.modified;
      _cachedSize = st.size;
      return parsed;
    } catch (_) {
      return const <WolSchedule>[];
    }
  }

  void saveSchedules(List<WolSchedule> schedules) {
    final Directory parent = storageFile.parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }
    final File tmp =
        File('${storageFile.path}.tmp.${_rnd.nextInt(0x7FFFFFFF)}');
    final String jsonText =
        '${const JsonEncoder.withIndent('  ').convert(schedules.map((WolSchedule s) => s.toJson()).toList(growable: false))}\n';
    try {
      tmp.writeAsStringSync(jsonText, flush: true);
      tmp.renameSync(storageFile.path);
      _cachedSchedules = List<WolSchedule>.unmodifiable(schedules);
      final FileStat st = storageFile.statSync();
      _cachedModified = st.modified;
      _cachedSize = st.size;
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  void upsertSchedule(WolSchedule schedule) {
    final List<WolSchedule> current = loadSchedules().toList();
    final int idx = current.indexWhere((WolSchedule s) => s.id == schedule.id);
    if (idx >= 0) {
      current[idx] = schedule;
    } else {
      current.add(schedule);
    }
    saveSchedules(current);
  }

  bool removeSchedule(String id) {
    final List<WolSchedule> current = loadSchedules().toList();
    final int before = current.length;
    current.removeWhere((WolSchedule s) => s.id == id);
    if (current.length == before) return false;
    saveSchedules(current);
    return true;
  }

  /// Evaluates all persisted schedules at [overrideNow] (or current clock) and
  /// dispatches WoL packets for matching schedules once per minute.
  Future<List<WolDispatchResult>> evaluateTick([DateTime? overrideNow]) async {
    if (_tickRunning) return const <WolDispatchResult>[];
    _tickRunning = true;
    try {
      final List<WolSchedule> schedules = loadSchedules();
      if (schedules.isEmpty) return const <WolDispatchResult>[];

      final DateTime now = overrideNow ?? _clock();
      final String hhmm =
          '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
      final String dayKey = _weekdayKeys[now.weekday - 1];
      final String minuteStamp =
          '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} $hhmm';

      if (_firedMinuteKey.length > 200) {
        _firedMinuteKey.removeWhere(
          (String _, String v) => v != minuteStamp,
        );
      }

      final List<WolDispatchResult> results = <WolDispatchResult>[];
      for (final WolSchedule sched in schedules) {
        if (!sched.enabled || sched.time != hhmm) continue;
        if (sched.days.isNotEmpty && !sched.days.contains(dayKey)) continue;
        if (_firedMinuteKey[sched.id] == minuteStamp) continue;

        final List<String> macs = sched.resolvedMacs();
        if (macs.isEmpty) continue;

        _firedMinuteKey[sched.id] = minuteStamp;
        final String bcast = (sched.broadcastIp != null &&
                validateBroadcastIpv4(sched.broadcastIp!))
            ? sched.broadcastIp!
            : '255.255.255.255';

        for (final String targetMac in macs) {
          final WolDispatchResult res = await broadcaster.sendWake(
            mac: targetMac,
            broadcastIp: bcast,
            port: sched.port,
            secureOn: sched.secureOn ?? '',
          );
          results.add(res);
        }
      }
      return results;
    } finally {
      _tickRunning = false;
    }
  }

  void start({Duration interval = const Duration(seconds: 15)}) {
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => unawaited(evaluateTick()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }
}
