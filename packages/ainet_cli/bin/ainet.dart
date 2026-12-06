import 'dart:io';

import 'package:ainet_cli/ainet_cli.dart';

Future<void> main(List<String> args) async {
  final AinetCliRunner runner = AinetCliRunner();
  final int code = await runner.run(args);
  exitCode = code;
}
