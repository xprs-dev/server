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
import 'package:wapp_host/wapp_host.dart';
import 'package:xprs_core/src/services/collections/torrent_window_io.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/people/xprs_persons.dart';
import 'package:xprs_core/src/services/station/station_guest.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_rank_rows.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_index.dart' show xprsIsOpenGroupName;
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_names.dart';
import 'package:xprs_core/src/services/xprs/xprs_open_group_mods.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart' show xprsAddressKind;
import 'package:xprs_core/src/services/xprs/xprs_wapp_answers.dart';
import 'package:xprs_core/src/services/wapps/geoui/geoui_ast.dart';
import 'package:xprs_core/src/services/terminal/terminal_stats.dart';
import 'package:xprs_core/src/services/wapps/text/text_wapp.dart';

import 'embedded_wapps.dart';
import 'person_kv.dart';

/// The wapps this server offers in its terminal: the packages in [folder], the
/// same `.wapp` files the app installs, and no others. A package put there is
/// loaded, one taken away or named `.wapp.off` is not, without a restart. The
/// program brings a few along and puts them there ([supply]); from then on they
/// are files like any other.
class ServerWapps implements TextWappShelf {
  ServerWapps._();
  static final ServerWapps instance = ServerWapps._();

  Directory? folder;

  // name -> what it was read from, its line in `ls`, and the wapp, unpacked
  // the first time somebody goes in.
  final Map<String, ({String stamp, String info, Archive zip})> _known = {};
  final Map<String, (String, WappPackage)> _built = {};

  /// A wapp is named by its file: `chat.wapp`, `chat-0.10.88.wapp`.
  static final RegExp _file = RegExp(r'^([a-z0-9][a-z0-9_]*)(-[0-9.]+)?\.wapp$');

  /// The packages in [folder] by name, loaded or [off].
  Map<String, File> _files({bool off = false}) {
    final d = folder, end = off ? '.off' : '';
    final out = <String, File>{};
    if (d == null || !d.existsSync()) return out;
    for (final f in d.listSync().whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path))) {
      final file = f.uri.pathSegments.last;
      if (!file.endsWith('.wapp$end')) continue;
      final name = _file.firstMatch(file.substring(0, file.length - end.length))?[1];
      if (name != null) out[name] = f;
    }
    return out;
  }

  /// Puts the wapps the program brings into [folder]: each once, and again
  /// when the program brings a newer one than the file is. One that was
  /// deleted stays deleted, one that is off stays off.
  void supply() {
    final d = folder;
    if (d == null) return;
    d.createSync(recursive: true);
    final note = File('${d.path}/supplied.json');
    var had = <String, dynamic>{};
    try {
      had = jsonDecode(note.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {}
    final on = _files(), off = _files(off: true);
    final brings = {for (final n in embeddedWapps) n: WappPackage.versionOf(embeddedWapp(n)!)};
    for (final MapEntry(key: n, value: v) in brings.entries) {
      if (had[n] == v) continue;
      final f = on[n] ?? off[n];
      if (f == null && had.containsKey(n)) continue;
      if (f != null && !WappPackage.newer(v, WappPackage.versionOf(f.readAsBytesSync()))) continue;
      _put(f ?? File('${d.path}/$n.wapp'), embeddedWapp(n)!);
      LogService.instance.add('terminal: wapp $n $v');
    }
    if (jsonEncode(had) != jsonEncode(brings)) _put(note, utf8.encode(jsonEncode(brings)));
  }

  static void _put(File f, List<int> bytes) {
    final t = File('${f.path}.new')..writeAsBytesSync(bytes, flush: true);
    t.renameSync(f.path);
  }

  @override
  List<({String name, bool on, String info})> get all {
    final on = _files(), off = _files(off: true)..removeWhere((n, _) => on.containsKey(n));
    return [
      for (final MapEntry(key: n, value: f) in {...on, ...off}.entries)
        (name: n, on: on.containsKey(n), info: _title(f)),
    ]..sort((a, b) => a.name.compareTo(b.name));
  }

  static String _title(File f) {
    try {
      final m = WappPackage.jsonIn(ZipDecoder().decodeBytes(f.readAsBytesSync()), 'manifest.json')!;
      return '${m['title'] ?? ''} ${m['version'] ?? ''}'.trim();
    } catch (_) {
      return 'not readable';
    }
  }

  @override
  String? turn(String name, bool on) {
    final f = _files(off: on)[name];
    if (f == null) {
      return _files(off: !on).containsKey(name) ? null : 'there is no wapp $name here';
    }
    try {
      f.renameSync(on ? f.path.substring(0, f.path.length - '.off'.length) : '${f.path}.off');
      return null;
    } on FileSystemException catch (e) {
      return e.osError?.message ?? 'the file cannot be renamed';
    }
  }

  /// Loads the package in [file]: null when done, else why not.
  String? add(File file) {
    if (!file.existsSync()) return 'there is no file ${file.path}';
    final name = _file.firstMatch(file.uri.pathSegments.last)?[1];
    if (name == null) return 'a wapp is a file like chat.wapp or chat-0.10.88.wapp';
    final b = file.readAsBytesSync();
    try {
      final zip = ZipDecoder().decodeBytes(b);
      if (WappPackage.jsonIn(zip, 'manifest.json') == null || WappPackage.fileIn(zip, 'app.wasm') == null) {
        return 'this package has no program or no manifest';
      }
    } catch (_) {
      return 'this file is no wapp';
    }
    folder!.createSync(recursive: true);
    for (final old in [_files()[name], _files(off: true)[name]]) {
      old?.deleteSync();
    }
    _put(File('${folder!.path}/$name.wapp'), b);
    return null;
  }

  List<TextWappOffer> offers(XprsPerson who) {
    final now = <String, (String, Uint8List Function())>{
      for (final MapEntry(key: n, value: f) in _files().entries)
        n: ('${f.path} ${f.statSync().size} ${f.statSync().modified}', f.readAsBytesSync),
    };
    _known.removeWhere((n, k) => now[n]?.$1 != k.stamp);
    _built.removeWhere((n, b) => now[n]?.$1 != b.$1);
    for (final e in now.entries) {
      if (_known.containsKey(e.key)) continue;
      try {
        final zip = ZipDecoder().decodeBytes(e.value.$2());
        final m = WappPackage.jsonIn(zip, 'manifest.json')!;
        if (WappPackage.fileIn(zip, 'app.wasm') == null) continue;
        _known[e.key] = (stamp: e.value.$1, info: '${m['description'] ?? m['title'] ?? ''}', zip: zip);
      } catch (err) {
        LogService.instance.add('terminal: ${e.key} is no wapp: $err');
      }
    }
    final names = <String>{};
    return [
      for (final n in _known.keys.toList()..sort()) _offer(n, who, names),
    ];
  }

  TextWappOffer _offer(String file, XprsPerson who, Set<String> taken) {
    final p = _package(file);
    String say(GeoUiBlock c, String key) => p.words.resolve(c.getString(key) ?? '');
    // A folder is called what the wapp is called: Status, whatever its file.
    var name = p.title.isEmpty ? file : p.title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');
    if (!taken.add(name)) taken.add(name = file); // two of one name
    final enter = p.words.resolve('@cli.enter');
    return TextWappOffer(name, _known[file]!.info, () => PersonWapp.open(file, who, as: name),
        enter: enter.endsWith('cli.enter') ? '' : enter, // it has no such words
        email: p.email,
        forms: {
          for (final c in p.commands)
            if (c.getBool('room') != true)
              if (c.getString('form') case final f?)
                for (final n in [c.name ?? '', ?c.getString('short')]) n: RegExp(f)
        },
        short: {
          for (final c in p.commands)
            if (c.getString('short') case final s?) s: c.name ?? ''
        },
        commands: {
          for (final c in p.commands)
            if (c.getBool('words') != true &&
                c.getBool('room') != true &&
                c.getBool('folders') != true &&
                c.getString('link') == null &&
                c.getBool('hint') != true)
              c.name ?? '': say(c, 'tip')
        });
  }

  WappPackage _package(String name) {
    final k = _known[name];
    if (k == null) throw StateError('$name is not here any more');
    return (_built[name] ??= (k.stamp, WappPackage.read(k.zip))).$2;
  }
}

/// The points people made in the wapps (apps/wapps.md 6.1, "A board of points"):
/// what a wapp keeps under `all/board/NAME`, a title and then a line for each
/// person: callsign, points, points of that day, the day.
List<TerminalBoard> wappBoards() {
  final out = <TerminalBoard>[];
  for (final (_, _, v) in PersonKv.instance.sharedUnder('all/board/')) {
    final lines = const LineSplitter().convert(utf8.decode(v, allowMalformed: true));
    if (lines.length < 2) continue;
    out.add((
      title: lines.first,
      rows: [
        for (final l in lines.skip(1))
          if (l.split(' ') case [final call, final p, final t, final d]
              when RegExp(r'^X1[A-Z0-9]{2,8}$').hasMatch(call))
            (
              call: call,
              points: int.tryParse(p) ?? 0,
              today: int.tryParse(t) ?? 0,
              day: int.tryParse(d) ?? 0
            )
      ]
    ));
  }
  return out..sort((a, b) => b.rows.length.compareTo(a.rows.length));
}

/// A wapp somebody logged in on this server is using: its module in a process
/// apart (module_process.dart), what it asks answered here as that person.
class PersonWapp implements TextWapp {
  PersonWapp._(this.name, this.who, this._pkg) : _id = 'person-${_next++}';

  static int _next = 1;

  /// People at once: each has the wapp for themselves.
  static const int maxOpen = 40;
  static int open_ = 0;

  /// Processes at once. The first people have one each, so what goes wrong for
  /// one is nobody else's; beyond that they share, the emptiest first.
  static const int maxProcesses = 3;
  static final Set<ModuleProcess> _pool = {};

  static Future<ModuleProcess> _process(String name) async {
    _pool.removeWhere((p) => !p.alive);
    if (_pool.length < maxProcesses) {
      final p = await ModuleProcess.start('terminal $name');
      _pool.add(p);
      return p;
    }
    return _pool.reduce((a, b) => a.links <= b.links ? a : b);
  }

  @override
  final String name;
  final XprsPerson who;
  final WappPackage _pkg;
  final String _id;
  late final ModuleLink _link;
  bool _closed = false, _started = false;

  /// The wapp in the package [file], in a folder called [as].
  static Future<PersonWapp> open(String file, XprsPerson who, {String? as}) async {
    final name = as ?? file;
    if (open_ >= maxOpen) {
      throw StateError('Too many people are using $name right now. Please try again later.');
    }
    open_++;
    try {
      final w = PersonWapp._(name, who, ServerWapps.instance._package(file));
      await w._start();
      return w;
    } catch (_) {
      open_--;
      rethrow;
    }
  }

  Future<void> _start() async {
    // What was heard in the last seconds waits to be written, and they are about
    // to read.
    await XprsArchive.instance.flushNow();
    _link = ModuleLink(await _process(name), 'terminal $name',
        onCall: _answer,
        onOut: _out,
        lost: _lost,
        // What it keeps (a character in a game) is this person's, at the next
        // login too.
        onKv: (kv) => PersonKv.instance.keep(who.call, name, kv, lock: _lock));
    try {
      await _link.open(_pkg.wasm,
          calls: _calls,
          fixed: _fixed,
          words: _pkg.words.fallback,
          kv: PersonKv.instance.load(who.call, name, lock: _lock),
          ownDb: true,
          // Keys that begin with `all/`: the players of a game see each other.
          shared: true);
      // The core's own news (a group changed, a name was found): nobody's
      // words. What people say comes from XprsPerson.
      WappEventBroker.instance.registerEngine(_id, onEvent: _coreNews);
      who.listen(this, _topics, (topic, row) => _link.event(topic, jsonEncode(row)));
      await _link.send(const {'type': 'ready'});
      _started = true;
      if (_topics.contains('xprs.message')) await who.readMail(who: this, while_: () => !_closed);
      await _link.settled(); // their mail is in it before they look
      // So is what it reads in several pieces, waking itself for the next.
      await _ownDone?.future.timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {
      _leave();
      rethrow;
    }
  }

  /// What locks what this person's wapps keep here: made from their key, so
  /// nobody reads it while they are away.
  /// A visitor playing from their own device sends the lock, never the key.
  late final Uint8List _lock = who.kvLock ?? PersonKv.lockOf(who.key);

  void _lost(String why) {
    if (_closed) return;
    close();
    onEnd?.call(why);
  }

  void _leave() {
    who.unlisten(this);
    WappEventBroker.instance.unregisterEngine(_id);
    final p = _link.process;
    _link.close();
    if (p.links <= 1 && _pool.remove(p)) p.close();
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _leave();
    open_--;
  }

  @override
  void Function(String why)? onEnd;

  /// For tests: whose process it is in.
  ModuleProcess get process => _link.process;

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

  static Map<String, dynamic>? _said(String json) {
    try {
      final m = jsonDecode(json);
      return m is Map<String, dynamic> ? m : null;
    } catch (_) {
      return null;
    }
  }

  void _out(String json) {
    final m = _said(json);
    if (m == null || _closed) return;
    final s = _screen;
    if (s != null) return s(m);
    if (_early.length < 500) _early.add(m);
  }

  @override
  Future<void> send(Map<String, Object?> msg,
      {void Function(Map<String, dynamic> msg)? onMessage}) async {
    if (_closed) return;
    // A command that reads what is kept (`"reads": true`): what was heard a
    // moment ago is written first, or a search misses the newest.
    if (msg['command'] == 'cli.run' &&
        commands.any((c) => c.name == msg['cli'] && c.getBool('reads') == true)) {
      await XprsArchive.instance.flushNow();
    }
    try {
      await _link.send(msg,
          most: ModuleProcess.typedPatience,
          onOut: onMessage == null
              ? null
              : (j) {
                  final m = _said(j);
                  if (m != null && !_closed) onMessage(m);
                });
    } on ModuleLost {
      // Said by [onEnd].
    }
  }

  late final TorrentWindow _torrents = TorrentWindow((req) {
    if (!_closed) _link.event('core.collections', jsonEncode({'ready': req}));
  });

  void _coreNews() {
    while (true) {
      final ev = WappEventBroker.instance.recv(_id);
      if (ev == null) break;
      _link.event(ev.topic, ev.data);
    }
  }

  // ---- its host calls ----

  static const _news = {'core.groups', 'core.names', 'core.moderation'};

  /// What people say comes through [XprsPerson], which knows what is theirs.
  static const _words = {'xprs.message', 'xprs.reaction', 'xprs.status', 'core.email'};
  final Set<String> _topics = {};

  /// A topic of the wapp itself, with which it wakes itself to go on with a
  /// long job in a turn of its own (`chat.more`). It reaches this wapp of this
  /// person only, never the same wapp of another visitor.
  static bool _isOwnTopic(String t) =>
      t.isNotEmpty && !t.startsWith('core.') && !t.startsWith('xprs.') && !t.startsWith('system.');
  final Set<String> _ownTopics = {};

  /// Its own events not worked off yet, and who waits for the last of them.
  int _ownWork = 0;
  Completer<void>? _ownDone;

  void _ownEvent(String topic, String data) {
    _ownWork++;
    _ownDone ??= Completer<void>();
    void done() {
      if (--_ownWork > 0) return;
      _ownDone?.complete();
      _ownDone = null;
    }

    // After this call has been answered, as an event of its own.
    Timer.run(() {
      if (_closed) return done();
      _link.event(topic, data);
      _link.settled().then((_) => done(), onError: (_) => done());
    });
  }

  static const Map<String, Shape> _calls = {
    'event_subscribe': 's>i', 'event_unsubscribe': 's>i', 'event_publish': 'ss>i',
    'ui_attached': '>i', 'identity': 't>i', 'xprs_kind': 'so>i',
    'xprs_post': 'sz>i', 'xprs_history': 'so>i', 'xprs_groups': 'o>i',
    'xprs_group_roster': 'so>i', 'xprs_group_moderation': 'so>i',
    'xprs_group_role_at': 'ssi>i', 'xprs_group_rank': 'so>i',
    'xprs_names': 'so>i', 'xprs_stations': 'o>i', 'xprs_station': 'so>i',
    'station_read': 'so>i', 'email': 'so>i',
    // Torrents are searched here and looked into, never downloaded or kept.
    'collections': 'so>i',
    // No file of a visitor is here.
    'media_put_file': 'sz>i', 'media_meta': 'so>i',
    // The picture of the network, its map and this station's own settings: a
    // terminal has no use for the first two, a guest no right to the last.
    'rns_nodes': 'so>i', 'rns_hubs': 'o>i', 'xprs_position': 'o>i',
    'xprs_archivers': 'o>i', 'xprs_set_pref': 's>i', 'xprs_follow_kind': 'si>i',
    // Following is what a device keeps for its owner; receipts are sent by
    // the device that keeps the mail.
    'xprs_follow': 'si>i', 'xprs_read': 's>i',
    // Not in a terminal: a group is founded, run and joined on a phone, whose
    // owner keeps its record.
    'xprs_send': 'so>i', 'xprs_unlock': 'ss>i',
    'xprs_group_moderate': 'sssi>i', 'xprs_group_accept': 's>i',
    'xprs_group_appoint': 'ssi>i', 'xprs_group_closed': 'si>i',
    'xprs_group_create': 'so>i', 'xprs_group_folder': 'sso>i',
    'xprs_group_handover': 'ss>i', 'xprs_group_invite': 'ss>i',
    'xprs_group_leave': 's>i', 'xprs_group_picture': 'ss>i',
    'xprs_group_private': 'si>i', 'xprs_group_remove': 'ss>i',
    'xprs_group_rename': 'ss>i',
  };

  static final Map<String, int> _fixed = {
    'ui_attached': 2, 'xprs_follow': 0, 'xprs_read': 0, // 2: a terminal
    'rns_nodes': 0, 'rns_hubs': 0, 'xprs_position': 0, 'xprs_archivers': 0,
    'xprs_set_pref': -1, 'xprs_follow_kind': 0, 'media_put_file': -1, 'media_meta': -1,
    'xprs_group_moderate': -2,
    for (final n in const [
      'xprs_send', 'xprs_unlock', 'xprs_group_accept', 'xprs_group_appoint',
      'xprs_group_closed', 'xprs_group_create', 'xprs_group_folder',
      'xprs_group_handover', 'xprs_group_invite', 'xprs_group_leave',
      'xprs_group_picture', 'xprs_group_private', 'xprs_group_remove',
      'xprs_group_rename', //
    ])
      n: -1,
  };

  static String _group(Object? s) => '$s'.trim().replaceFirst('#', '').toUpperCase();

  Answer _answer(String call, List a, Uint8List blob) {
    Answer json(Object? v) => Answer.text(jsonEncode(v));
    switch (call) {
      case 'event_subscribe':
        if (_isOwnTopic('${a[0]}')) {
          // A handful is what a wapp needs; the set is a visitor's to fill.
          if (_ownTopics.length < 16) _ownTopics.add('${a[0]}');
          return const Answer(0);
        }
        if (_words.contains(a[0]) && _topics.add('${a[0]}') && _started && a[0] == 'xprs.message') {
          // Asked for while they use it (a post office in a game): the letters
          // held here come now, and `core.mail` says that they were all.
          unawaited(who
              .readMail(while_: () => !_closed && _topics.contains('xprs.message'), who: this)
              .then((_) => _closed ? null : _link.event('core.mail', '{}')));
        }
        return Answer(
            _news.contains(a[0]) ? WappEventBroker.instance.subscribe(_id, '${a[0]}') : 0);
      case 'event_unsubscribe':
        _topics.remove('${a[0]}');
        if (_ownTopics.remove('${a[0]}')) return const Answer(0);
        return Answer(WappEventBroker.instance.unsubscribe(_id, '${a[0]}'));
      case 'event_publish':
        final topic = '${a[0]}', data = '${a[1]}';
        if (!_ownTopics.contains(topic)) return const Answer(0);
        _ownEvent(topic, data);
        return const Answer(1);
      case 'identity':
        return Answer.text(who.call);
      // A key every visitor of this wapp shares: read (0) or kept (1).
      case 'kv_all':
        if (a[1] == 1) {
          PersonKv.instance.keepShared(name, '${a[0]}', blob);
          return const Answer(0);
        }
        if (a[1] == 2) return Answer(PersonKv.instance.dropShared(name, '${a[0]}') ? 1 : 0);
        final v = PersonKv.instance.shared(name, '${a[0]}');
        return v == null ? const Answer(0) : Answer(v.length, v);
      case 'xprs_kind':
        return Answer.text(xprsAddressKind('${a[0]}'));
      case 'xprs_post':
        final Object? j;
        try {
          j = jsonDecode('${a[0]}');
        } catch (_) {
          return const Answer(0);
        }
        if (j is! Map<String, dynamic>) return const Answer(0);
        final r = who.post(j);
        return r.ok ? Answer.text(r.id, r.code) : Answer(r.code);
      case 'xprs_history':
        return json(who.history('${a[0]}'));
      case 'collections':
        final Object? q;
        try {
          q = jsonDecode('${a[0]}');
        } catch (_) {
          return const Answer(-1);
        }
        if (q is! Map<String, dynamic>) return const Answer(-1);
        final r = _torrents.request(q);
        return r.value == null ? Answer(r.code) : json(r.value);
      case 'xprs_groups':
        final b = xprsWappFit(who.groups(), a[0] as int);
        return b == null ? const Answer(0) : Answer(null, Uint8List.fromList(b));
      case 'xprs_group_roster':
        return json(who.roster(_group(a[0])));
      case 'xprs_group_moderation':
        final g = _group(a[0]);
        return json(g == '*' || xprsIsOpenGroupName(g) || who.mayReadGroup(g)
            ? xprsWappModeration(g)
            : const []);
      case 'xprs_group_role_at':
        final g = _group(a[0]), c = '${a[1]}'.trim().toUpperCase();
        if (g.isEmpty || g == '*' || c.isEmpty) return const Answer(0);
        if (xprsIsOpenGroupName(g)) {
          return Answer(XprsOpenGroupMods.instance.isMod(g, c) ? 3 : 0);
        }
        return Answer(switch (XprsGroups.instance.roleAt(g, c, (a[2] as int) * 1000)) {
          XprsRole.invited => 1,
          XprsRole.member => 2,
          XprsRole.mod => 3,
          XprsRole.admin => 4,
          _ => 0,
        });
      case 'xprs_group_rank':
        final r = xprsGroupRankRows('${a[0]}'.trim());
        return json({'sources': r.sources, 'rows': r.rows});
      case 'xprs_names':
        Map q = const {};
        try {
          q = jsonDecode('${a[0]}') as Map;
        } catch (_) {}
        // Their own row, when they ask for the whole of their callsign: how
        // others read them.
        if ('${q['q'] ?? ''}'.trim().toUpperCase() == who.call) {
          return json([{'call': who.call, 'nick': who.nick, 'kind': 'user', 'ts': 0}]);
        }
        return json(XprsNames.find(
            query: '${q['q'] ?? ''}',
            kind: '${q['kind'] ?? ''}',
            limit: q['limit'] is int ? q['limit'] as int : 60,
            self: who.call,
            ask: q['ask'] == true));
      case 'station_read':
        final Object? j;
        try {
          j = jsonDecode('${a[0]}');
        } catch (_) {
          return const Answer(0);
        }
        final r = j is Map<String, dynamic> ? stationReadGuest(j) : null;
        return r == null ? const Answer(0) : json(r);
      case 'email':
        final Object? j;
        try {
          j = jsonDecode('${a[0]}');
        } catch (_) {
          return const Answer(-1);
        }
        if (!_pkg.email || j is! Map<String, dynamic>) return const Answer(-1);
        final r = who.email(j);
        return r is int ? Answer(r) : json(r);
      // Who the station hears, as it tells any visitor.
      case 'xprs_stations':
        return Answer.text(XprsMonitor.instance.stationsJson(forOwner: false));
      case 'xprs_station':
        final row = XprsMonitor.instance.stationJson('${a[0]}', forOwner: false);
        return row == null ? const Answer(0) : json(row);
    }
    return const Answer(-1);
  }
}
