/// The process modules run in, built once for the tests: what is started must
/// be a program, and `dart run` would take seconds for each.
library;

import 'dart:io';

import 'package:xprs_server/wapps/module_process.dart';

Future<void> useModuleHost() async {
  final exe = File('.dart_tool/module_host').absolute;
  final newest = [
    for (final d in ['lib/wapps', 'bin', '../core/lib/src/storage'])
      ...Directory(d).listSync().whereType<File>().map((f) => f.lastModifiedSync())
  ].reduce((a, b) => a.isAfter(b) ? a : b);
  if (!exe.existsSync() || exe.lastModifiedSync().isBefore(newest)) {
    final r = await Process.run(Platform.resolvedExecutable,
        ['compile', 'exe', 'bin/module_host.dart', '-o', exe.path]);
    if (r.exitCode != 0) throw StateError('${r.stdout}${r.stderr}');
  }
  ModuleProcess.command = [exe.path];
}
