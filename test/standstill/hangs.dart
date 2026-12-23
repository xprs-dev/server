// Works for three seconds, then blocks its main isolate for good.
import 'dart:io';

import 'package:xprs_server/watch/incidents.dart';
import 'package:xprs_server/watch/standstill.dart';

Future<void> main(List<String> a) async {
  Incidents.init(a[0]);
  await Standstill.start(
      every: const Duration(milliseconds: 300), patience: const Duration(seconds: 2));
  await Future<void>.delayed(const Duration(seconds: 3));
  stdout.writeln('working');
  await stdout.flush();
  Standstill.doing('terminal chat module_handle_event');
  sleep(const Duration(minutes: 5));
}
