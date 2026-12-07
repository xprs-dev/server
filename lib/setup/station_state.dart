/*
 * What an installed station already is, read from its data directory and
 * config file without starting it: its callsign, its owners and web chat
 * administrator, its archive quota, and where its maps are. The setup
 * wizard shows this on a re-run and keeps whatever is not changed.
 */
import 'dart:convert';
import 'dart:io';

import '../config/server_config.dart';
import '../host/paths.dart';

class StationState {
  const StationState({
    this.callsign,
    this.nickname = '',
    this.owners = const [],
    this.webAdmin,
    this.quotaGb,
    this.mapsDir,
    this.httpPort,
  });

  /// Null: no station here yet.
  final String? callsign;

  /// Its name ('' when it has none).
  final String nickname;

  /// The station's owners (station/admin.json), callsigns.
  final List<String> owners;

  /// The web chat administrator's callsign, if one was set.
  final String? webAdmin;
  final int? quotaGb;

  /// The maps folder this station shares, if it has one.
  final String? mapsDir;
  final int? httpPort;

  bool get exists => callsign != null;

  /// Everyone who administers it, owners first.
  List<String> get admins => [
    ...owners,
    if (webAdmin != null && !owners.contains(webAdmin)) webAdmin!,
  ];

  static StationState read({
    required String dataDir,
    required String configPath,
    required String defaultMapsDir,
  }) {
    final root = '$dataDir/.local/share/xprs';
    Object? json(String path) {
      try {
        final f = File(path);
        return f.existsSync() ? jsonDecode(f.readAsStringSync()) : null;
      } catch (_) {
        return null;
      }
    }

    String? callsign;
    var nickname = '';
    final profiles = json('$root/profiles.json');
    if (profiles is Map && profiles['profiles'] is List) {
      final list = (profiles['profiles'] as List).whereType<Map>().toList();
      final active = profiles['activeId'] ?? profiles['active'];
      final p = list.firstWhere(
        (m) => m['id'] == active,
        orElse: () => list.isEmpty ? const {} : list.first,
      );
      callsign = p['callsign'] as String?;
      nickname = (p['nickname'] as String?) ?? '';
    }

    final settings = json(settingsPathFor(dataDir));
    int? quota;
    String? admin;
    if (settings is Map) {
      final q = settings['archive.quotaGb'];
      quota = q is int ? q : (q is num ? q.toInt() : null);
      final a = settings['webchat.admin'];
      if (a is String) {
        try {
          admin = (jsonDecode(a) as Map)['call'] as String?;
        } catch (_) {
          admin = null;
        }
      }
    }

    final adminJson = json('$root/station/admin.json');
    final owners = <String>[
      if (adminJson is Map && adminJson['owners'] is List)
        for (final c in adminJson['owners'] as List) c.toString().toUpperCase(),
    ];

    String? mapsDir;
    int? port;
    if (File(configPath).existsSync()) {
      try {
        final c = ServerConfig.resolve(
          file: loadConfigFile(configPath),
          fileName: configPath,
          cli: const {},
        );
        port = c.httpPort;
        for (final d in c.shareDirs) {
          if (File('$d/bin/maps_monthly.sh').existsSync() ||
              File('$d/planet.pmtiles').existsSync() ||
              d == defaultMapsDir) {
            mapsDir = d;
            break;
          }
        }
      } catch (_) {
        // A config the server would refuse is not setup's to judge here.
      }
    }

    return StationState(
      callsign: callsign,
      nickname: nickname,
      owners: owners,
      webAdmin: admin,
      quotaGb: quota,
      mapsDir: mapsDir,
      httpPort: port,
    );
  }
}
