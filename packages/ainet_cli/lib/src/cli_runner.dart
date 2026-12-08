import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';

import 'commands/benchmark_command.dart';
import 'commands/build_command.dart';
import 'commands/manifest_command.dart';
import 'commands/publish_command.dart';
import 'commands/sign_command.dart';
import 'commands/sync_version_command.dart';
import 'commands/test_command.dart';
import 'commands/verify_command.dart';
import 'common.dart';

/// Typed `package:args` command runner for the `ainet` CLI.
class AinetCliRunner extends CommandRunner<int> {
  AinetCliRunner({
    BuildProcessRunner buildRunner = defaultBuildProcessRunner,
    this.out,
    this.err,
  }) : super(
          'ainet',
          'AI NetController — Unified Typed Dart Build, Signing, Manifest, Publish, Benchmark & Test CLI.',
        ) {
    argParser.addFlag(
      'version',
      negatable: false,
      help: 'Print current AI NetController version from VERSION.json and exit.',
    );

    addCommand(SyncVersionCommand(out: out, err: err));
    addCommand(ManifestCommand(out: out, err: err));
    addCommand(SignCommand(out: out, err: err));
    addCommand(VerifyCommand(out: out, err: err));
    addCommand(BuildCommand(processRunner: buildRunner, out: out, err: err));
    addCommand(PublishCommand(out: out, err: err));
    addCommand(BenchmarkCommand(out: out, err: err));
    addCommand(TestCommand(processRunner: buildRunner, out: out, err: err));
  }

  final StringSink? out;
  final StringSink? err;

  @override
  Future<int> run(Iterable<String> args) async {
    final StringSink stdoutSink = out ?? stdout;
    final StringSink stderrSink = err ?? stderr;
    final List<String> cleanArgs = args.toList();
    if (cleanArgs.isNotEmpty && cleanArgs.first == '--') {
      cleanArgs.removeAt(0);
    }
    try {
      final ArgResults top = parse(cleanArgs);
      if (top['version'] as bool) {
        final Directory root = resolveRepoRoot();
        final String tag = getReleaseTag(root);
        stdoutSink.writeln('ainet $tag (${formatBetaLabel(tag)})');
        return 0;
      }
      final int? result = await runCommand(top);
      return result ?? 0;
    } on UsageException catch (e) {
      stderrSink.writeln(e.message);
      stderrSink.writeln();
      stderrSink.writeln(e.usage);
      return 64;
    }
  }
}
