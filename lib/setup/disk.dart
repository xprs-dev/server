/*
 * The disk a station lives on, and how much of it the archive may take.
 *
 * [QuotaPlan] is pure arithmetic, so the menu the installer shows is tested
 * without a disk: of the space the archive could ever have (what is free,
 * plus what the archive already holds, minus what the maps still need, minus
 * a margin the system keeps), the person picks a share.
 */
import 'dart:io';

const int _gb = 1000000000;

/// A filesystem's size and free space, in bytes.
class DiskSpace {
  const DiskSpace({required this.total, required this.free});
  final int total;
  final int free;
}

/// The filesystem holding [path] (or its nearest existing parent), from
/// `df -Pk`, which every Linux and macOS has. Null when it cannot be read.
DiskSpace? diskSpaceOf(String path) {
  var p = path;
  while (!FileSystemEntity.isDirectorySync(p) && p != '/' && p.isNotEmpty) {
    p = File(p).parent.path;
  }
  try {
    final r = Process.runSync('df', ['-Pk', p.isEmpty ? '/' : p]);
    if (r.exitCode != 0) return null;
    final lines = (r.stdout as String).trim().split('\n');
    final f = lines.last.trim().split(RegExp(r'\s+'));
    final total = int.tryParse(f[1]), free = int.tryParse(f[3]);
    if (total == null || free == null) return null;
    return DiskSpace(total: total * 1024, free: free * 1024);
  } on ProcessException {
    return null;
  }
}

/// Bytes under [path] (`du -sk`); 0 when it does not exist or cannot be read.
int bytesUnder(String path) {
  if (!FileSystemEntity.isDirectorySync(path)) return 0;
  try {
    final r = Process.runSync('du', ['-sk', path]);
    if (r.exitCode != 0 && (r.stdout as String).isEmpty) return 0;
    final kb = int.tryParse((r.stdout as String).split(RegExp(r'\s+')).first);
    return (kb ?? 0) * 1024;
  } on ProcessException {
    return 0;
  }
}

/// The archive quota choices for a disk.
class QuotaPlan {
  QuotaPlan({
    required this.disk,
    this.archiveBytes = 0,
    this.mapsBytes = 0,
    this.marginGb = 10,
  });

  final DiskSpace disk;

  /// What the archive already holds (it counts as used, but is its own).
  final int archiveBytes;

  /// What the maps still need on this disk (0 when they are here or off).
  final int mapsBytes;

  /// Always left free for the system, its logs and updates.
  final int marginGb;

  /// The shares offered, largest first; [defaultPercent] is the one Enter takes.
  static const List<int> percents = [95, 90, 75];
  static const int defaultPercent = 90;

  int get totalGb => disk.total ~/ _gb;
  int get freeGb => disk.free ~/ _gb;
  int get mapsGb => (mapsBytes + _gb - 1) ~/ _gb;

  /// The most the archive could ever have, in whole GB.
  int get roomGb {
    final room = disk.free + archiveBytes - mapsBytes - marginGb * _gb;
    return room <= 0 ? 0 : room ~/ _gb;
  }

  /// [percent] of [roomGb], in whole GB.
  int gbFor(int percent) => roomGb * percent ~/ 100;

  int get defaultGb => gbFor(defaultPercent);

  /// An answer to the menu: '' (the default), 1-3 (a share), 4 then [custom]
  /// (GB, asked separately), 0 (off), or a number with GB ("200", "200gb").
  /// Null: not an answer the menu knows.
  int? parse(String answer) {
    final a = answer.trim().toLowerCase().replaceAll(' ', '');
    if (a.isEmpty) return defaultGb;
    if (a == '0' || a == 'off') return 0;
    final pick = int.tryParse(a);
    if (pick != null && pick >= 1 && pick <= percents.length) {
      return gbFor(percents[pick - 1]);
    }
    final pct = RegExp(r'^(\d{1,3})%$').firstMatch(a);
    if (pct != null) {
      final p = int.parse(pct[1]!);
      return p <= 100 ? gbFor(p) : null;
    }
    final g = RegExp(r'^(\d+)(g|gb)$').firstMatch(a);
    if (g != null) return int.parse(g[1]!);
    return null;
  }
}
