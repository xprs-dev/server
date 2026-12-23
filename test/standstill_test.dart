/// A server that stands still is ended, and what it was doing is on record.
@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('a blocked main isolate: noted with what it was doing, and ended', () async {
    final dir = Directory.systemTemp.createTempSync('stand');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sw = Stopwatch()..start();
    final p = await Process.start(
        Platform.resolvedExecutable, ['run', 'test/standstill/hangs.dart', dir.path]);
    final said = p.stderr.transform(utf8.decoder).join();
    final out = p.stdout.transform(utf8.decoder).join();
    final code = await p.exitCode.timeout(const Duration(seconds: 90));
    expect(code, isNot(0), reason: 'systemd starts it again only then');
    expect(await out, contains('working'), reason: 'left alone while it answered');
    expect(sw.elapsed, greaterThan(const Duration(seconds: 4)));
    expect(await said, contains('incident: the server stood still'));
    final row = jsonDecode(File('${dir.path}/incidents.jsonl').readAsLinesSync().single) as Map;
    expect(row['doing'], 'terminal chat module_handle_event');
    expect(row['threads'], isNotEmpty);
    expect(row['action'], 'restarting it');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
