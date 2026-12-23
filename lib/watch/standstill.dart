/*
 * Standstill -- the watch over the whole server. Everything here runs on one
 * isolate; when it stops, nothing works and nothing says so: no log line, no
 * exit, and systemd sees a program that runs. On 2026-12-23 it stood still for
 * eleven minutes, until somebody complained.
 *
 * An isolate of its own (its own thread, sharing nothing with the main one)
 * asks the main isolate for a sign of life. None within [patience] and it
 * notes the incident, with what was being done ([doing]) and what the threads
 * wait for, and ends the program; systemd starts it again
 * (Restart=on-failure).
 *
 * This is mains-powered and one message a round, so the round is short: it is
 * how long everybody waits when it happens.
 */
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'incidents.dart';

class Standstill {
  Standstill._();

  static const int _room = 240;
  static Pointer<Uint8>? _note;
  static Isolate? _iso;

  /// What the main isolate is about to do, kept in memory both isolates can
  /// read: a blocked isolate cannot be asked. Cheap, for every call into a
  /// module.
  static void doing(String what) {
    final p = _note;
    if (p == null) return;
    var i = 0;
    for (; i < what.length && i < _room - 1; i++) {
      final c = what.codeUnitAt(i);
      p[i] = c < 128 ? c : 63;
    }
    p[i] = 0;
  }

  static String _read(int address) {
    final p = Pointer<Uint8>.fromAddress(address);
    final b = StringBuffer();
    for (var i = 0; i < _room && p[i] != 0; i++) {
      b.writeCharCode(p[i]);
    }
    return '$b';
  }

  static Future<void> start(
      {Duration every = const Duration(seconds: 20),
      Duration patience = const Duration(seconds: 40)}) async {
    if (_iso != null) return;
    final note = _note ??= calloc<Uint8>(_room);
    final here = RawReceivePort();
    here.handler = (Object? m) => (m as SendPort).send(null);
    _iso = await Isolate.spawn(_watch, (
      ask: here.sendPort,
      note: note.address,
      every: every,
      patience: patience,
      incidents: Incidents.path
    ), debugName: 'standstill');
  }

  static void _watch(
      ({SendPort ask, int note, Duration every, Duration patience, String? incidents}) a) {
    final sign = ReceivePort();
    Timer? deadline;
    void ask() {
      deadline = Timer(a.patience, () {
        final threads = <String, int>{};
        try {
          for (final t in Directory('/proc/self/task').listSync()) {
            String of(String f) => File('${t.path}/$f').readAsStringSync().trim();
            final s = of('stat');
            final state = s.substring(s.lastIndexOf(')') + 2).split(' ').first;
            threads.update('${of('comm')} $state', (n) => n + 1, ifAbsent: () => 1);
          }
        } catch (_) {}
        final doing = _read(a.note);
        Incidents.note('the server stood still for ${a.patience.inSeconds} s', 'restarting it',
            more: {
              'doing': doing.isEmpty ? 'no module' : doing,
              'threads': threads.entries.map((e) => '${e.value} ${e.key}').join(' / '),
            },
            at: a.incidents);
        // The plain way out may wait for the very isolate that hangs.
        Process.killPid(pid, ProcessSignal.sigkill);
      });
      a.ask.send(sign.sendPort);
    }

    sign.listen((_) {
      deadline?.cancel();
      Timer(a.every, ask);
    });
    ask();
  }
}
