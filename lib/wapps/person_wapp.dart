/*
 * PersonWapp -- a wapp of the app, run on the server for one person who
 * is logged in on the terminal (app/docs/plan-ssh.md). The same module as on
 * a phone; what it asks the host is answered for that person (XprsPerson),
 * never for the station:
 *
 *   it reads what they may read, says things as them, with their key;
 *   its database and settings are in memory and go when they leave: opened
 *   private words never touch the disk of a server;
 *   it gets no web, no files, no radio and no key.
 *
 * A host call it is not given answers "not possible" (-1), as the app does
 * for a permission it does not have.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:wasm_run/wasm_run.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/i18n/i18n_context.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/people/xprs_persons.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_index.dart' show xprsIsOpenGroupName;
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_names.dart';
import 'package:xprs_core/src/services/xprs/xprs_open_group_mods.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart' show xprsAddressKind;
import 'package:xprs_core/src/services/xprs/xprs_wapp_answers.dart';
import 'package:xprs_core/src/storage/store_db.dart';
import 'package:xprs_core/src/services/wapps/geoui/geoui_ast.dart';
import 'package:xprs_core/src/services/wapps/geoui/geoui_parser.dart';
import 'package:xprs_core/src/services/wapps/text/text_wapp.dart';

import 'embedded_wapps.dart';
import 'wasm_host.dart';

/// A packaged wapp, unpacked and compiled once for everybody who uses it.
class _Package {
  _Package(this.module, this.screens, this.commands, this.words, this.title);
  final WasmModule module;
  final List<GeoUiBlock> screens, commands;
  final I18nContext words;
  final String title;

  static Future<_Package> read(Archive zip) async {
    final screens = <GeoUiBlock>[], commands = <GeoUiBlock>[];
    void collect(GeoUiBlock b) {
      if (b.keyword == 'screen') screens.add(b);
      if (b.keyword == 'command') commands.add(b);
      if (b.keyword == 'app') b.children.forEach(collect);
    }

    for (final f in zip.files) {
      if (f.name.startsWith('screens/') && f.name.endsWith('.json')) {
        GeoUiParser(utf8.decode(_file(zip, f.name)!)).parse().blocks.forEach(collect);
      }
    }
    return _Package(
        await WasmHost.compile(_file(zip, 'app.wasm')!),
        screens,
        commands,
        I18nContext(locale: 'en', primary: const {}, fallback: {
          for (final e in (_json(zip, 'lang/en.json') ?? const {}).entries)
            if (e.value is String) e.key: e.value as String
        }),
        '${_json(zip, 'manifest.json')?['title'] ?? ''}');
  }

  static Uint8List? _file(Archive zip, String n) {
    final f = zip.findFile(n);
    return f == null ? null : Uint8List.fromList(f.content as List<int>);
  }

  static Map<String, dynamic>? _json(Archive zip, String n) {
    final b = _file(zip, n);
    return b == null ? null : jsonDecode(utf8.decode(b)) as Map<String, dynamic>;
  }
}

/// The wapps this server offers in its terminal: the packages in [folder]
/// (the same `.wapp` files the app installs), and those built into the
/// program. Read at each login, so a package put there or taken away is a
/// wapp more or less, without a restart; one in the folder replaces the built
/// in one of the same name.
class ServerWapps {
  ServerWapps._();
  static final ServerWapps instance = ServerWapps._();

  Directory? folder;

  // name -> what it was read from, its line in `ls`, and the wapp, compiled
  // the first time somebody goes in.
  final Map<String, ({String stamp, String info, Archive zip})> _known = {};
  final Map<String, (String, Future<_Package>)> _built = {};

  /// A wapp is named by its file: `chat.wapp`, `chat-0.10.88.wapp`.
  static final RegExp _file = RegExp(r'^([a-z0-9][a-z0-9_]*)(-[0-9.]+)?\.wapp$');

  List<TextWappOffer> offers(XprsPerson who) {
    final now = <String, (String, Uint8List Function())>{
      for (final n in embeddedWapps) n: ('built in', () => embeddedWapp(n)!),
    };
    final d = folder;
    if (d != null && d.existsSync()) {
      for (final f in d.listSync().whereType<File>().toList()
        ..sort((a, b) => a.path.compareTo(b.path))) {
        final name = _file.firstMatch(f.uri.pathSegments.last)?[1];
        if (name == null) continue;
        final st = f.statSync();
        now[name] = ('${f.path} ${st.size} ${st.modified}', f.readAsBytesSync);
      }
    }
    _known.removeWhere((n, k) => now[n]?.$1 != k.stamp);
    _built.removeWhere((n, b) => now[n]?.$1 != b.$1);
    for (final e in now.entries) {
      if (_known.containsKey(e.key)) continue;
      try {
        final zip = ZipDecoder().decodeBytes(e.value.$2());
        final m = _Package._json(zip, 'manifest.json')!;
        if (_Package._file(zip, 'app.wasm') == null) continue;
        _known[e.key] = (stamp: e.value.$1, info: '${m['description'] ?? m['title'] ?? ''}', zip: zip);
      } catch (err) {
        LogService.instance.add('terminal: ${e.key} is no wapp: $err');
      }
    }
    return [
      for (final n in _known.keys.toList()..sort())
        TextWappOffer(n, _known[n]!.info, () => PersonWapp.open(n, who)),
    ];
  }

  Future<_Package> _package(String name) {
    final k = _known[name];
    if (k == null) throw StateError('$name is not here any more');
    return (_built[name] ??= (k.stamp, _Package.read(k.zip))).$2;
  }
}

class PersonWapp extends WasmHost implements TextWapp {
  PersonWapp._(this.name, this.who, this._pkg) : _id = 'person-${_next++}';

  static int _next = 1;

  /// How many are open at once on this server: each has the memory of its
  /// module and its rooms.
  static const int maxOpen = 40;
  static int open_ = 0;

  @override
  final String name;
  final XprsPerson who;
  final _Package _pkg;
  final String _id;

  static Future<PersonWapp> open(String name, XprsPerson who) async {
    if (open_ >= maxOpen) {
      throw StateError('too many people are using $name here now, try again in a while');
    }
    open_++;
    try {
      final w = PersonWapp._(name, who, await ServerWapps.instance._package(name));
      await w.loadModule(w._pkg.module);
      // The core's own news (a group changed, a name was found): nobody's
      // words. What people say comes from XprsPerson.
      WappEventBroker.instance.registerEngine(w._id, onEvent: w._coreNews);
      who.onEvent = (topic, row) {
        if (w.disposed) return;
        w._event(topic, jsonEncode(row));
        w.wake();
      };
      w.run('module_init');
      w.send(const {'type': 'ready'});
      await who.readMail(while_: () => !w.disposed);
      return w;
    } catch (_) {
      open_--;
      rethrow;
    }
  }

  @override
  void close() {
    if (disposed) return;
    who.onEvent = null;
    run('module_destroy');
    dispose();
    open_--;
    WappEventBroker.instance.unregisterEngine(_id);
    for (final db in _dbs.values.toSet()) {
      db.dispose();
    }
    _dbs.clear();
    kv.clear();
    events.clear();
  }

  @override
  String get label => 'terminal $name';
  @override
  String get title => _pkg.title;
  @override
  List<GeoUiBlock> get screens => _pkg.screens;
  @override
  List<GeoUiBlock> get commands => _pkg.commands;
  @override
  String words(String label) => _pkg.words.resolve(label);

  // ---- its screen ----

  /// What it says before a screen is there (its rooms, drawn at start).
  final List<Map<String, dynamic>> _early = [];
  void Function(Map<String, dynamic>)? _screen;

  @override
  void Function(Map<String, dynamic> msg)? get onMessage => _screen;

  @override
  set onMessage(void Function(Map<String, dynamic> msg)? f) {
    _screen = f;
    if (f == null) return;
    final e = List.of(_early);
    _early.clear();
    e.forEach(f);
  }

  void _out(String json) {
    final Object? m;
    try {
      m = jsonDecode(json);
    } catch (_) {
      return;
    }
    if (m is! Map<String, dynamic>) return;
    final s = _screen;
    if (s != null) return s(m);
    if (_early.length < 500) _early.add(m);
  }

  /// A command, taken before this returns: the module reads one message per
  /// call, and events may be waiting before it.
  @override
  void send(Map<String, Object?> msg) {
    if (disposed) return;
    inbox.add(jsonEncode(msg));
    for (var i = 0; i < 16 && inbox.isNotEmpty; i++) {
      run('module_handle_event');
    }
  }

  void _event(String topic, String data) {
    if (events.length >= 1024) events.removeFirst();
    events.add((topic, data));
  }

  void _coreNews() {
    while (true) {
      final ev = WappEventBroker.instance.recv(_id);
      if (ev == null) break;
      _event(ev.topic, ev.data);
    }
    wake();
  }

  // ---- its databases, in memory ----

  final Map<String, ZxSqlDb> _byName = {};
  final Map<int, ZxSqlDb> _dbs = {};
  int _nextDb = 1;

  @override
  ZxSqlDb? dbOf(int h, String sql) => _dbs[h];

  // ---- its host calls ----

  static const _news = {'core.groups', 'core.names', 'core.moderation'};

  String _group(int p, int n) =>
      readStr(p, n).trim().replaceFirst('#', '').toUpperCase();

  int _json(Object? v, int out, int cap) {
    if (cap <= 0) return 0;
    final b = utf8.encode(jsonEncode(v));
    return b.length > cap ? -b.length : writeBytes(out, cap, b);
  }

  @override
  List<WasmImport> imports() {
    const i32 = ValueTy.i32, i64 = ValueTy.i64;
    WasmImport f(String n, int params, Function body) => WasmImport(
        'hal', n, WasmFunction(body, params: List.filled(params, i32), results: const [i32]));
    // Not in a terminal: a group is founded, run and joined on a phone, whose
    // owner keeps its record.
    WasmImport no(String n, int params) => f(
        n,
        params,
        switch (params) {
          2 => (int a, int b) => -1,
          3 => (int a, int b, int c) => -1,
          4 => (int a, int b, int c, int d) => -1,
          5 => (int a, int b, int c, int d, int e) => -1,
          6 => (int a, int b, int c, int d, int e, int g) => -1,
          _ => (int a, int b, int c, int d, int e, int g, int h) => -1,
        });
    return [
      WasmImport('hal', 'msg_send', WasmFunction.voidReturn(
          (int p, int n) => _out(readStr(p, n)), params: const [i32, i32])),
      f('msg_available', 0, () => inbox.isEmpty ? 0 : utf8.encode(inbox.first).length),
      f('kv_delete', 2, (int p, int n) => kv.remove(readStr(p, n)) == null ? -1 : 0),
      f('event_subscribe', 2, (int p, int n) {
        final t = readStr(p, n);
        return _news.contains(t) ? WappEventBroker.instance.subscribe(_id, t) : 0;
      }),
      f('event_unsubscribe', 2,
          (int p, int n) => WappEventBroker.instance.unsubscribe(_id, readStr(p, n))),
      f('db_open', 2, (int p, int n) {
        if (_byName.length >= 64) return -1;
        final db = _byName[readStr(p, n)] ??= openMemoryStoreDb();
        final h = _nextDb++;
        _dbs[h] = db;
        return h;
      }),
      // Its tables stay while the person does: a room opened again is there.
      WasmImport('hal', 'db_close', WasmFunction.voidReturn(
          (int h) {
            _dbs.remove(h);
          },
          params: const [i32])),
      WasmImport('hal', 'time_epoch', WasmFunction(
          () => DateTime.now().millisecondsSinceEpoch ~/ 1000,
          params: const [], results: const [i64])),
      f('time_utc_offset', 0, () => DateTime.now().timeZoneOffset.inMinutes),
      f('ui_attached', 0, () => 1),
      f('i18n_get', 4, (int k, int kn, int o, int cap) {
        final key = readStr(k, kn).replaceFirst('@', '');
        final v = words('@$key');
        return v == key ? 0 : writeStr(o, cap, v);
      }),
      f('identity', 2, (int p, int n) => writeStr(p, n, who.call)),
      f('xprs_kind', 4, (int p, int n, int o, int cap) {
        final k = utf8.encode(xprsAddressKind(readStr(p, n)));
        return k.length > cap ? -k.length : writeBytes(o, cap, k);
      }),
      f('xprs_post', 4, (int p, int n, int o, int cap) {
        final Object? j;
        try {
          j = jsonDecode(readStr(p, n));
        } catch (_) {
          return 0;
        }
        if (j is! Map<String, dynamic>) return 0;
        final r = who.post(j);
        if (r.ok && cap > 0) {
          final w = writeStr(o, cap - 1, r.id);
          mem[o + w] = 0;
        }
        return r.code;
      }),
      f('xprs_history', 4,
          (int p, int n, int o, int cap) => _json(who.history(readStr(p, n)), o, cap)),
      f('xprs_groups', 2, (int o, int cap) {
        final b = xprsWappFit(who.groups(), cap);
        return b == null ? 0 : writeBytes(o, cap, b);
      }),
      f('xprs_group_roster', 4,
          (int p, int n, int o, int cap) => _json(who.roster(_group(p, n)), o, cap)),
      f('xprs_group_moderation', 4, (int p, int n, int o, int cap) {
        final g = _group(p, n);
        return _json(
            g == '*' || xprsIsOpenGroupName(g) || who.mayReadGroup(g)
                ? xprsWappModeration(g)
                : const [],
            o,
            cap);
      }),
      f('xprs_group_role_at', 5, (int p, int n, int cp, int cn, int ts) {
        final g = _group(p, n), c = readStr(cp, cn).trim().toUpperCase();
        if (g.isEmpty || g == '*' || c.isEmpty) return 0;
        if (xprsIsOpenGroupName(g)) {
          return XprsOpenGroupMods.instance.isMod(g, c) ? 3 : 0;
        }
        return switch (XprsGroups.instance.roleAt(g, c, ts * 1000)) {
          XprsRole.invited => 1,
          XprsRole.member => 2,
          XprsRole.mod => 3,
          XprsRole.admin => 4,
          _ => 0,
        };
      }),
      f('xprs_names', 4, (int p, int n, int o, int cap) {
        Map q = const {};
        try {
          q = jsonDecode(readStr(p, n)) as Map;
        } catch (_) {}
        return _json(
            XprsNames.find(
                query: '${q['q'] ?? ''}',
                kind: '${q['kind'] ?? ''}',
                limit: q['limit'] is int ? q['limit'] as int : 60,
                self: who.call,
                ask: q['ask'] == true),
            o,
            cap);
      }),
      // Who the station hears, as it tells any visitor.
      f('xprs_stations', 2, (int o, int cap) {
        final b = utf8.encode(XprsMonitor.instance.stationsJson(forOwner: false));
        return b.length > cap ? -b.length : writeBytes(o, cap, b);
      }),
      f('xprs_station', 4, (int p, int n, int o, int cap) {
        final row = XprsMonitor.instance.stationJson(readStr(p, n), forOwner: false);
        return row == null ? 0 : _json(row, o, cap);
      }),
      // Following is what a device keeps for its owner; receipts are sent by
      // the device that keeps the mail.
      f('xprs_follow', 3, (int a, int b, int c) => 0),
      f('xprs_read', 2, (int a, int b) => 0),
      no('xprs_send', 4),
      no('xprs_unlock', 4),
      f('xprs_group_moderate', 7, (int a, int b, int c, int d, int e, int g, int h) => -2),
      no('xprs_group_accept', 2),
      no('xprs_group_appoint', 5),
      no('xprs_group_closed', 3),
      no('xprs_group_create', 4),
      no('xprs_group_folder', 6),
      no('xprs_group_handover', 4),
      no('xprs_group_invite', 4),
      no('xprs_group_leave', 2),
      no('xprs_group_picture', 4),
      no('xprs_group_private', 3),
      no('xprs_group_rank', 4),
      no('xprs_group_remove', 4),
      no('xprs_group_rename', 4),
    ];
  }
}
