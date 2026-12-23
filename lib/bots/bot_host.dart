/*
 * ServerBots -- the bots this station runs, with no screen (XPRS.md 3.3).
 *
 * A bot is the core's: its key, its gate and its archive (`XprsBots`,
 * `XprsBotArchive`), wired by `MeshService.start` exactly as on a phone.
 * What a bot DOES is its script, a WebAssembly module built from C over
 * apps/sdk/bot.h and kept in its archive. The app runs those modules in its
 * wapp engine; here each has a process of its own (wapps/module_process.dart),
 * so a script that hangs or crashes is that bot and nothing else: it is noted
 * and started again. It has only the calls bot.h makes:
 *
 *   log, kv_get/kv_set, msg_recv/msg_send, event_subscribe/available/recv,
 *   db_open/exec/query, http_request2/poll/status/read_response/free,
 *   crypto_random, bot_say, xprs_group_moderate, xprs_send
 *
 * Told, not asked: a packet for a bot reaches it on the core broker's
 * `xprs.bot` topic, a web answer as `http.done` in its inbox. Its clock is
 * bot.h's every_minute, one tick a minute.
 *
 * The same module runs in the Bots wapp and here: the archive file is the
 * bot, its kv in the archive files (`kv.json`), its tables in its store.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xprs_core/src/profile/profile_storage.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_bot_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bot_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart' show xprsNetworkOf;

import '../wapps/module_process.dart';
import '../wapps/module_wire.dart';

/// The runner word the server writes on the bots it runs.
const String kServerRunner = 'server';

class ServerBots {
  ServerBots._();
  static final ServerBots instance = ServerBots._();

  final Map<String, _BotEngine> _running = {};
  Timer? _minute;
  bool _started = false;
  static const _hostId = 'server-bots';

  Iterable<String> get running => _running.keys;

  /// Start every bot of this station that has a module and is on, and keep
  /// them in line with the bots when the core says they changed.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    final broker = WappEventBroker.instance;
    broker.registerEngine(_hostId, onEvent: _onHostEvent);
    broker.subscribe(_hostId, XprsBots.changedTopic);
    await sync();
    // bot.h's clock: every_minute, once a minute.
    _minute = Timer.periodic(const Duration(minutes: 1), (_) => _tickAll());
  }

  Future<void> stop() async {
    _minute?.cancel();
    for (final t in _again.values) {
      t.cancel();
    }
    _again.clear();
    for (final c in _running.keys.toList()) {
      await _stop(c);
    }
    WappEventBroker.instance.unregisterEngine(_hostId);
    _started = false;
  }

  void _onHostEvent() {
    var changed = false;
    while (true) {
      final ev = WappEventBroker.instance.recv(_hostId);
      if (ev == null) break;
      if (!ev.data.startsWith('{"usage"')) changed = true;
    }
    if (changed) unawaited(sync());
  }

  /// A running bot with a module has an engine; anything else has none.
  Future<void> sync() async {
    await XprsBots.instance.ensure();
    final want = <String>{};
    for (final b in XprsBots.instance.all) {
      if (!b.on || b.runner != kServerRunner) continue;
      final a = XprsBotArchive.of(b.callsign);
      if (a != null && a.hasModule) want.add(b.callsign);
    }
    for (final c in _running.keys.toList()) {
      if (!want.contains(c)) await _stop(c);
    }
    for (final c in want) {
      if (!_running.containsKey(c) && !_again.containsKey(c)) await _start(c);
    }
  }

  // One that was lost, waiting to be started again.
  final Map<String, Timer> _again = {};
  final Map<String, Restarts> _restarts = {};

  void _lost(String call, String why) {
    _running.remove(call)?.dispose();
    if (!_started) return;
    final r = _restarts[call] ??= Restarts();
    final wait = r.next();
    LogService.instance.add('bots: $call was lost ($why); started again in '
        '${wait.inSeconds} s (${r.recent} in the last half hour)');
    _again[call]?.cancel();
    _again[call] = Timer(wait, () {
      _again.remove(call);
      unawaited(sync());
    });
  }

  Future<void> _start(String call) async {
    final a = XprsBotArchive.of(call);
    final wasm = a?.bytes('module');
    if (a == null || wasm == null) return;
    _BotEngine? e;
    try {
      e = _BotEngine(call, a, await ModuleProcess.start('bot $call'), (why) => _lost(call, why));
      _running[call] = e;
      await e.load(wasm);
      final owners = XprsBots.instance.owners();
      await e.send({
        'type': 'bot.start',
        'call': call,
        'owner': owners.isEmpty ? '' : owners.first,
      });
      LogService.instance.add('bots: $call started');
    } catch (err) {
      LogService.instance.add('bots: $call could not start: $err');
      // Lost while it started is told by _lost.
      if (e == null || identical(_running[call], e)) _lost(call, '$err');
    }
  }

  Future<void> _stop(String call) async {
    final e = _running.remove(call);
    if (e == null) return;
    try {
      await e.send({'type': 'bot.stop'});
    } catch (_) {}
    e.dispose();
    LogService.instance.add('bots: $call stopped');
  }

  /// Tests: one minute passes for every running bot (every_minute).
  void debugMinute() => _tickAll();

  void _tickAll() {
    for (final e in _running.values.toList()) {
      e.run('module_tick');
    }
  }
}

class _Http {
  bool done = false, failed = false;
  int status = 0;
  Uint8List body = Uint8List(0);
  int read = 0;
}

/// One bot's module and the state its calls keep.
class _BotEngine {
  _BotEngine(this.call, this.archive, ModuleProcess process, void Function(String why) lost)
      : engineId = 'bot-$call' {
    _link = ModuleLink(process, 'bot $call',
        onCall: _answer,
        // The AI broker is the app's: a request sent here is not answered.
        onOut: (_) {},
        onKv: _keep,
        lost: lost);
    WappEventBroker.instance.registerEngine(engineId, onEvent: () {
      while (true) {
        final ev = WappEventBroker.instance.recv(engineId);
        if (ev == null) break;
        _link.event(ev.topic, ev.data);
      }
    });
  }

  late final ModuleLink _link;
  bool disposed = false;

  Future<void> send(Map<String, Object?> msg) => _link.send(msg);
  void run(String export) => _link.run(export);

  void dispose() {
    if (disposed) return;
    disposed = true;
    WappEventBroker.instance.unregisterEngine(engineId);
    _link.close();
    _link.process.close();
  }

  final String call;
  final XprsBotArchive archive;
  final String engineId;

  /// The most a web answer keeps (bot.h reads at most 16 KB of it).
  static const int _bodyMax = 1 << 20;

  final Map<int, _Http> _http = {};
  int _nextHttp = 1;

  ProfileStorage get _files => archive.files;

  // ── kv, in the archive files (kv.json, as the app keeps it) ────────────

  Map<String, Uint8List> _loadKv() {
    final b = _files.readBytesSync('kv.json');
    if (b == null) return const {};
    try {
      final m = jsonDecode(utf8.decode(b)) as Map<String, dynamic>;
      return {
        for (final e in m.entries)
          e.key: Uint8List.fromList((e.value as String).codeUnits)
      };
    } catch (_) {
      return const {};
    }
  }

  void _keep(Map<String, Uint8List> kv) => _files.writeStringSync(
      'kv.json',
      jsonEncode({
        for (final e in kv.entries) e.key: String.fromCharCodes(e.value),
      }));

  // ── the web ────────────────────────────────────────────────────────────

  Future<void> _fetch(int h, _Http s, int method, Uri uri, Map<String, String> headers,
      Uint8List? body, Duration timeout) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client
          .openUrl(method == 1 ? 'POST' : 'GET', uri)
          .timeout(timeout);
      headers.forEach(req.headers.set);
      if (body != null) req.add(body);
      final res = await req.close().timeout(timeout);
      final out = BytesBuilder(copy: false);
      await for (final chunk in res.timeout(timeout)) {
        if (out.length < _bodyMax) out.add(chunk);
      }
      s.status = res.statusCode;
      s.body = out.takeBytes();
    } catch (e) {
      s.failed = true;
      // What failed, never the address: a bot's URL can carry its token.
      LogService.instance.add('bots: $call web ${uri.host}${uri.path.split('/').last.isEmpty ? '' : ' ${uri.path.split('/').last}'} failed: ${e.runtimeType}'
          '${e is TimeoutException ? ' after ${timeout.inSeconds}s' : e is SocketException ? ' (${e.osError?.message ?? e.message})' : ''}');
    } finally {
      client.close(force: true);
      s.done = true;
    }
    if (!disposed) unawaited(send({'type': 'http.done', 'id': h}).catchError((_) {}));
  }

  // ── its host calls ─────────────────────────────────────────────────────

  Future<void> load(Uint8List wasm) =>
      _link.open(wasm, calls: _calls, fixed: _fixed, kv: _loadKv());

  static const Map<String, Shape> _calls = {
    'event_subscribe': 's>i',
    'db_open': 's>i', 'db_exec': 'iss>i', 'db_query': 'isso>i',
    'http_request2': 'issbi>i', 'http_poll': 'i>i', 'http_status': 'i>i',
    'http_read_response': 'it>i', 'http_free': 'i>v',
    'bot_say': 's>i', 'bot_group': 'so>i',
    // Moderating is the owner's own station, and this host has none.
    'xprs_group_moderate': 'sssi>i', 'xprs_send': 's>i',
  };
  static const Map<String, int> _fixed = {
    'db_open': 1, 'xprs_group_moderate': -2, 'xprs_send': -1 //
  };

  Answer _answer(String name, List a, Uint8List blob) {
    switch (name) {
      case 'event_subscribe':
        final t = '${a[0]}';
        // Its own packets, and the posts of the groups it reads
        // (watch_groups), with the likes on them (watch_likes).
        if (t != XprsBots.topic && t != 'xprs.message' && t != 'xprs.reaction') {
          return const Answer(-1);
        }
        return Answer(WappEventBroker.instance.subscribe(engineId, t));
      // Its database is its own store; what the host keeps there is refused.
      case 'db_exec':
        if (XprsBotArchive.touchesHost('${a[1]}')) return const Answer(-1);
        try {
          archive.db.execute('${a[1]}', _params('${a[2]}'));
          return const Answer(0);
        } catch (_) {
          return const Answer(-1);
        }
      case 'db_query':
        final cap = a[3] as int;
        if (cap <= 0 || XprsBotArchive.touchesHost('${a[1]}')) return const Answer(-1);
        try {
          final rs = archive.db.select('${a[1]}', _params('${a[2]}'));
          final cols = rs.columnNames;
          final b = utf8.encode(jsonEncode([
            for (final r in rs) {for (final c in cols) c: r[c]}
          ]));
          return b.length > cap ? const Answer(-2) : Answer(null, b);
        } catch (_) {
          return const Answer(-1);
        }
      case 'http_request2':
        final Uri uri;
        try {
          uri = Uri.parse('${a[1]}');
        } catch (_) {
          return const Answer(-1);
        }
        if (!uri.hasScheme) return const Answer(-1);
        final headers = <String, String>{};
        for (final line in '${a[2]}'.split('\n')) {
          final c = line.indexOf(':');
          if (c > 0) headers[line.substring(0, c).trim()] = line.substring(c + 1).trim();
        }
        final h = _nextHttp++;
        final s = _http[h] = _Http();
        final tms = a[4] as int;
        final ms = tms <= 0 ? 30000 : tms.clamp(1000, 600000);
        unawaited(_fetch(h, s, a[0] as int, uri, headers,
            blob.isEmpty ? null : Uint8List.fromList(blob), Duration(milliseconds: ms)));
        return Answer(h);
      case 'http_poll':
        final s = _http[a[0]];
        return Answer(s == null ? -1 : !s.done ? 0 : s.failed ? -1 : 1);
      case 'http_status':
        return Answer(_http[a[0]]?.status ?? -1);
      case 'http_read_response':
        final s = _http[a[0]], cap = a[1] as int;
        if (s == null || !s.done) return const Answer(-1);
        final left = s.body.length - s.read;
        if (left <= 0 || cap <= 0) return const Answer(0);
        final n = left < cap ? left : cap;
        final part = Uint8List.sublistView(s.body, s.read, s.read + n);
        s.read += n;
        return Answer(null, part);
      case 'http_free':
        _http.remove(a[0]);
        return const Answer(null);
      // One wire the bot says: the core signs it with the bot key and
      // chooses how it travels. Only its own callsign may be in f:.
      case 'bot_say':
        final XprsPacket pk;
        try {
          final j = jsonDecode('${a[0]}');
          if (j is! Map) return const Answer(-1);
          pk = XprsPacket.of({
            for (final e in j.entries)
              if (e.value is String) '${e.key}': e.value as String,
          });
        } catch (_) {
          return const Answer(-1);
        }
        final f = (pk['f'] ?? '').toUpperCase();
        // Another network's words, carried in as a gateway (9.11.5).
        if (f != call && xprsNetworkOf(f) != null) {
          return Answer(XprsBots.instance.say(pk.encode(), gateway: call));
        }
        return Answer(f == call ? XprsBots.instance.say(pk.encode()) : -2);
      // What the bot does about closed groups, with its own key (core
      // xprsBotGroup): the JSON answer, or minus the size it needs.
      case 'bot_group':
        return Answer.text(xprsBotGroup(call, '${a[0]}'));
    }
    return const Answer(-1);
  }

  static List<Object?> _params(String json) {
    try {
      final v = jsonDecode(json);
      return v is List ? v : const [];
    } catch (_) {
      return const [];
    }
  }
}
