import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_server/maps/maps_files.dart';
import 'package:xprs_server/maps/maps_status.dart';
import 'package:xprs_server/setup/disk.dart';

const _gb = 1000000000;

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('xprs_maps'));
  tearDown(() => dir.deleteSync(recursive: true));

  void file(String name, int bytes) {
    final f = File('${dir.path}/$name').openSync(mode: FileMode.write);
    f.truncateSync(bytes);
    f.closeSync();
  }

  test('the helper files inside the program are the ones in tool/ '
      '(dart run tool/embed_maps.dart)', () {
    for (final name in mapsFileNames) {
      expect(
        mapsFile(name),
        File('tool/$name').readAsStringSync(),
        reason: name,
      );
    }
    expect(mapsFileNames, hasLength(4));
  });

  test('no folder, an empty one: none', () {
    expect(MapsStatus.read('${dir.path}/nope').state, MapsState.none);
    final m = MapsStatus.read(dir.path);
    expect(m.state, MapsState.none);
    expect(m.summary(), 'not installed');
    expect(
      m.summary(service: const MapsService(installed: true, running: true)),
      'starting the first download',
    );
    expect(m.bytesStillNeeded, (MapsStatus.reserveGb + 8) * _gb);
  });

  test('a download under way, with its size recorded', () {
    file('20261203.pmtiles.part', 84 * _gb ~/ 1000); // sparse stand-in
    File(
      '${dir.path}/.20261203.pmtiles.want',
    ).writeAsStringSync('20261203.pmtiles ${140 * _gb ~/ 1000}\n');
    final m = MapsStatus.read(dir.path);
    expect(m.state, MapsState.downloading);
    expect(m.downloadBuild, '20261203.pmtiles');
    expect(m.downloadTotal, 140 * _gb ~/ 1000);
    expect(
      m.summary(service: const MapsService(installed: true, running: true)),
      'downloading the planet: 84 MB of 140 MB (60%)',
    );
    expect(
      m.summary(
        service: const MapsService(
          installed: true,
          failed: true,
          lastLine: 'no room',
        ),
      ),
      contains('the last run failed (no room)'),
    );
  });

  test('an old .want with only the build still reads', () {
    file('20261203.pmtiles.part', 1000);
    File(
      '${dir.path}/.20261203.pmtiles.want',
    ).writeAsStringSync('20261203.pmtiles\n');
    final m = MapsStatus.read(dir.path);
    expect(m.state, MapsState.downloading);
    expect(m.downloadTotal, isNull);
    expect(m.summary(), 'download paused at 0 MB');
  });

  test('planet and cuts behind their links: ready, with the build date', () {
    file('planet-20261203.pmtiles', 2000);
    Link('${dir.path}/planet.pmtiles').createSync('planet-20261203.pmtiles');
    for (final z in MapsStatus.zooms) {
      file('world-z$z-20261203.pmtiles', 100);
      Link(
        '${dir.path}/world-z$z.pmtiles',
      ).createSync('world-z$z-20261203.pmtiles');
    }
    final m = MapsStatus.read(dir.path);
    expect(m.state, MapsState.ready);
    expect(m.planet!.name, 'planet-20261203.pmtiles');
    expect(m.planetDate, '2026-12-03');
    expect(m.cuts.map((c) => c.name), [
      'world-z6-20261203.pmtiles',
      'world-z8-20261203.pmtiles',
      'world-z10-20261203.pmtiles',
    ]);
    expect(m.bytesStillNeeded, 0);
    expect(
      m.summary(
        service: MapsService(installed: true, nextRun: DateTime(2027, 1, 1)),
      ),
      'ready: planet 2026-12-03, world zoom 6/8/10; next update 2027-01-01',
    );
  });

  test('planet without all cuts: incomplete', () {
    file('planet-20261203.pmtiles', 2000);
    Link('${dir.path}/planet.pmtiles').createSync('planet-20261203.pmtiles');
    file('world-z6.pmtiles', 10);
    final m = MapsStatus.read(dir.path);
    expect(m.state, MapsState.incomplete);
    expect(m.summary(), 'planet 2026-12-03 here, world maps 1 of 3');
  });

  group('quota', () {
    // n5 on 2026-12-05: 468 GB disk, 295 GB free, maps already here.
    final n5 = QuotaPlan(
      disk: const DiskSpace(total: 468 * _gb, free: 295 * _gb),
      archiveBytes: _gb ~/ 2,
    );

    test('the room is free space plus the archive, less maps and margin', () {
      expect(n5.roomGb, 285);
      expect(n5.gbFor(95), 270);
      expect(n5.defaultGb, 256);
      expect(n5.gbFor(75), 213);
    });

    test('maps still to download come off first', () {
      final fresh = QuotaPlan(
        disk: const DiskSpace(total: 500 * _gb, free: 480 * _gb),
        mapsBytes: 158 * _gb,
      );
      expect(fresh.mapsGb, 158);
      expect(fresh.roomGb, 312);
      expect(fresh.defaultGb, 280);
    });

    test('a full disk has no room, never a negative one', () {
      final full = QuotaPlan(
        disk: const DiskSpace(total: 32 * _gb, free: 5 * _gb),
        mapsBytes: 150 * _gb,
      );
      expect(full.roomGb, 0);
      expect(full.defaultGb, 0);
    });

    test('menu answers', () {
      expect(n5.parse(''), 256);
      expect(n5.parse('1'), 270);
      expect(n5.parse('2'), 256);
      expect(n5.parse('3'), 213);
      expect(n5.parse('0'), 0);
      expect(n5.parse('off'), 0);
      expect(n5.parse('85%'), 242);
      expect(n5.parse('200GB'), 200);
      expect(n5.parse('200 gb'), 200);
      expect(n5.parse('4'), isNull);
      expect(n5.parse('lots'), isNull);
      expect(n5.parse('150%'), isNull);
    });
  });
}
