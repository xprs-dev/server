/*
 * The map timer's state from systemd: is maps-monthly.service running, did
 * it last fail, when does maps-monthly.timer run next, and the script's last
 * log line. Read-only; nothing here changes the machine.
 */
import 'dart:io';

import '../autostart/autostart.dart';
import 'maps_status.dart';

/// The scope whose systemd holds the map timer, or null when neither does.
ServiceScope? mapsTimerScope() {
  if (File('/etc/systemd/system/maps-monthly.timer').existsSync()) {
    return ServiceScope.system;
  }
  final home = Platform.environment['HOME'];
  final xdg = Platform.environment['XDG_CONFIG_HOME'];
  final base = (xdg != null && xdg.isNotEmpty) ? xdg : '$home/.config';
  if (home != null &&
      File('$base/systemd/user/maps-monthly.timer').existsSync()) {
    return ServiceScope.user;
  }
  return null;
}

Future<MapsService> readMapsService(ServiceScope? scope) async {
  if (scope == null) return const MapsService();
  final user = scope == ServiceScope.user;

  Future<String> show(String unit, String prop) async {
    try {
      final r = await Process.run('systemctl', [
        if (user) '--user',
        'show',
        unit,
        '-p',
        prop,
        '--value',
      ]);
      return r.exitCode == 0 ? (r.stdout as String).trim() : '';
    } on ProcessException {
      return '';
    }
  }

  final active = await show('maps-monthly.service', 'ActiveState');
  final result = await show('maps-monthly.service', 'Result');
  final next = await show('maps-monthly.timer', 'NextElapseUSecRealtime');
  String? last;
  try {
    final r = await Process.run('journalctl', [
      if (user) '--user',
      '-u',
      'maps-monthly.service',
      // The script's own lines, not systemd's about the unit.
      '-t',
      'maps_monthly.sh',
      '-n',
      '1',
      '-o',
      'cat',
      '--no-pager',
    ]);
    if (r.exitCode == 0) {
      last = (r.stdout as String).trim().split('\n').last;
      // The script stamps its own lines; the date is said elsewhere.
      last = last.replaceFirst(RegExp(r'^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d '), '');
      if (last.startsWith('-- ') || last.isEmpty) last = null;
      if (last != null && last.length > 90) {
        last = '${last.substring(0, 87)}...';
      }
    }
  } on ProcessException {
    last = null;
  }
  return MapsService(
    installed: true,
    running: active == 'activating' || active == 'active',
    failed: active == 'failed' || (result.isNotEmpty && result != 'success'),
    nextRun: _parseWhen(next),
    lastLine: last,
  );
}

/// systemd's "Fri 2027-01-01 00:03:34 CET": the date and time, local.
DateTime? _parseWhen(String s) {
  final m = RegExp(r'(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d)').firstMatch(s);
  return m == null ? null : DateTime.tryParse('${m[1]}T${m[2]}');
}
