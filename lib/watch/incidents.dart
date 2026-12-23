/*
 * Incidents -- what went wrong on this server and what was done about it, for
 * whoever looks weeks later: a module that hung and was started again, a
 * standstill of the whole server that ended in a restart.
 *
 * Each is a line in the log and a line in `incidents.jsonl` in the data
 * folder: a busy station's journal turns over within a day, this file keeps
 * the last [keep]. No words of anybody and no keys: names of modules, times,
 * states.
 */
import 'dart:convert';
import 'dart:io';

class Incidents {
  Incidents._();
  static File? _file;
  static const int keep = 500;

  static void init(String dataDir) => _file = File('$dataDir/incidents.jsonl');
  static String? get path => _file?.path;

  /// Written at once and without waiting for anything: the program may be
  /// about to end.
  static void note(String what, String action, {Map<String, Object?> more = const {}, String? at}) {
    stderr.writeln('incident: $what; $action'
        '${more.isEmpty ? '' : ' (${more.entries.map((e) => '${e.key}: ${e.value}').join(', ')})'}');
    final p = at ?? path;
    if (p == null) return;
    try {
      final f = File(p);
      final line = '${jsonEncode({
            't': DateTime.now().toIso8601String().substring(0, 19),
            'what': what,
            'action': action,
            ...more
          })}\n';
      if (f.existsSync() && f.lengthSync() > 400 * keep) {
        final l = f.readAsLinesSync();
        f.writeAsStringSync('${l.skip(l.length ~/ 2).join('\n')}\n', flush: true);
      }
      f.writeAsStringSync(line, mode: FileMode.append, flush: true);
    } catch (_) {}
  }

  /// The newest [n], oldest first.
  static List<Map<String, dynamic>> last([int n = 10]) {
    try {
      final l = _file!.readAsLinesSync();
      return [
        for (final s in l.skip(l.length > n ? l.length - n : 0))
          jsonDecode(s) as Map<String, dynamic>
      ];
    } catch (_) {
      return const [];
    }
  }
}
