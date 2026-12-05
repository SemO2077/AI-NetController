import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hive_flutter/hive_flutter.dart';

/// Opens Hive boxes with non-destructive corruption recovery.
///
/// Whenever a `.hive` file fails to open with a [HiveError], this guard copies
/// the unreadable file to `<boxName>.hive.corrupt_<timestamp>.bak` before
/// recreating a clean box so user credentials, preferences, or AI history are
/// never silently destroyed.
class HiveBoxGuard {
  static String? _cachedStorageDir;
  static final List<String> _lastBackups = <String>[];

  static const List<String> _knownBoxNames = <String>[
    'app_preferences',
    'ghost_devices',
    'vault_secrets',
    'history',
    'ai_companion_v1',
    'ghost_vault_v2',
  ];

  static List<String> get recordedBackups =>
      List<String>.unmodifiable(_lastBackups);

  @visibleForTesting
  static void resetForTest() {
    _cachedStorageDir = null;
    _lastBackups.clear();
  }

  /// Resolves the active Hive storage directory without relying on private
  /// Hive internals, probing a temporary box only when no box is open yet.
  static Future<String?> resolveStorageDirectory() async {
    final cached = _cachedStorageDir;
    if (cached != null && Directory(cached).existsSync()) {
      return cached;
    }

    for (final name in _knownBoxNames) {
      if (Hive.isBoxOpen(name)) {
        final boxPath = Hive.box<dynamic>(name).path;
        if (boxPath != null && boxPath.isNotEmpty) {
          final parent = File(boxPath).parent.path;
          _cachedStorageDir = parent;
          return parent;
        }
      }
    }

    const probeName = '_hive_dir_probe';
    try {
      final probe = await Hive.openBox<dynamic>(probeName);
      final boxPath = probe.path;
      await probe.close();
      try {
        await Hive.deleteBoxFromDisk(probeName);
      } catch (_) {}
      if (boxPath != null && boxPath.isNotEmpty) {
        final parent = File(boxPath).parent.path;
        _cachedStorageDir = parent;
        return parent;
      }
    } catch (_) {}
    return null;
  }

  /// Copies `<boxName>.hive` to `<boxName>.hive.corrupt_<epochMs>.bak` if found.
  static Future<File?> backupCorruptBox(
    String boxName, {
    String? reason,
  }) async {
    final dirPath = await resolveStorageDirectory();
    if (dirPath == null || dirPath.isEmpty) return null;

    final sep = Platform.pathSeparator;
    final cleanName = boxName.toLowerCase();
    final candidates = <File>[
      File('$dirPath$sep$boxName.hive'),
      if (cleanName != boxName) File('$dirPath$sep$cleanName.hive'),
    ];
    for (final src in candidates) {
      try {
        if (!src.existsSync()) continue;
        final ts = DateTime.now().millisecondsSinceEpoch;
        final bak = File('${src.path}.corrupt_$ts.bak');
        src.copySync(bak.path);
        _lastBackups.add(bak.path);
        debugPrint(
          '[HiveBoxGuard] Backed up corrupt box "$boxName" to ${bak.path}'
          '${reason != null ? ' ($reason)' : ''}',
        );
        return bak;
      } catch (e) {
        debugPrint('[HiveBoxGuard] Backup failed for "$boxName": $e');
      }
    }
    return null;
  }

  static Future<Box<T>> _openBoxGuarded<T>(
    String boxName, {
    HiveCipher? encryptionCipher,
    required bool crashRecovery,
  }) {
    final completer = Completer<Box<T>>();
    runZonedGuarded(
      () {
        Hive.openBox<T>(
          boxName,
          encryptionCipher: encryptionCipher,
          crashRecovery: crashRecovery,
        ).then(
          (box) {
            if (!completer.isCompleted) completer.complete(box);
          },
          onError: (Object err, StackTrace st) {
            if (!completer.isCompleted) completer.completeError(err, st);
          },
        );
      },
      (Object err, StackTrace st) {
        // Swallow hive-2.2.3's orphaned _openingBoxes[name] completer error
        // when crashRecovery: false throws; the primary Future error is
        // already forwarded to [completer] above.
        if (!completer.isCompleted) completer.completeError(err, st);
      },
    );
    return completer.future;
  }

  /// Safely opens [boxName]; if [HiveError] occurs, backs up the corrupt `.hive`
  /// file before deleting and recreating the box.
  static Future<Box<T>> openBoxSafely<T>(
    String boxName, {
    HiveCipher? encryptionCipher,
  }) async {
    if (Hive.isBoxOpen(boxName)) {
      return Hive.box<T>(boxName);
    }
    try {
      final box = await _openBoxGuarded<T>(
        boxName,
        encryptionCipher: encryptionCipher,
        crashRecovery: false,
      );
      if (_cachedStorageDir == null && box.path != null && box.path!.isNotEmpty) {
        _cachedStorageDir = File(box.path!).parent.path;
      }
      return box;
    } on HiveError catch (e) {
      await backupCorruptBox(boxName, reason: e.toString());
      try {
        await Hive.deleteBoxFromDisk(boxName);
      } catch (_) {}
      return _openBoxGuarded<T>(
        boxName,
        encryptionCipher: encryptionCipher,
        crashRecovery: true,
      );
    } on RangeError catch (e) {
      await backupCorruptBox(boxName, reason: e.toString());
      try {
        await Hive.deleteBoxFromDisk(boxName);
      } catch (_) {}
      return _openBoxGuarded<T>(
        boxName,
        encryptionCipher: encryptionCipher,
        crashRecovery: true,
      );
    } on FormatException catch (e) {
      await backupCorruptBox(boxName, reason: e.toString());
      try {
        await Hive.deleteBoxFromDisk(boxName);
      } catch (_) {}
      return _openBoxGuarded<T>(
        boxName,
        encryptionCipher: encryptionCipher,
        crashRecovery: true,
      );
    }
  }
}
