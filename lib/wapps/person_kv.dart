/*
 * What a person's wapp keeps between logins (`hal_kv_*`): a character in a
 * game, a setting. One zxdb key-value store for the whole station, one entry
 * per callsign and wapp, written a little after the wapp changed something.
 *
 * Bounded: an identity costs nothing to make, so what one of them may keep
 * here is small ([most]), and a wapp that keeps more is not kept at all.
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xprs_core/src/services/log_service.dart';
// The synchronous database API; zx.dart exports only the isolate-backed one.
// ignore: implementation_imports
import 'package:zx/src/db/zxdb.dart';

class PersonKv {
  PersonKv._();
  static final PersonKv instance = PersonKv._();

  /// Where the store is; null (a test, a station without a terminal) keeps
  /// nothing.
  String? path;

  /// The most one person's wapp keeps, as written (base64 in JSON).
  static const int most = 24 * 1024;

  ZxDatabase? _db;
  ZxKvStore? _kv;
  final Set<String> _told = {};

  ZxKvStore? _open() {
    final p = path;
    if (p == null) return null;
    if (_kv != null) return _kv;
    try {
      Directory(File(p).parent.path).createSync(recursive: true);
      final db = _db = ZxDatabase.open(p, create: true, groupCommit: const Duration(seconds: 2));
      return _kv = db.kvStores.contains('kv') ? db.kv('kv') : db.createKvStore('kv');
    } catch (e) {
      LogService.instance.add('terminal: the wapps cannot keep anything: $e');
      path = null;
      return null;
    }
  }

  static String _key(String call, String wapp) => '$call/$wapp';

  /// What [wapp] kept for [call].
  Map<String, Uint8List> load(String call, String wapp) {
    final s = _open()?.getString(_key(call, wapp));
    if (s == null) return const {};
    try {
      return {
        for (final e in (jsonDecode(s) as Map<String, dynamic>).entries)
          e.key: base64Decode('${e.value}')
      };
    } catch (_) {
      return const {};
    }
  }

  /// [kv] is all of what [wapp] keeps for [call] now.
  void keep(String call, String wapp, Map<String, Uint8List> kv) {
    final store = _open();
    if (store == null) return;
    final k = _key(call, wapp);
    if (kv.isEmpty) {
      if (store.getString(k) != null) store.deleteString(k);
      return;
    }
    final s = jsonEncode({for (final e in kv.entries) e.key: base64Encode(e.value)});
    if (s.length > most) {
      if (_told.add(wapp)) {
        LogService.instance.add('terminal: $wapp keeps more than $most bytes for one person; not kept');
      }
      return;
    }
    if (store.getString(k) != s) store.putString(k, s);
  }

  // ---- what every visitor of a wapp shares (keys that begin with `all/`) ----

  /// The most one shared value holds, and the longest key.
  static const int mostShared = 16 * 1024, longestKey = 96;

  static String _all(String wapp, String key) => '*/$wapp/$key';

  /// What all visitors of a wapp share under keys that begin with [prefix], of
  /// every wapp: (wapp, key, value).
  List<(String, String, Uint8List)> sharedUnder(String prefix) {
    final out = <(String, String, Uint8List)>[];
    for (final e in _open()?.scan() ?? const <ZxKvEntry>[]) {
      final k = e.keyString;
      if (!k.startsWith('*/')) continue;
      final cut = k.indexOf('/', 2);
      if (cut < 0 || !k.startsWith(prefix, cut + 1)) continue;
      try {
        out.add((k.substring(2, cut), k.substring(cut + 1), base64Decode(e.valueString)));
      } catch (_) {}
    }
    return out;
  }

  /// The value all visitors of [wapp] share under [key].
  Uint8List? shared(String wapp, String key) {
    if (key.length > longestKey) return null;
    final s = _open()?.getString(_all(wapp, key));
    if (s == null) return null;
    try {
      return base64Decode(s);
    } catch (_) {
      return null;
    }
  }

  /// [value] is what all visitors of [wapp] share under [key] now; empty
  /// forgets it.
  void keepShared(String wapp, String key, Uint8List value) {
    final store = _open();
    if (store == null || key.length > longestKey) return;
    final k = _all(wapp, key);
    if (value.isEmpty) {
      if (store.getString(k) != null) store.deleteString(k);
      return;
    }
    if (value.length > mostShared) {
      if (_told.add('$wapp all')) {
        LogService.instance.add('terminal: $wapp shares more than $mostShared bytes under one key; not kept');
      }
      return;
    }
    store.putString(k, base64Encode(value));
  }

  /// Deletes what is shared under [key]. True for the one who found it there:
  /// of two who take the same thing at once, one gets it.
  bool dropShared(String wapp, String key) {
    final store = _open(), k = _all(wapp, key);
    if (store == null || store.getString(k) == null) return false;
    store.deleteString(k);
    return true;
  }

  void close() {
    _db?.flush();
    _db?.close();
    _db = null;
    _kv = null;
  }
}
