/*
 * systemd backend (Linux).
 *
 *  --system  /etc/systemd/system/xprs-server.service, a dedicated `xprs` user,
 *            the binary copied to /opt/xprs-server, data in /var/lib/xprs-server,
 *            config in /etc/xprs-server/config.yaml, port 80, sandboxed.
 *  --user    ~/.config/systemd/user/xprs-server.service, no root: runs the
 *            binary where it is, data in ~/.local/share/xprs-server, port
 *            8080 (a user cannot bind 80).
 *
 * The unit is generated from the binary's own path, so installing needs
 * nothing but the binary: the web page is compiled into it.
 *
 * Beside the service, a timer (xprs-server-update.timer) runs
 * `xprs-server update` every six hours so the installation follows the
 * releases on GitHub (lib/update/updater.dart, config `auto_update`).
 */
import 'dart:io';

import '../config/server_config.dart';
import '../maps/maps_files.dart';
import 'autostart.dart';

const _unitName = 'xprs-server.service';
const _updateService = 'xprs-server-update.service';
const _updateTimer = 'xprs-server-update.timer';

/// `xprs-server` on the PATH for the system install.
const _pathLink = '/usr/local/bin/xprs-server';

/// The system log's size limit, set by the system install: journald trims
/// the oldest entries past it, so a busy station never fills the disk with
/// logs (its default allows up to 4 GB). Named 50- so that an administrator's
/// own drop-in with a later name still wins.
const journaldDropIn = '/etc/systemd/journald.conf.d/50-xprs-server.conf';
const journaldMaxUse = '1G';

String renderJournaldLimit() => '''
# Written by xprs-server install-service: the system log stays under
# $journaldMaxUse, the oldest entries are trimmed first. Removed by
# uninstall-service. Override with a later-named file in this directory.
[Journal]
SystemMaxUse=$journaldMaxUse
''';

/// Where each scope keeps its files. Pure, so tests can check them.
class SystemdLayout {
  SystemdLayout.system()
    : scope = ServiceScope.system,
      unitPath = '/etc/systemd/system/$_unitName',
      configPath = '/etc/xprs-server/config.yaml',
      dataDir = '/var/lib/xprs-server',
      installDir = '/opt/xprs-server',
      defaultHttpPort = 80;

  SystemdLayout.user(String home, {String? xdgConfig})
    : scope = ServiceScope.user,
      unitPath = '${_xdg(xdgConfig, home)}/systemd/user/$_unitName',
      configPath = '${_xdg(xdgConfig, home)}/xprs-server/config.yaml',
      dataDir = '$home/.local/share/xprs-server',
      installDir = null,
      defaultHttpPort = 8080;

  final ServiceScope scope;
  final String unitPath;
  final String configPath;
  final String dataDir;

  /// Where the binary is copied (system only; user runs in place).
  final String? installDir;
  final int defaultHttpPort;

  String get _unitDir => unitPath.substring(0, unitPath.lastIndexOf('/'));
  String get updateServicePath => '$_unitDir/$_updateService';
  String get updateTimerPath => '$_unitDir/$_updateTimer';
  String get mapsServicePath => '$_unitDir/maps-monthly.service';
  String get mapsTimerPath => '$_unitDir/maps-monthly.timer';

  /// The maps live in /srv/maps for the system service, and beside the data
  /// directory for a user service (which cannot write /srv).
  String get defaultMapsDir =>
      scope == ServiceScope.system ? '/srv/maps' : '$dataDir/maps';

  static String _xdg(String? xdg, String home) =>
      (xdg != null && xdg.isNotEmpty) ? xdg : '$home/.config';
}

/// Lines a child printed, set in under the step that ran it.
String _indent(String text) =>
    text.split('\n').map((l) => l.isEmpty ? l : '      $l').join('\n');

String _q(String s) => s.contains(' ') ? '"$s"' : s;

/// The unit file for [l], running [exe] with [configPath].
String renderUnit(
  SystemdLayout l, {
  required String exe,
  required String configPath,
}) {
  final system = l.scope == ServiceScope.system;
  return '''
[Unit]
Description=XPRS server edition (Reticulum transport, LAN bridge, web chat)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
${system ? 'User=xprs\nGroup=xprs\n' : ''}# The core keeps its tree under \$HOME/.local/share/xprs: give the server its own.
Environment=HOME=${l.dataDir}
${system ? 'StateDirectory=xprs-server\nStateDirectoryMode=0700\n' : ''}WorkingDirectory=${l.dataDir}
ExecStart=${_q(exe)} --config ${_q(configPath)}
NoNewPrivileges=true
PrivateTmp=true
${system ? '''# Port 80 without running as root.
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ProtectSystem=strict
ProtectHome=true
MemoryMax=1G
# A person may log in with their private key itself: it is in memory only, so
# this memory is never swapped to disk nor written out by a crash.
MemorySwapMax=0
LimitCORE=0
''' : ''}Restart=on-failure
RestartSec=5

[Install]
WantedBy=${system ? 'multi-user.target' : 'default.target'}
''';
}

/// The oneshot unit the timer starts: `xprs-server update`, as the user that
/// owns the binary (root for the system scope, since it writes /opt).
String renderUpdateService(
  SystemdLayout l, {
  required String exe,
  required String configPath,
}) =>
    '''
[Unit]
Description=XPRS server: install a newer release (xprs-server update)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${_q(exe)} update --config ${_q(configPath)}
''';

/// Every six hours, half an hour of jitter, and once ten minutes after boot.
String renderUpdateTimer(SystemdLayout l) => '''
[Unit]
Description=XPRS server: look for a newer release every six hours

[Timer]
OnBootSec=10min
OnUnitActiveSec=6h
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
''';

/// The existing maps unit, with only the user, directory and command changed
/// for this install scope. The map download and cut logic stays in the files
/// the server repo already carries.
String renderMapsService(
  SystemdLayout l, {
  required String source,
  required String mapsDir,
}) {
  final system = l.scope == ServiceScope.system;
  final out = <String>[];
  for (final line in source.split('\n')) {
    if (line.startsWith('User=')) {
      if (system) out.add('User=xprs');
      continue;
    }
    if (line.startsWith('Group=')) {
      if (system) out.add('Group=xprs');
      continue;
    }
    if (line.startsWith('Environment=MAPS_DIR=')) {
      out.add('Environment=${_q('MAPS_DIR=$mapsDir')}');
      continue;
    }
    if (line.startsWith('ExecStart=')) {
      out.add('ExecStart=${_q('$mapsDir/bin/maps_monthly.sh')}');
      continue;
    }
    out.add(line);
  }
  return out.join('\n');
}

class SystemdBackend implements AutostartBackend {
  @override
  String get name => 'systemd';

  SystemdLayout _layout(ServiceScope s) {
    if (s == ServiceScope.system) return SystemdLayout.system();
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw ServiceException('HOME is not set; cannot place a --user service');
    }
    return SystemdLayout.user(
      home,
      xdgConfig: Platform.environment['XDG_CONFIG_HOME'],
    );
  }

  List<String> _ctl(ServiceScope s, List<String> args) => [
    if (s == ServiceScope.user) '--user',
    ...args,
  ];

  Future<void> _systemctl(
    ServiceScope s,
    List<String> args, {
    bool allowFail = false,
  }) async {
    final r = await Process.run('systemctl', _ctl(s, args));
    if (r.exitCode != 0 && !allowFail) {
      throw ServiceException(
        'systemctl ${_ctl(s, args).join(' ')} failed: ${r.stderr}'.trim(),
      );
    }
  }

  static Future<void> _writeFile(String path, String text, int mode) async {
    final f = File(path);
    await f.parent.create(recursive: true);
    await f.writeAsString(text);
    await Process.run('chmod', [mode.toRadixString(8), path]);
  }

  /// Copy through a temp name so a running binary can be replaced.
  static Future<void> _copyAtomic(String from, String to, int mode) async {
    await Directory(File(to).parent.path).create(recursive: true);
    await File(from).copy('$to.new');
    await Process.run('chmod', [mode.toRadixString(8), '$to.new']);
    await File('$to.new').rename(to);
  }

  @override
  Future<List<ServiceStep>> installSteps(ServiceOptions o) async {
    final l = _layout(o.scope);
    final system = o.scope == ServiceScope.system;
    if (!o.dryRun) {
      if (system && !_isRoot()) {
        throw ServiceException(
          'installing the system service needs root: sudo ${o.exePath} '
          'install-service --system   (or use --user)',
        );
      }
      if (_isDartVm(o.exePath)) {
        throw ServiceException(
          'this is the Dart VM, not the compiled server: '
          'run dart compile exe bin/xprs_server.dart -o build/xprs-server, '
          'then ./build/xprs-server install-service',
        );
      }
    }
    final exe = system ? '${l.installDir}/xprs-server' : o.exePath;
    final cfg = o.configPath ?? l.configPath;
    final mapsDir = o.mapsDir;

    return [
      if (system)
        ServiceStep('create system user xprs (if missing)', () async {
          final id = await Process.run('id', ['-u', 'xprs']);
          if (id.exitCode == 0) return;
          final r = await Process.run('useradd', [
            '--system',
            '--home-dir',
            l.dataDir,
            '--shell',
            '/usr/sbin/nologin',
            'xprs',
          ]);
          if (r.exitCode != 0) {
            throw ServiceException('useradd failed: ${r.stderr}'.trim());
          }
        }),
      if (system && o.exePath != exe)
        ServiceStep('copy the program to $exe', () async {
          await _copyAtomic(o.exePath, exe, 493); // 0755
        }),
      if (system)
        ServiceStep('link $_pathLink to it', () async {
          final link = Link(_pathLink);
          if (link.existsSync() || File(_pathLink).existsSync()) {
            if (link.existsSync() && link.targetSync() == exe) return;
            await File(_pathLink).delete();
          }
          await Directory(File(_pathLink).parent.path).create(recursive: true);
          await link.create(exe);
        }),
      ServiceStep('create data directory ${l.dataDir}', () async {
        await Directory(l.dataDir).create(recursive: true);
      }),
      ServiceStep(
        'write $cfg with port ${l.defaultHttpPort} (kept if it exists)',
        () async {
          final f = File(cfg);
          final dirs = [if (mapsDir != null) mapsDir];
          if (!f.existsSync()) {
            await _writeFile(
              cfg,
              defaultConfigYaml(
                httpPort: l.defaultHttpPort,
                dataDir: l.dataDir,
                shareDirs: dirs,
              ),
              system ? 420 : 384,
            );
            return;
          }
          if (mapsDir == null) return;
          final before = await f.readAsString();
          final after = addShareDirToYaml(before, mapsDir);
          if (after != before) await f.writeAsString(after);
        },
      ),
      if (mapsDir != null)
        ServiceStep('install the map helper in $mapsDir/bin', () async {
          await Directory('$mapsDir/bin').create(recursive: true);
          await _writeFile(
            '$mapsDir/bin/maps_monthly.sh',
            mapsFile('maps_monthly.sh'),
            493,
          );
          await _writeFile(
            '$mapsDir/bin/pmtiles_zoom_cut.py',
            mapsFile('pmtiles_zoom_cut.py'),
            420,
          );
          await _writeFile(
            l.mapsServicePath,
            renderMapsService(
              l,
              source: mapsFile('maps-monthly.service'),
              mapsDir: mapsDir,
            ),
            420,
          );
          await _writeFile(
            l.mapsTimerPath,
            mapsFile('maps-monthly.timer'),
            420,
          );
          if (system) {
            final r = await Process.run('chown', ['-R', 'xprs:xprs', mapsDir]);
            if (r.exitCode != 0) {
              throw ServiceException(
                'chown $mapsDir failed: ${r.stderr}'.trim(),
              );
            }
          }
        }),
      ServiceStep('write ${l.unitPath}', () async {
        await _writeFile(
          l.unitPath,
          renderUnit(l, exe: exe, configPath: cfg),
          420,
        );
      }),
      ServiceStep(
        'write ${l.updateServicePath} and ${l.updateTimerPath}',
        () async {
          await _writeFile(
            l.updateServicePath,
            renderUpdateService(l, exe: exe, configPath: cfg),
            420,
          );
          await _writeFile(l.updateTimerPath, renderUpdateTimer(l), 420);
        },
      ),
      if (o.seedArgs != null)
        ServiceStep('stop the running service before seeding', () async {
          await _systemctl(o.scope, ['stop', _unitName], allowFail: true);
        }),
      if (o.seedArgs != null)
        ServiceStep('seed the station identity, owners and quota', () async {
          final p = await Process.start(
            exe,
            ['first-run', ...o.seedArgs!, '--config', cfg],
            environment: {...Platform.environment, 'HOME': l.dataDir},
          );
          // Its lines sit under the step that ran it.
          await Future.wait([
            p.stdout
                .transform(const SystemEncoding().decoder)
                .forEach((t) => stdout.write(_indent(t))),
            p.stderr
                .transform(const SystemEncoding().decoder)
                .forEach((t) => stderr.write(_indent(t))),
          ]);
          final rc = await p.exitCode;
          if (rc != 0) {
            throw ServiceException('first-run failed with exit code $rc');
          }
        }),
      if (system)
        // It may hold passwords and tokens: root writes it, the server
        // reads it, nobody else.
        ServiceStep('close $cfg to other users', () async {
          await Process.run('chown', ['root:xprs', cfg]);
          await Process.run('chmod', ['640', cfg]);
        }),
        ServiceStep('give ${l.dataDir} to xprs', () async {
          final r = await Process.run('chown', ['-R', 'xprs:xprs', l.dataDir]);
          if (r.exitCode != 0) {
            throw ServiceException(
              'chown ${l.dataDir} failed: ${r.stderr}'.trim(),
            );
          }
        }),
      if (system)
        ServiceStep(
          'keep the system log under $journaldMaxUse ($journaldDropIn)',
          () => ensureLogLimit(),
        ),
      ServiceStep(
        'systemctl ${_ctl(o.scope, ['daemon-reload']).join(' ')}',
        () => _systemctl(o.scope, ['daemon-reload']),
      ),
      ServiceStep('enable at boot and (re)start the service', () async {
        await _systemctl(o.scope, ['enable', _unitName]);
        await _systemctl(o.scope, ['restart', _unitName]);
      }),
      ServiceStep('enable the update timer (every six hours)', () async {
        await _systemctl(o.scope, ['enable', '--now', _updateTimer]);
      }),
      if (mapsDir != null)
        ServiceStep('enable the monthly maps timer', () async {
          await _systemctl(o.scope, ['daemon-reload']);
          await _systemctl(o.scope, ['enable', '--now', 'maps-monthly.timer']);
        }),
      if (mapsDir != null && o.startMaps)
        ServiceStep('start the map download now (in the background)', () async {
          await _systemctl(o.scope, [
            'start',
            '--no-block',
            'maps-monthly.service',
          ]);
        }),
    ];
  }

  @override
  Future<List<ServiceStep>> uninstallSteps(ServiceOptions o) async {
    final l = _layout(o.scope);
    if (!o.dryRun && o.scope == ServiceScope.system && !_isRoot()) {
      throw ServiceException(
        'removing the system service needs root: '
        'sudo ${o.exePath} uninstall-service --system',
      );
    }
    return [
      ServiceStep('stop and disable the service and the timers', () async {
        await _systemctl(o.scope, [
          'disable',
          '--now',
          _unitName,
        ], allowFail: true);
        await _systemctl(o.scope, [
          'disable',
          '--now',
          _updateTimer,
        ], allowFail: true);
        await _systemctl(o.scope, [
          'disable',
          '--now',
          'maps-monthly.timer',
        ], allowFail: true);
      }),
      ServiceStep(
        'remove ${l.unitPath}, the update units, the maps units'
        '${o.scope == ServiceScope.system ? ' and the log limit' : ''}',
        () async {
          for (final p in [
            l.unitPath,
            l.updateServicePath,
            l.updateTimerPath,
            l.mapsServicePath,
            l.mapsTimerPath,
          ]) {
            final f = File(p);
            if (f.existsSync()) await f.delete();
          }
          if (o.scope == ServiceScope.system) {
            final limit = File(journaldDropIn);
            if (limit.existsSync()) await limit.delete();
            final link = Link(_pathLink);
            if (link.existsSync() &&
                link.targetSync() == '${l.installDir}/xprs-server') {
              await link.delete();
            }
          }
        },
      ),
      ServiceStep(
        'systemctl daemon-reload',
        () => _systemctl(o.scope, ['daemon-reload']),
      ),
    ];
  }

  @override
  Future<int> status(ServiceScope scope) async {
    final p = await Process.start(
      'systemctl',
      _ctl(scope, ['status', _unitName, '--no-pager']),
      mode: ProcessStartMode.inheritStdio,
    );
    return p.exitCode;
  }

  @override
  List<String> notes(ServiceScope scope, {required bool installing}) {
    final l = _layout(scope);
    if (!installing) {
      return [
        'Kept: ${l.configPath} and the data in ${l.dataDir} '
            '(identity and archive). Delete them by hand to start fresh.',
      ];
    }
    return [
      'Config: ${l.configPath}  (edit it, then: '
          '${scope == ServiceScope.user ? 'systemctl --user' : 'systemctl'} '
          'restart xprs-server)',
      'Logs:   ${scope == ServiceScope.user ? 'journalctl --user' : 'journalctl'}'
          ' -u xprs-server -f',
      'Updates: newer releases install themselves every six hours '
          '(auto_update in the config; xprs-server update --dry-run to look)',
      if (scope == ServiceScope.user)
        'To start at boot without logging in: loginctl enable-linger '
            '\$USER',
    ];
  }

  @override
  Future<ServiceScope?> installedScope(String exePath) async {
    final sys = SystemdLayout.system();
    if (exePath == '${sys.installDir}/xprs-server' &&
        File(sys.unitPath).existsSync()) {
      return ServiceScope.system;
    }
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    final user = SystemdLayout.user(
      home,
      xdgConfig: Platform.environment['XDG_CONFIG_HOME'],
    );
    final f = File(user.unitPath);
    if (f.existsSync() && f.readAsStringSync().contains(exePath)) {
      return ServiceScope.user;
    }
    return null;
  }

  @override
  Future<void> restart(ServiceScope scope) =>
      _systemctl(scope, ['restart', _unitName]);

  @override
  Future<bool> isActive(ServiceScope scope) async {
    final r = await Process.run(
      'systemctl',
      _ctl(scope, ['is-active', _unitName]),
    );
    return r.exitCode == 0 && (r.stdout as String).trim() == 'active';
  }

  /// True for `dart` / `dartaotruntime`: the program was not compiled.
  static bool isDartVm(String exe) => _isDartVm(exe);

  /// Writes [journaldDropIn] when it is missing or differs, and restarts
  /// journald so it trims to the limit at once. Needs root. Also run by
  /// `xprs-server update`, so stations installed before the limit get it.
  /// True when it changed something.
  static Future<bool> ensureLogLimit() async {
    final f = File(journaldDropIn);
    final want = renderJournaldLimit();
    if (f.existsSync() && f.readAsStringSync() == want) return false;
    await _writeFile(journaldDropIn, want, 420); // 0644
    await Process.run('systemctl', ['restart', 'systemd-journald']);
    return true;
  }

  static bool isRoot() => _isRoot();

  static bool _isRoot() {
    final r = Process.runSync('id', ['-u']);
    return r.exitCode == 0 && (r.stdout as String).trim() == '0';
  }

  static bool _isDartVm(String exe) {
    final base = exe.split('/').last;
    return base == 'dart' || base == 'dartaotruntime';
  }
}
