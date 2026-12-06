import 'package:flutter/material.dart';

import 'api/daemon_api.dart';
import 'app.dart';
import 'controller/host_controller.dart';

void main(List<String> args) {
  final apiUri = _parseApiUri(args);
  final controller = HostController(
    api: HttpDaemonApi(baseUri: apiUri),
  );
  runApp(HostControlApp(controller: controller));
}

Uri _parseApiUri(List<String> args) {
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg.startsWith('--api-url=')) {
      final parsed = Uri.tryParse(arg.substring('--api-url='.length));
      if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
        return parsed;
      }
    } else if (arg == '--api-url' && i + 1 < args.length) {
      final parsed = Uri.tryParse(args[i + 1]);
      if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
        return parsed;
      }
    }
  }
  return Uri.parse('http://127.0.0.1:3000');
}
