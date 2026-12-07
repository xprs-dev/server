import 'dart:io';

import 'package:reticulum/reticulum.dart' show NostrKeyGenerator;
import 'package:test/test.dart';
import 'package:xprs_server/autostart/autostart.dart';
import 'package:xprs_server/autostart/systemd.dart';
import 'package:xprs_server/maps/maps_status.dart';
import 'package:xprs_server/setup/disk.dart';
import 'package:xprs_server/setup/first_run.dart';
import 'package:xprs_server/setup/station_state.dart';
import 'package:xprs_server/setup/term.dart';
import 'package:xprs_server/setup/wizard.dart';

const _gb = 1000000000;

/// A machine that records the plan instead of installing it.
class FakeHost implements SetupHost {
  FakeHost({
    this.before = const StationState(),
    this.free = 295 * _gb,
    MapsStatus? maps,
  }) : _maps = maps;

  StationState before;
  final int free;
  final MapsStatus? _maps;
  SetupPlan? applied;
  bool dry = false;

  @override
  SystemdLayout layout(ServiceScope scope) => SystemdLayout.system();
  @override
  StationState state(SystemdLayout l) => before;
  @override
  DiskSpace? disk(String path) => DiskSpace(total: 468 * _gb, free: free);
  @override
  int bytesUnder(String path) => 0;
  @override
  MapsStatus maps(String dir) => _maps ?? MapsStatus(dir: dir);
  @override
  Future<MapsService> mapsService() async => const MapsService();
  @override
  Future<void> apply(
    SetupPlan plan,
    SetupTerm t, {
    required bool dryRun,
  }) async {
    applied = plan;
    dry = dryRun;
  }

  @override
  Future<bool> running(ServiceScope scope) async => true;
  @override
  Future<List<String>> urls(int port) async => ['http://192.168.1.50'];
}

MapsStatus _readyMaps() => MapsStatus(
  dir: '/srv/maps',
  planet: const MapsFile('planet-20261203.pmtiles', 140 * _gb),
  cuts: const [
    MapsFile('world-z6-20261203.pmtiles', 45000000),
    MapsFile('world-z8-20261203.pmtiles', 565000000),
    MapsFile('world-z10-20261203.pmtiles', 3800000000),
  ],
);

const _n5 = StationState(
  callsign: 'X3N5K5',
  owners: ['X1WATT'],
  webAdmin: 'X1HFG3',
  quotaGb: 168,
  mapsDir: '/srv/maps',
  httpPort: 80,
);

void main() {
  final owner = NostrKeyGenerator.generateKeyPair();
  final ownerCall = NostrKeyGenerator.deriveCallsign(owner.npub);

  Future<(SetupPlan?, ScriptedTerm, FakeHost)> run(
    List<String> answers, {
    FakeHost? host,
    SetupRequest request = const SetupRequest(),
    bool interactive = true,
  }) async {
    final t = ScriptedTerm(answers, interactive: interactive);
    final h = host ?? FakeHost();
    final plan = await SetupWizard(t, h, version: '9.9.9').run(request);
    return (plan, t, h);
  }

  test(
    'first install: callsign, owner, maps, quota, review, install',
    () async {
      final (plan, t, h) = await run([
        'r', // another callsign
        '', // take it
        'Rooftop Lisbon', // its name
        owner.npub,
        '', // maps: yes (room enough)
        '', // quota: the suggested 90%
        '', // install now
      ]);
      expect(plan, isNotNull);
      expect(h.applied, same(plan));
      expect(plan!.newNsec, isNotNull);
      expect(plan.callsign, startsWith('X3'));
      expect(plan.owners!.single.callsign, ownerCall);
      expect(plan.maps, isTrue);
      expect(plan.mapsDir, '/srv/maps');
      // 295 free - 158 for the maps still to come - 10 margin = 127; 90% = 114.
      expect(plan.quotaGb, 114);
      expect(plan.nickname, 'Rooftop Lisbon');
      expect(t.output, contains('Name: Rooftop Lisbon'));
      expect(t.output, contains('BANNER 9.9.9'));
      expect(t.output, contains('[2]  90%'));
      expect(t.output, contains('Your station is running'));
      expect(t.output, isNot(contains(plan.newNsec!)));
    },
  );

  test('first install: claim later, no maps, a typed amount', () async {
    final (plan, t, _) = await run(['', '', '', 'n', '4', '200', '']);
    expect(plan!.owners, isNull);
    // No name typed: none, never a default.
    expect(plan.nickname, isNull);
    expect(t.output, contains('Name: none (the callsign alone)'));
    expect(plan.maps, isFalse);
    expect(plan.quotaGb, 200);
  });

  test('a bad npub and a bad quota are asked again', () async {
    final (plan, t, _) = await run([
      '',
      '', // no name
      'npub1nope',
      owner.npub,
      'n',
      'lots',
      '1',
      '',
    ]);
    expect(t.output, contains('WARN Not an npub: npub1nope'));
    expect(t.output, contains('WARN Pick 1, 2, 3, 4 or 0'));
    expect(plan!.owners!.single.npub, owner.npub);
    // No maps: 295 - 10 = 285; 95% = 270.
    expect(plan.quotaGb, 270);
  });

  test('importing an nsec shows its callsign, never the key', () async {
    final station = NostrKeyGenerator.generateKeyPair();
    final (plan, t, _) = await run(['i', station.nsec, '', '', 'n', '', '']);
    expect(plan!.newNsec, station.nsec);
    expect(plan.callsign, stationCallsignOf(station.nsec));
    expect(t.output, contains('imported'));
    expect(t.output, isNot(contains(station.nsec)));
  });

  test('re-run: Enter keeps everything, identity included', () async {
    final host = FakeHost(before: _n5, maps: _readyMaps());
    final (plan, t, _) = await run(['', ''], host: host);
    expect(plan!.replacesIdentity, isFalse);
    expect(plan.owners, isNull);
    expect(plan.quotaGb, isNull);
    expect(plan.maps, isTrue);
    expect(t.output, contains('This machine already runs a station'));
    expect(t.output, contains('Station: X3N5K5'));
    expect(t.output, contains('X1WATT; web chat: X1HFG3'));
    expect(t.output, contains('World maps: ready: planet 2026-12-03'));
  });

  test('re-run: change owner and quota, keep the station', () async {
    final host = FakeHost(before: _n5, maps: _readyMaps());
    final (plan, t, _) = await run([
      'n', // change something
      '', // keep X3N5K5
      '', // keep its name
      owner.npub,
      '', // keep the maps
      '2', // 90%
      '',
    ], host: host);
    expect(plan!.replacesIdentity, isFalse);
    expect(plan.owners!.single.callsign, ownerCall);
    expect(plan.maps, isTrue);
    // Maps already here: 295 - 10 = 285; 90% = 256.
    expect(plan.quotaGb, 256);
    expect(t.output, contains('Maps kept in /srv/maps.'));
  });

  test(
    're-run: replacing the identity needs the callsign typed back',
    () async {
      final host = FakeHost(before: _n5, maps: _readyMaps());
      final (kept, t1, _) = await run([
        'n',
        'n', // do not keep X3N5K5
        '', // take a new callsign
        'x3wrong', // not the callsign: kept
        '', '', '', '', '',
      ], host: host);
      expect(kept!.replacesIdentity, isFalse);
      expect(t1.output, contains('OK Keeping X3N5K5.'));

      final (replaced, _, _) = await run([
        'n',
        'n',
        '',
        'x3n5k5',
        '',
        '',
        '',
        '',
        '',
      ], host: FakeHost(before: _n5, maps: _readyMaps()));
      expect(replaced!.replacesIdentity, isTrue);
      expect(replaced.callsign, isNot('X3N5K5'));
    },
  );

  test(
    'a different key from --nsec-file on a station needs its callsign',
    () async {
      final other = NostrKeyGenerator.generateKeyPair();
      final dir = Directory.systemTemp.createTempSync('xprs_wizard');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/k.nsec')..writeAsStringSync(other.nsec);
      final call = stationCallsignOf(other.nsec);

      // "Keep everything" still stops at the key, and a wrong answer keeps it.
      final (kept, t, _) = await run(
        ['', 'nope', ''],
        host: FakeHost(before: _n5, maps: _readyMaps()),
        request: SetupRequest(nsecFile: f.path),
      );
      expect(
        t.output,
        contains('WARN The key in ${f.path} is $call, not X3N5K5'),
      );
      expect(kept!.replacesIdentity, isFalse);
      expect(kept.callsign, 'X3N5K5');

      final (replaced, _, _) = await run(
        ['', 'X3N5K5', ''],
        host: FakeHost(before: _n5, maps: _readyMaps()),
        request: SetupRequest(nsecFile: f.path),
      );
      expect(replaced!.nsecFile, f.path);
      expect(replaced.callsign, call);
    },
  );

  test('saying no at the review changes nothing', () async {
    final (plan, t, h) = await run(['', '', '', 'n', '', 'n']);
    expect(plan, isNull);
    expect(h.applied, isNull);
    expect(t.output, contains('Nothing was changed.'));
  });

  test(
    'no terminal: a new station gets defaults, an old one is kept',
    () async {
      final (fresh, t, _) = await run(
        const [],
        interactive: false,
        request: SetupRequest(owners: [owner.npub]),
      );
      expect(t.asked, isEmpty);
      expect(fresh!.newNsec, isNull); // first-run creates it
      expect(fresh.maps, isFalse);
      expect(fresh.quotaGb, 256);
      expect(fresh.owners!.single.callsign, ownerCall);

      final (kept, _, _) = await run(
        const [],
        interactive: false,
        host: FakeHost(before: _n5, maps: _readyMaps()),
      );
      expect(kept!.replacesIdentity, isFalse);
      expect(kept.quotaGb, isNull);
      expect(kept.maps, isTrue);

      expect(
        () => run(
          const [],
          interactive: false,
          host: FakeHost(before: _n5),
          request: const SetupRequest(nsecFile: '/k'),
        ),
        throwsA(isA<FirstRunException>()),
      );
    },
  );

  test('dry run asks nothing and only lists', () async {
    final (plan, t, h) = await run(const [
      'should not be asked',
    ], request: const SetupRequest(dryRun: true, maps: true));
    expect(t.asked, isEmpty);
    expect(h.dry, isTrue);
    expect(plan!.maps, isTrue);
    expect(t.output, contains('== What would happen'));
  });
}
