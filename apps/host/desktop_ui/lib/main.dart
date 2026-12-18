import 'package:flutter/material.dart';

import 'api/daemon_api.dart';
import 'app.dart';
import 'controller/host_controller.dart';
import 'controller/host_preferences.dart';
import 'theme/cyber_glass_theme.dart';

/// Parsed command-line options for `ainet_host_ui.exe`.
class DesktopLaunchOptions {
  const DesktopLaunchOptions({this.apiUri, this.controlToken});

  final Uri? apiUri;
  final String? controlToken;

  static DesktopLaunchOptions parse(List<String> args) {
    Uri? apiUri;
    String? controlToken;

    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      if (arg.startsWith('--api-url=')) {
        final parsed = Uri.tryParse(arg.substring('--api-url='.length));
        if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
          apiUri = parsed;
        }
      } else if (arg == '--api-url' && i + 1 < args.length) {
        final parsed = Uri.tryParse(args[++i]);
        if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
          apiUri = parsed;
        }
      } else if (arg.startsWith('--control-token=')) {
        final token = arg.substring('--control-token='.length).trim();
        if (token.isNotEmpty) controlToken = token;
      } else if (arg == '--control-token' && i + 1 < args.length) {
        final token = args[++i].trim();
        if (token.isNotEmpty) controlToken = token;
      }
    }

    return DesktopLaunchOptions(apiUri: apiUri, controlToken: controlToken);
  }
}

void main(List<String> args) {
  final options = DesktopLaunchOptions.parse(args);
  final prefsStore = HostPreferencesStore();
  final prefs = prefsStore.loadSync();
  final apiUri = options.apiUri ??
      prefs.controlBaseUri ??
      Uri.parse('http://127.0.0.1:3000');

  final controller = HostController(
    api: HttpDaemonApi(baseUri: apiUri, controlToken: options.controlToken),
    initialControlToken: options.controlToken,
    prefsStore: prefsStore,
    pollInterval: Duration(seconds: prefs.pollIntervalSeconds ?? 2),
    initialThemeMode: prefs.themeMode ?? AppThemeMode.dark,
    initialAccent: prefs.accentPreset ?? CyberAccentPreset.cyan,
    initialRimStyle: prefs.rimStyle ?? DesktopRimStyle.chromatic,
    initialCornerStyle: prefs.cornerStyle ?? DesktopCornerStyle.squircle,
    initialBackdropMode: prefs.backdropMode ?? DesktopBackdropMode.caustics,
  );
  runApp(HostControlApp(controller: controller));
}
