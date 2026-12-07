/*
 * `xprs-server setup`: install or reconfigure the station on this machine,
 * asking on the terminal. The one-line installer (docs/install.sh) only
 * downloads the program and hands over to this.
 *
 * A first install walks through the station's identity, its owner, the world
 * maps and the archive quota, shows what it is about to do, and does it. A
 * re-run shows the station as it is and keeps everything unless the person
 * chooses to change something; replacing the identity needs the current
 * callsign typed back.
 *
 * Without a terminal (or with --no-input) nothing is asked: flags decide,
 * an existing station is kept, a new one gets a random identity, 90% of the
 * room for the archive, and no maps unless --maps.
 *
 * The flow only talks to a [SetupTerm] and a [SetupHost], so tests drive it
 * with scripted answers and a host that records what it would do.
 */
import 'dart:io';

import 'package:reticulum/reticulum.dart' show NostrKeyGenerator;

import '../autostart/autostart.dart';
import '../autostart/systemd.dart';
import '../maps/maps_status.dart';
import 'disk.dart';
import 'first_run.dart';
import 'station_state.dart';
import 'term.dart';

/// What was asked for on the command line.
class SetupRequest {
  const SetupRequest({
    this.scope = ServiceScope.system,
    this.noInput = false,
    this.dryRun = false,
    this.nsecFile,
    this.callsignLength,
    this.owners,
    this.quotaGb,
    this.maps,
    this.mapsDir,
    this.replaceIdentity = false,
    this.nickname,
  });

  /// The station's name from --nickname; null: ask (or keep).
  final String? nickname;

  final ServiceScope scope;
  final bool noInput;
  final bool dryRun;
  final String? nsecFile;
  final int? callsignLength;

  /// npubs; ['none'] clears the owners.
  final List<String>? owners;
  final int? quotaGb;
  final bool? maps;
  final String? mapsDir;

  /// Without a terminal: replace an existing identity (with --nsec-file, or a
  /// new random one).
  final bool replaceIdentity;
}

/// What setup will do. Null fields keep what the station has.
class SetupPlan {
  SetupPlan({
    required this.layout,
    required this.callsign,
    this.newNsec,
    this.nsecFile,
    this.callsignLength,
    this.owners,
    this.quotaGb,
    required this.maps,
    required this.mapsDir,
    this.nickname,
  });

  /// A name given here; null keeps the one it has (none on a new station).
  String? nickname;

  final SystemdLayout layout;

  /// The station's callsign after setup ('' when first-run will pick one).
  String callsign;

  /// A new identity chosen here (never printed, never in argv).
  String? newNsec;

  /// A new identity from a file the person gave.
  String? nsecFile;
  int? callsignLength;

  /// The owners after setup; null keeps them.
  List<Owner>? owners;
  int? quotaGb;
  bool maps;
  String mapsDir;

  bool get replacesIdentity => newNsec != null || nsecFile != null;
}

/// The machine, as setup sees it.
abstract class SetupHost {
  SystemdLayout layout(ServiceScope scope);
  StationState state(SystemdLayout l);
  DiskSpace? disk(String path);
  int bytesUnder(String path);
  MapsStatus maps(String dir);
  Future<MapsService> mapsService();

  /// Installs and starts everything in [plan], saying each step on [t].
  Future<void> apply(SetupPlan plan, SetupTerm t, {required bool dryRun});

  /// Whether the service is up (waits a little for it).
  Future<bool> running(ServiceScope scope);

  /// Where a browser reaches the web chat.
  Future<List<String>> urls(int port);
}

class SetupWizard {
  SetupWizard(this.t, this.host, {required this.version});

  final SetupTerm t;
  final SetupHost host;
  final String version;

  Future<SetupPlan?> run(SetupRequest r) async {
    t.banner(version);
    final l = host.layout(r.scope);
    final before = host.state(l);
    final asking = t.interactive && !r.noInput && !r.dryRun;

    t.line();
    t.line(
      r.scope == ServiceScope.system
          ? 'This sets up a system service on port ${l.defaultHttpPort}, started at boot.'
          : 'This sets up a service for your user on port ${l.defaultHttpPort}, started at login.',
    );

    final plan = SetupPlan(
      layout: l,
      callsign: before.callsign ?? '',
      callsignLength: r.callsignLength,
      maps: r.maps ?? before.mapsDir != null,
      mapsDir: r.mapsDir ?? before.mapsDir ?? l.defaultMapsDir,
    );
    if (r.owners != null) plan.owners = _ownersFrom(r.owners!);
    if (r.quotaGb != null) plan.quotaGb = r.quotaGb;
    if (r.nickname != null && r.nickname!.trim().isNotEmpty) {
      plan.nickname = r.nickname!.trim();
    }
    if (r.nsecFile != null) {
      plan.nsecFile = r.nsecFile;
      plan.callsign = _callsignInFile(r.nsecFile!, r.callsignLength) ?? '';
    }

    var changeAll = !before.exists;
    if (before.exists) {
      _showExisting(before, plan.mapsDir);
      if (asking) {
        changeAll = !t.confirm(
          'Keep these settings and only update the program?',
        );
      }
    }

    if (!asking) {
      _quiet(r, before, plan);
    } else if (changeAll) {
      await _identity(r, before, plan);
      _name(before, plan);
      _owners(before, plan);
      await _maps(before, plan);
      _quota(before, plan);
    } else if (plan.nsecFile != null) {
      // A key given on the command line is never taken silently.
      await _identity(r, before, plan);
    }

    _review(before, plan);
    if (asking && !t.confirm(before.exists ? 'Apply now?' : 'Install now?')) {
      t.line();
      t.note('Nothing was changed.');
      return null;
    }

    t.section(r.dryRun ? 'What would happen' : 'Installing');
    await host.apply(plan, t, dryRun: r.dryRun);
    if (r.dryRun) return plan;

    await _summary(r.scope, plan);
    return plan;
  }

  /// The callsign of the key in [path], to show; null when it cannot be read
  /// (first-run says why when it runs).
  String? _callsignInFile(String path, int? length) {
    try {
      final nsec = File(path).readAsStringSync().trim();
      return NostrKeyGenerator.isValidNsec(nsec)
          ? stationCallsignOf(nsec, length: length)
          : null;
    } on FileSystemException {
      return null;
    }
  }

  List<Owner> _ownersFrom(List<String> given) {
    if (given.length == 1 && given.first.trim().toLowerCase() == 'none') {
      return const [];
    }
    return [
      for (final g in given)
        Owner.parse(g) ?? (throw FirstRunException('$g is not an npub')),
    ];
  }

  // ---------------------------------------------------------------- show

  String _adminsText(StationState s) {
    if (s.owners.isEmpty && s.webAdmin == null) {
      return 'none yet (claimed from the web chat)';
    }
    final o = s.owners.isEmpty ? '' : s.owners.join(', ');
    if (s.webAdmin == null || s.owners.contains(s.webAdmin)) return o;
    return o.isEmpty
        ? '${s.webAdmin} (web chat only)'
        : '$o; web chat: ${s.webAdmin}';
  }

  void _showExisting(StationState s, String mapsDir) {
    final m = host.maps(mapsDir);
    t.card('This machine already runs a station', [
      ('Station', s.callsign!),
      ('Owner', _adminsText(s)),
      ('Archive quota', s.quotaGb == null ? 'not set' : _gbText(s.quotaGb!)),
      (
        'World maps',
        s.mapsDir == null && m.state == MapsState.none ? 'off' : m.summary(),
      ),
    ]);
  }

  String _gbText(int gb) => gb == 0 ? 'off' : '$gb GB';

  // ------------------------------------------------------------- identity

  Future<void> _identity(SetupRequest r, StationState s, SetupPlan p) async {
    t.section('Station identity');
    if (p.nsecFile != null &&
        s.exists &&
        p.callsign.isNotEmpty &&
        p.callsign != s.callsign) {
      t.warn(
        'The key in ${p.nsecFile} is ${p.callsign}, not ${s.callsign}: '
        '${s.callsign} and what was said to it stay behind.',
      );
      final typed = t.ask('Type ${s.callsign} to replace it') ?? '';
      if (typed.trim().toUpperCase() != s.callsign) {
        p.nsecFile = null;
        p.callsign = s.callsign!;
        t.ok('Keeping ${s.callsign}.');
        return;
      }
    }
    if (p.nsecFile != null) {
      t.ok(
        p.callsign.isEmpty
            ? 'Using the station key in ${p.nsecFile}.'
            : 'Station ${p.callsign}, from ${p.nsecFile}.',
      );
      return;
    }
    if (s.exists) {
      t.note('${s.callsign} is how every other station knows this one.');
      if (t.confirm('Keep station ${s.callsign}?')) return;
      t.warn(
        'A new identity is a new callsign: ${s.callsign} and what was '
        'said to it stay behind.',
      );
      final nsec = _chooseKey(r);
      if (nsec == null) return;
      final typed = t.ask('Type ${s.callsign} to replace it') ?? '';
      if (typed.trim().toUpperCase() != s.callsign) {
        t.ok('Keeping ${s.callsign}.');
        return;
      }
      p.newNsec = nsec;
      p.callsign = stationCallsignOf(nsec, length: r.callsignLength);
      return;
    }
    t.note(
      "The station's own key; its callsign is how every other station knows it.",
    );
    final nsec = _chooseKey(r);
    if (nsec != null) {
      p.newNsec = nsec;
      p.callsign = stationCallsignOf(nsec, length: r.callsignLength);
    }
  }

  /// The station's name: the owner's choice, never a default. Enter keeps
  /// the one it has, or none (the callsign alone).
  void _name(StationState s, SetupPlan p) {
    if (p.nickname != null) return;
    t.section('Station name');
    t.note('A name people see beside the callsign, e.g. "Rooftop Lisbon".');
    final a = (t.ask(
              'Station name',
              hint: s.nickname.isEmpty
                  ? 'Enter: none, the callsign alone'
                  : 'Enter: keep "${s.nickname}"',
            ) ??
            '')
        .trim();
    if (a.isNotEmpty) p.nickname = a;
  }

  /// A new random key the person accepts, or an imported one.
  String? _chooseKey(SetupRequest r) {
    while (true) {
      final keys = NostrKeyGenerator.generateKeyPair();
      final call = stationCallsignOf(keys.nsec, length: r.callsignLength);
      t.line();
      t.field('Callsign', call);
      final a =
          (t.ask(
                    'Take this callsign?',
                    hint: 'Enter yes · r another · i import an nsec',
                  ) ??
                  '')
              .trim()
              .toLowerCase();
      if (a.isEmpty || a == 'y' || a == 'yes') {
        t.ok('Station $call.');
        return keys.nsec;
      }
      if (a == 'r') continue;
      if (a == 'i') {
        final n = (t.ask('Station nsec', hint: 'hidden', secret: true) ?? '')
            .trim();
        if (!NostrKeyGenerator.isValidNsec(n)) {
          t.warn('That is not an nsec.');
          continue;
        }
        t.ok(
          'Station ${stationCallsignOf(n, length: r.callsignLength)}, imported.',
        );
        return n;
      }
      t.note('Press Enter to take it, r for another, i to import.');
    }
  }

  // ---------------------------------------------------------------- owner

  void _owners(StationState s, SetupPlan p) {
    t.section('Owner');
    t.note('The owner runs this station: Administration in the web chat, and');
    t.note('from their own phone in the Devices app. Paste their npub');
    t.note(
      '(XPRS app: Profile, Share). Up to $kMaxOwners, separated by spaces.',
    );
    final now = s.owners.isNotEmpty ? s.owners.join(', ') : s.webAdmin;
    while (true) {
      final a =
          (t.ask(
                    'Owner npub',
                    hint: now == null
                        ? 'Enter: claim it later'
                        : 'Enter keeps $now',
                  ) ??
                  '')
              .trim();
      if (a.isEmpty) {
        if (now == null) {
          t.note(
            'The first person on this network to open Administration claims it.',
          );
        } else if (s.owners.isEmpty && s.webAdmin != null) {
          t.ok('Keeping ${s.webAdmin}.');
        } else {
          t.ok('Keeping $now.');
        }
        return;
      }
      if (a.toLowerCase() == 'none') {
        p.owners = const [];
        t.ok('No owner: it is claimed from the web chat.');
        return;
      }
      final words = a
          .split(RegExp(r'[\s,]+'))
          .where((w) => w.isNotEmpty)
          .toList();
      final owners = [for (final w in words) Owner.parse(w)];
      if (owners.contains(null)) {
        t.warn('Not an npub: ${words[owners.indexOf(null)]}');
        continue;
      }
      if (owners.length > kMaxOwners) {
        t.warn('At most $kMaxOwners owners.');
        continue;
      }
      p.owners = owners.cast<Owner>();
      t.ok('Owner ${p.owners!.map((o) => o.callsign).join(', ')}.');
      return;
    }
  }

  // ----------------------------------------------------------------- maps

  Future<void> _maps(StationState s, SetupPlan p) async {
    t.section('World maps');
    final m = host.maps(p.mapsDir);
    t.note(
      'The web chat map, served by this station itself (no outside tiles):',
    );
    t.note('the Protomaps planet, about 140 GB, fetched in the background and');
    t.note(
      'renewed monthly, plus world maps at zoom 6, 8 and 10 (about 4.5 GB).',
    );
    if (m.state != MapsState.none) {
      t.field('Now', m.summary(service: await host.mapsService()));
    }
    final need = m.bytesStillNeeded;
    final disk = host.disk(p.mapsDir);
    final room = disk == null || disk.free >= need;
    if (!room) {
      t.warn(
        'The disk has ${MapsStatus.gb(disk.free)} free; the maps need '
        '${MapsStatus.gb(need)}.',
      );
    }
    p.maps = t.confirm(
      'Host the world maps here?',
      yes:
          s.mapsDir != null ||
          (room && m.state == MapsState.none) ||
          m.state != MapsState.none,
    );
    if (p.maps) {
      t.ok(
        m.state == MapsState.ready
            ? 'Maps kept in ${p.mapsDir}.'
            : 'Maps in ${p.mapsDir}; the download starts when setup ends.',
      );
    } else {
      t.ok('No maps.');
    }
  }

  // ---------------------------------------------------------------- quota

  QuotaPlan? _quotaPlan(SetupPlan p) {
    final disk = host.disk(p.layout.dataDir);
    if (disk == null) return null;
    final m = host.maps(p.mapsDir);
    final sameDisk = (host.disk(p.mapsDir)?.total ?? -1) == disk.total;
    return QuotaPlan(
      disk: disk,
      archiveBytes: host.bytesUnder(p.layout.dataDir),
      mapsBytes: p.maps && sameDisk ? m.bytesStillNeeded : 0,
    );
  }

  void _quota(StationState s, SetupPlan p) {
    t.section('Archive');
    t.note('The archive keeps messages and files for the people who use this');
    t.note('station. Give it most of the disk; the system keeps a margin.');
    final q = _quotaPlan(p);
    if (q == null) {
      final a = t.ask('Archive quota in GB', hint: '0 = off') ?? '';
      final n = int.tryParse(a.trim());
      if (n != null && n >= 0) p.quotaGb = n;
      return;
    }
    t.line();
    t.field('Disk', '${q.totalGb} GB, ${q.freeGb} GB free');
    if (q.mapsGb > 0) t.field('Maps', 'still need ${q.mapsGb} GB');
    t.field('Kept free', '${q.marginGb} GB for the system');
    t.field('Archive room', '${q.roomGb} GB');
    t.line();
    for (var i = 0; i < QuotaPlan.percents.length; i++) {
      final pct = QuotaPlan.percents[i];
      final mark = pct == QuotaPlan.defaultPercent ? '  (suggested)' : '';
      t.line(
        '[${i + 1}]  ${'$pct%'.padRight(4)}  ${'${q.gbFor(pct)} GB'.padLeft(8)}$mark',
      );
    }
    t.line('[4]  an amount in GB');
    t.line('[0]  off: archive nothing for others');
    final keep = s.quotaGb;
    final suggested = QuotaPlan.percents.indexOf(QuotaPlan.defaultPercent) + 1;
    while (true) {
      final a =
          (t.ask(
                    'Archive quota',
                    hint: keep == null
                        ? 'Enter = $suggested'
                        : 'Enter keeps ${_gbText(keep)}',
                  ) ??
                  '')
              .trim();
      if (a.isEmpty && keep != null) {
        t.ok('Keeping ${_gbText(keep)}.');
        return;
      }
      if (a == '4') {
        final g = int.tryParse((t.ask('How many GB?') ?? '').trim());
        if (g == null || g < 0) {
          t.warn('A whole number of GB, please.');
          continue;
        }
        _setQuota(p, q, g);
        return;
      }
      final g = q.parse(a);
      if (g == null) {
        t.warn('Pick 1, 2, 3, 4 or 0 (or type 200GB, 85%).');
        continue;
      }
      _setQuota(p, q, g);
      return;
    }
  }

  void _setQuota(SetupPlan p, QuotaPlan q, int gb) {
    p.quotaGb = gb;
    if (gb > q.roomGb) {
      t.warn(
        '$gb GB is more than the ${q.roomGb} GB of room; the disk may fill.',
      );
    }
    t.ok('Archive quota ${_gbText(gb)}.');
  }

  // -------------------------------------------------------- no questions

  void _quiet(SetupRequest r, StationState s, SetupPlan p) {
    if (s.exists && r.replaceIdentity && p.nsecFile == null) {
      final keys = NostrKeyGenerator.generateKeyPair();
      p.newNsec = keys.nsec;
      p.callsign = stationCallsignOf(keys.nsec, length: r.callsignLength);
    }
    if (s.exists && !r.replaceIdentity && p.nsecFile != null) {
      throw FirstRunException(
        'this machine already runs ${s.callsign}; add --replace-identity '
        'to replace it with the key in ${p.nsecFile}',
      );
    }
    if (!s.exists && p.quotaGb == null) {
      p.quotaGb = _quotaPlan(p)?.defaultGb;
    }
  }

  // --------------------------------------------------------------- review

  void _review(StationState s, SetupPlan p) {
    final ownersText = p.owners == null
        ? _adminsText(s)
        : p.owners!.isEmpty
        ? 'none yet (claimed from the web chat)'
        : p.owners!.map((o) => o.callsign).join(', ');
    final station = p.replacesIdentity
        ? (p.callsign.isEmpty
              ? 'from ${p.nsecFile}'
              : p.nsecFile != null
              ? '${p.callsign} (key from ${p.nsecFile})'
              : '${p.callsign} (new)')
        : (s.callsign ?? 'a new random callsign');
    final quota = p.quotaGb ?? s.quotaGb;
    final name = p.nickname ?? s.nickname;
    t.card(s.exists ? 'Setup will keep or change' : 'Setup will install', [
      ('Station', station),
      ('Name', name.isEmpty ? 'none (the callsign alone)' : name),
      ('Owner', ownersText),
      ('Archive quota', quota == null ? 'not set' : _gbText(quota)),
      ('World maps', p.maps ? p.mapsDir : 'off'),
      ('Service', '${p.layout.scope.name}, port ${p.layout.defaultHttpPort}'),
      ('Data', p.layout.dataDir),
    ]);
  }

  // -------------------------------------------------------------- summary

  Future<void> _summary(ServiceScope scope, SetupPlan p) async {
    final up = await host.running(scope);
    final after = host.state(p.layout);
    final port = after.httpPort ?? p.layout.defaultHttpPort;
    final urls = await host.urls(port);
    final m = host.maps(p.mapsDir);
    final sudo = scope == ServiceScope.system ? 'sudo ' : '';
    final ctl = scope == ServiceScope.system ? 'systemctl' : 'systemctl --user';
    final jctl = scope == ServiceScope.system
        ? 'journalctl'
        : 'journalctl --user';
    t.card(
      up
          ? 'Your station is running'
          : 'Installed, but the service is not running yet',
      [
        ('Station', after.callsign ?? p.callsign),
        ('Web chat', urls.isEmpty ? 'http://<this machine>' : urls.first),
        for (final u in urls.skip(1)) ('', u),
        ('Owner', _adminsText(after)),
        (
          'Archive quota',
          after.quotaGb == null ? 'not set' : _gbText(after.quotaGb!),
        ),
        (
          'World maps',
          p.maps ? m.summary(service: await host.mapsService()) : 'off',
        ),
      ],
    );
    t.line();
    t.field('Change it', '${sudo}xprs-server setup');
    if (p.maps) t.field('Maps', 'xprs-server maps');
    t.field('Status', '$ctl status xprs-server');
    t.field('Log', '$jctl -u xprs-server -f');
    t.field('Guide', 'https://xprs.dev/server');
    if (!up) {
      t.line();
      t.warn('The service did not come up: look at the log above.');
    }
    t.line();
  }
}
