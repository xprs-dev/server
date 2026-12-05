/*
 * What the world maps folder holds, read from the folder itself
 * (tool/maps_monthly.sh keeps it):
 *
 *   planet-<build>.pmtiles   the Protomaps planet; planet.pmtiles names it
 *   world-z6/8/10.pmtiles    the world cuts the web chat map reads
 *   <build>.part             a download under way
 *   .<build>.want            "<build> <size>": which build, how big
 *
 * [MapsStatus.read] is pure file reading, so tests build a folder and check
 * it. The service's own state (running, failed, next run) comes from systemd
 * and is added by the caller ([MapsService]).
 */
import 'dart:io';

/// A file in the maps folder: its name and size.
class MapsFile {
  const MapsFile(this.name, this.bytes);
  final String name;
  final int bytes;
}

/// How the map timer's service last ran, from systemd. Null fields: unknown.
class MapsService {
  const MapsService({
    this.installed = false,
    this.running = false,
    this.failed = false,
    this.nextRun,
    this.lastLine,
  });

  final bool installed;
  final bool running;
  final bool failed;

  /// When the timer runs next (local time), if it is scheduled.
  final DateTime? nextRun;

  /// The script's last log line, when the journal could be read.
  final String? lastLine;
}

enum MapsState {
  /// No folder, or nothing in it yet.
  none,

  /// A planet download is under way (or waiting to resume).
  downloading,

  /// The planet is here and the world cuts are made.
  ready,

  /// The planet is here but a world cut is missing (being made, or failed).
  incomplete,
}

class MapsStatus {
  MapsStatus({
    required this.dir,
    this.planet,
    this.cuts = const [],
    this.downloadBuild,
    this.downloadBytes = 0,
    this.downloadTotal,
  });

  /// The planet is about this big; with its cuts and spare room, the disk
  /// needs this much for maps (maps_monthly.sh refuses below size + 8 GB).
  static const int reserveGb = 150;

  /// The zooms maps_monthly.sh cuts the world at.
  static const List<int> zooms = [6, 8, 10];

  final String dir;

  /// The planet in place, if any.
  final MapsFile? planet;

  /// The world cuts in place (world-zN.pmtiles), smallest zoom first.
  final List<MapsFile> cuts;

  /// The build being downloaded (20261203.pmtiles), if a download is open.
  final String? downloadBuild;
  final int downloadBytes;

  /// The planet's listed size, when the script recorded it.
  final int? downloadTotal;

  MapsState get state {
    if (downloadBuild != null) return MapsState.downloading;
    if (planet == null) {
      return cuts.isEmpty ? MapsState.none : MapsState.incomplete;
    }
    return cuts.length == zooms.length ? MapsState.ready : MapsState.incomplete;
  }

  /// The planet's build date, from its name (planet-20261203.pmtiles).
  String? get planetDate => _dateOf(planet?.name);

  /// Bytes the maps still need on the disk before they are complete: the
  /// rest of the planet (and room for the cuts) when it is not here yet.
  int get bytesStillNeeded {
    if (planet != null) return 0;
    final total = downloadTotal ?? reserveGb * _gb;
    final left = total - downloadBytes + 8 * _gb;
    return left < 0 ? 0 : left;
  }

  static const int _gb = 1000000000;

  static String? _dateOf(String? name) {
    if (name == null) return null;
    final m = RegExp(r'(\d{4})(\d{2})(\d{2})').firstMatch(name);
    return m == null ? null : '${m[1]}-${m[2]}-${m[3]}';
  }

  /// Reads [dir]. A folder that does not exist is [MapsState.none].
  static MapsStatus read(String dir) {
    final d = Directory(dir);
    if (!d.existsSync()) return MapsStatus(dir: dir);

    MapsFile? fileOf(String name) {
      final link = Link('$dir/$name');
      final f = File('$dir/$name');
      if (!f.existsSync()) return null;
      final real = link.existsSync() ? link.targetSync().split('/').last : name;
      return MapsFile(real, f.lengthSync());
    }

    String? build;
    var have = 0;
    int? total;
    for (final e in d.listSync()) {
      final name = e.uri.pathSegments.last;
      if (!(name.startsWith('.') && name.endsWith('.want'))) continue;
      build = name.substring(1, name.length - '.want'.length);
      final words = File(
        e.path,
      ).readAsStringSync().trim().split(RegExp(r'\s+'));
      if (words.length > 1) total = int.tryParse(words[1]);
      final part = File('$dir/$build.part');
      have = part.existsSync() ? part.lengthSync() : 0;
    }

    return MapsStatus(
      dir: dir,
      planet: fileOf('planet.pmtiles'),
      cuts: [
        for (final z in zooms)
          if (fileOf('world-z$z.pmtiles') case final f?) f,
      ],
      downloadBuild: build,
      downloadBytes: have,
      downloadTotal: total,
    );
  }

  /// One line for a person: what the maps are doing.
  String summary({MapsService? service}) {
    final s = service ?? const MapsService();
    switch (state) {
      case MapsState.none:
        if (s.running) return 'starting the first download';
        if (s.failed) return 'the last run failed${_last(s)}';
        if (s.installed) {
          return 'not downloaded yet${_next(s, 'starts')}';
        }
        return 'not installed';
      case MapsState.downloading:
        final got =
            '${gb(downloadBytes)}${downloadTotal == null ? '' : ' of ${gb(downloadTotal!)}'}';
        final pct = downloadTotal == null || downloadTotal == 0
            ? ''
            : ' (${(downloadBytes * 100 / downloadTotal!).floor()}%)';
        if (s.running) return 'downloading the planet: $got$pct';
        if (s.failed) {
          return 'download paused at $got$pct: the last run failed${_last(s)}';
        }
        return 'download paused at $got$pct${_next(s, 'resumes')}';
      case MapsState.ready:
        return 'ready: planet ${planetDate ?? ''}, world zoom '
            '${zooms.join('/')}${_next(s, 'next update')}';
      case MapsState.incomplete:
        if (s.running) return 'making the world maps from the planet';
        return 'planet ${planetDate ?? ''} here, world maps '
            '${cuts.length} of ${zooms.length}${_last(s)}';
    }
  }

  static String _next(MapsService s, String what) {
    final n = s.nextRun;
    if (n == null) return '';
    final d = '${n.year}-${_two(n.month)}-${_two(n.day)}';
    return '; $what $d';
  }

  static String _last(MapsService s) =>
      s.lastLine == null || s.lastLine!.isEmpty ? '' : ' (${s.lastLine})';

  static String _two(int n) => n.toString().padLeft(2, '0');

  /// Bytes as a person reads them: 140 GB, 565 MB.
  static String gb(int bytes) {
    if (bytes >= _gb) {
      return '${(bytes / _gb).toStringAsFixed(bytes >= 10 * _gb ? 0 : 1)} GB';
    }
    return '${(bytes / 1000000).round()} MB';
  }
}
