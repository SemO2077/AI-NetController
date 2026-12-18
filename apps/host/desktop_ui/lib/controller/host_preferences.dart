import 'dart:convert';
import 'dart:io';

import '../theme/cyber_glass_theme.dart';

/// Persisted Desktop UI preferences stored as JSON under
/// `%LOCALAPPDATA%\AI NetController\desktop_ui_prefs.json`.
class DesktopUiPreferences {
  const DesktopUiPreferences({
    this.themeMode,
    this.accentPreset,
    this.rimStyle,
    this.cornerStyle,
    this.backdropMode,
    this.pollIntervalSeconds,
    this.controlBaseUri,
  });

  factory DesktopUiPreferences.fromJson(Map<String, Object?> json) {
    T? enumByName<T extends Enum>(List<T> values, Object? raw) {
      if (raw is! String) return null;
      for (final value in values) {
        if (value.name == raw) return value;
      }
      return null;
    }

    final rawUri = json['controlBaseUri']?.toString();
    final parsedUri = rawUri != null && rawUri.isNotEmpty
        ? Uri.tryParse(rawUri)
        : null;
    final validUri = parsedUri != null &&
            parsedUri.hasScheme &&
            (parsedUri.scheme == 'http' || parsedUri.scheme == 'https') &&
            parsedUri.host.isNotEmpty
        ? parsedUri
        : null;

    final rawPoll = json['pollInterval'];
    final pollSec = rawPoll is num
        ? rawPoll.round()
        : (rawPoll is String ? int.tryParse(rawPoll) : null);

    return DesktopUiPreferences(
      themeMode: enumByName(AppThemeMode.values, json['themeMode']),
      accentPreset: enumByName(CyberAccentPreset.values, json['accentPreset']),
      rimStyle: enumByName(DesktopRimStyle.values, json['rimStyle']),
      cornerStyle: enumByName(DesktopCornerStyle.values, json['cornerStyle']),
      backdropMode:
          enumByName(DesktopBackdropMode.values, json['backdropMode']),
      pollIntervalSeconds:
          pollSec != null && pollSec >= 1 && pollSec <= 60 ? pollSec : null,
      controlBaseUri: validUri,
    );
  }

  final AppThemeMode? themeMode;
  final CyberAccentPreset? accentPreset;
  final DesktopRimStyle? rimStyle;
  final DesktopCornerStyle? cornerStyle;
  final DesktopBackdropMode? backdropMode;
  final int? pollIntervalSeconds;
  final Uri? controlBaseUri;

  Map<String, Object?> toJson() => <String, Object?>{
        if (themeMode != null) 'themeMode': themeMode!.name,
        if (accentPreset != null) 'accentPreset': accentPreset!.name,
        if (rimStyle != null) 'rimStyle': rimStyle!.name,
        if (cornerStyle != null) 'cornerStyle': cornerStyle!.name,
        if (backdropMode != null) 'backdropMode': backdropMode!.name,
        if (pollIntervalSeconds != null) 'pollInterval': pollIntervalSeconds,
        if (controlBaseUri != null)
          'controlBaseUri': controlBaseUri!.toString(),
      };
}

/// Zero-dependency JSON file store for [DesktopUiPreferences].
class HostPreferencesStore {
  HostPreferencesStore({File? file}) : _file = file ?? defaultPrefsFile();

  final File _file;

  File get file => _file;

  static File defaultPrefsFile() {
    final env = Platform.environment;
    final base = Platform.isWindows
        ? (env['LOCALAPPDATA'] ?? env['APPDATA'] ?? Directory.systemTemp.path)
        : (env['XDG_CONFIG_HOME'] ??
            (env['HOME'] != null
                ? '${env['HOME']}/.config'
                : Directory.systemTemp.path));
    final sep = Platform.pathSeparator;
    return File('$base${sep}AI NetController${sep}desktop_ui_prefs.json');
  }

  Future<DesktopUiPreferences> load() async {
    try {
      if (!await _file.exists()) {
        return const DesktopUiPreferences();
      }
      final raw = await _file.readAsString();
      if (raw.trim().isEmpty) {
        return const DesktopUiPreferences();
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return const DesktopUiPreferences();
      }
      return DesktopUiPreferences.fromJson(
        decoded.map((k, v) => MapEntry(k.toString(), v)),
      );
    } catch (_) {
      return const DesktopUiPreferences();
    }
  }

  DesktopUiPreferences loadSync() {
    try {
      if (!_file.existsSync()) {
        return const DesktopUiPreferences();
      }
      final raw = _file.readAsStringSync();
      if (raw.trim().isEmpty) {
        return const DesktopUiPreferences();
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return const DesktopUiPreferences();
      }
      return DesktopUiPreferences.fromJson(
        decoded.map((k, v) => MapEntry(k.toString(), v)),
      );
    } catch (_) {
      return const DesktopUiPreferences();
    }
  }

  Future<void> save(DesktopUiPreferences prefs) async {
    try {
      final parent = _file.parent;
      if (!await parent.exists()) {
        await parent.create(recursive: true);
      }
      final content = const JsonEncoder.withIndent('  ').convert(prefs.toJson());
      await _file.writeAsString(content, flush: true);
    } catch (_) {
      // Non-fatal: UI still operates with in-memory preferences.
    }
  }
}
