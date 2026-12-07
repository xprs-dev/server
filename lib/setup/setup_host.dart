/*
 * The machine for `xprs-server setup` (Linux, systemd): the layout of an
 * install, its current state, the disk, the maps, and applying a plan
 * through the systemd backend's steps.
 */
import 'dart:io';

import '../autostart/autostart.dart';
import '../autostart/systemd.dart';
import '../maps/maps_status.dart';
import '../maps/maps_systemd.dart';
import 'disk.dart' as dsk;
import 'station_state.dart';
import 'term.dart';
import 'wizard.dart';

class SystemSetupHost implements SetupHost {
  SystemSetupHost({required this.exePath, this.configPath});

  /// The program running setup (the downloaded one, or the installed one).
  final String exePath;
  final String? configPath;

  @override
  SystemdLayout layout(ServiceScope scope) {
    if (scope == ServiceScope.system) return SystemdLayout.system();
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw ServiceException('HOME is not set; cannot place a user service');
    }
    return SystemdLayout.user(
      home,
      xdgConfig: Platform.environment['XDG_CONFIG_HOME'],
    );
  }

  @override
  StationState state(SystemdLayout l) => StationState.read(
    dataDir: l.dataDir,
    configPath: configPath ?? l.configPath,
    defaultMapsDir: l.defaultMapsDir,
  );

  @override
  dsk.DiskSpace? disk(String path) => dsk.diskSpaceOf(path);

  @override
  int bytesUnder(String path) => dsk.bytesUnder(path);

  @override
  MapsStatus maps(String dir) => MapsStatus.read(dir);

  @override
  Future<MapsService> mapsService() => readMapsService(mapsTimerScope());

  @override
  Future<void> apply(
    SetupPlan plan,
    SetupTerm t, {
    required bool dryRun,
  }) async {
    final l = plan.layout;
    final system = l.scope == ServiceScope.system;
    if (!dryRun && system && !_isRoot()) {
      throw ServiceException(
        'the system service needs root: sudo $exePath setup   (or --user)',
      );
    }

    // A user install keeps the program in ~/.local/bin; the system one is
    // copied to /opt by the backend.
    var exe = exePath;
    if (!system) {
      final xdgBin = Platform.environment['XDG_BIN_HOME'];
      final bin = (xdgBin != null && xdgBin.isNotEmpty)
          ? xdgBin
          : '${Platform.environment['HOME']}/.local/bin';
      final target = '$bin/xprs-server';
      if (target != exePath) {
        t.step('copy the program to $target');
        if (!dryRun) {
          await Directory(bin).create(recursive: true);
          await File(exePath).copy('$target.new');
          await Process.run('chmod', ['755', '$target.new']);
          await File('$target.new').rename(target);
        }
        exe = target;
      }
    }

    String? nsecPath;
    final seed = <String>[
      if (plan.callsignLength != null) ...[
        '--callsign-length',
        '${plan.callsignLength}',
      ],
      if (plan.owners != null)
        if (plan.owners!.isEmpty) ...[
          '--owner',
          'none',
        ] else
          for (final o in plan.owners!) ...['--owner', o.npub],
      if (plan.quotaGb != null) ...['--quota-gb', '${plan.quotaGb}'],
      if (plan.nickname != null) ...['--nickname', plan.nickname!],
    ];
    final fresh = !state(l).exists;
    try {
      if (plan.newNsec != null && !dryRun) {
        await Directory(l.dataDir).create(recursive: true);
        nsecPath = '${l.dataDir}/.setup-key';
        final f = File(nsecPath);
        await f.create();
        await Process.run('chmod', ['600', nsecPath]);
        await f.writeAsString(plan.newNsec!, flush: true);
        seed.addAll(['--nsec-file', nsecPath]);
      } else if (plan.nsecFile != null) {
        seed.addAll(['--nsec-file', plan.nsecFile!]);
      }
      final seeding = fresh || seed.isNotEmpty;

      final m = maps(plan.mapsDir);
      final steps = await AutostartBackend.forPlatform().installSteps(
        ServiceOptions(
          scope: l.scope,
          exePath: exe,
          configPath: configPath,
          dryRun: dryRun,
          seedArgs: seeding ? seed : null,
          mapsDir: plan.maps ? plan.mapsDir : null,
          startMaps: plan.maps && m.state != MapsState.ready,
        ),
      );
      for (final s in steps) {
        if (dryRun) {
          t.step(s.description);
          continue;
        }
        t.step(s.description);
        await s.run();
      }
      if (!dryRun) t.ok('Done.');
    } finally {
      if (nsecPath != null) {
        try {
          File(nsecPath).deleteSync();
        } on FileSystemException {
          // Already gone.
        }
      }
    }
  }

  @override
  Future<bool> running(ServiceScope scope) async {
    final backend = AutostartBackend.forPlatform();
    for (var i = 0; i < 15; i++) {
      if (await backend.isActive(scope)) return true;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    return false;
  }

  @override
  Future<List<String>> urls(int port) async {
    final out = <String>[];
    try {
      final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final i in ifs) {
        final n = i.name;
        if (n.startsWith('docker') ||
            n.startsWith('br-') ||
            n.startsWith('veth')) {
          continue;
        }
        for (final a in i.addresses) {
          if (a.isLoopback || a.isLinkLocal) continue;
          out.add(
            port == 80 ? 'http://${a.address}' : 'http://${a.address}:$port',
          );
        }
      }
    } on SocketException {
      // No interfaces to list: the summary says so.
    }
    return out;
  }

  static bool _isRoot() {
    final r = Process.runSync('id', ['-u']);
    return r.exitCode == 0 && (r.stdout as String).trim() == '0';
  }
}
