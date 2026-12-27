/*
 * What a person's wapp keeps between logins (`hal_kv_*`): a character in a
 * game, a setting. One zxdb key-value store for the whole station, one entry
 * per callsign and wapp, written a little after the wapp changed something.
 *
 * Locked with the key of the person (AES-256-GCM), who has to be here for it to
 * be read: which mails somebody has read is theirs, not the station's. What was
 * kept before 2026-12-26 is plain, and is locked the next time it is written.
 *
 * Bounded: an identity costs nothing to make, so what one of them may keep
 * here is small ([most]), and a wapp that keeps more is not kept at all.
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xprs_core/src/profile/key_derivation.dart';
import 'package:xprs_core/src/profile/profile_crypto.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/people/person_kv_lock.dart';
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
  Map<String, Uint8List> load(String call, String wapp, {Uint8List? lock}) {
    var s = _open()?.getString(_key(call, wapp));
    if (s == null) return const {};
    try {
      if (s.startsWith(_locked)) {
        if (lock == null) return const {};
        final b = GcmBox.fromJson((jsonDecode(s.substring(_locked.length)) as Map).cast<String, dynamic>());
        s = utf8.decode(KeyDerivation.decryptSync(b.ct, b.mac, lock, b.iv));
      }
      return {
        for (final e in (jsonDecode(s) as Map<String, dynamic>).entries)
          e.key: base64Decode('${e.value}')
      };
    } catch (_) {
      return const {};
    }
  }

  /// [kv] is all of what [wapp] keeps for [call] now.
  void keep(String call, String wapp, Map<String, Uint8List> kv, {Uint8List? lock}) {
    final store = _open();
    if (store == null) return;
    final k = _key(call, wapp);
    // What is there and does not open with this lock is somebody's real
    // save: a wrong lock (a mistake of a client) reads as nothing kept, and
    // writing then would put an empty character over the real one.
    final had = store.getString(k);
    if (had != null && had.startsWith(_locked) && !_opens(k, had, lock)) {
      if (_told.add('$k closed')) {
        LogService.instance.add('terminal: what $wapp keeps for $call did not open with the lock given; left as it is');
      }
      return;
    }
    if (kv.isEmpty) {
      if (had != null) store.deleteString(k);
      _fits.remove(k);
      return;
    }
    final s = jsonEncode({for (final e in kv.entries) e.key: base64Encode(e.value)});
    if (s.length > most) {
      if (_told.add(wapp)) {
        LogService.instance.add('terminal: $wapp keeps more than $most bytes for one person; not kept');
      }
      return;
    }
    if (lock == null) {
      if (store.getString(k) != s) store.putString(k, s);
      return;
    }
    if (_last[k] == s) return; // locked anew it would never look the same
    _last[k] = s;
    if (_last.length > 200) _last.remove(_last.keys.first);
    final iv = ProfileCrypto.randomBytes(12);
    final e = KeyDerivation.encryptSync(Uint8List.fromList(utf8.encode(s)), lock, iv);
    store.putString(k, '$_locked${jsonEncode(GcmBox(iv: iv, ct: e.ciphertext, mac: e.authTag).toJson())}');
  }

  static const String _locked = 'g1:';

  /// Keys whose stored value this lock opened (the proof costs a decryption).
  final Map<String, String> _fits = {};

  bool _opens(String k, String stored, Uint8List? lock) {
    if (lock == null) return false;
    final mark = base64Encode(lock);
    if (_fits[k] == mark) return true;
    try {
      final b = GcmBox.fromJson(
          (jsonDecode(stored.substring(_locked.length)) as Map).cast<String, dynamic>());
      KeyDerivation.decryptSync(b.ct, b.mac, lock, b.iv);
    } catch (_) {
      return false;
    }
    if (_fits.length > 200) _fits.remove(_fits.keys.first);
    _fits[k] = mark;
    return true;
  }
  final Map<String, String> _last = {};

  /// The lock of the person whose private key is [key].
  /// (The core's personKvLock: the device of the person makes the same one
  /// and sends it in place of the key, station_text.dart.)
  static Uint8List lockOf(BigInt key) => personKvLock(key.toRadixString(16));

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
