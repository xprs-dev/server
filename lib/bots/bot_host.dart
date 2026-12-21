/*
 * ServerBots -- the bots this station runs, with no screen (XPRS.md 3.3).
 *
 * A bot is the core's: its key, its gate and its archive (`XprsBots`,
 * `XprsBotArchive`), wired by `MeshService.start` exactly as on a phone.
 * What a bot DOES is its script, a WebAssembly module built from C over
 * apps/sdk/bot.h and kept in its archive. The app runs those modules in its
 * wapp engine; the server runs nothing else in WebAssembly, so it hosts
 * them here with only the calls bot.h makes:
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
import 'dart:math';
import 'dart:typed_data';

import 'package:wasm_run/wasm_run.dart';
import 'package:xprs_core/src/profile/profile_storage.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_bot_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bot_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart' show xprsNetworkOf;

/// The runner word the server writes on the bots it runs.
const String kServerRunner = 'server';

class ServerBots {
  ServerBots._();
  static final ServerBots instance = ServerBots._();

  /// The same budget the app gives a call into a bot (bot_runner.dart).
  static const int fuelPerCall = 200000000;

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
      if (!_running.containsKey(c)) await _start(c);
    }
  }

  Future<void> _start(String call) async {
    final a = XprsBotArchive.of(call);
    final wasm = a?.bytes('module');
    if (a == null || wasm == null) return;
    final e = _BotEngine(call, a);
    try {
      await e.load(wasm);
      _running[call] = e;
      e.run('module_init');
      final owners = XprsBots.instance.owners();
      e.send({
        'type': 'bot.start',
        'call': call,
        'owner': owners.isEmpty ? '' : owners.first,
      });
      LogService.instance.add('bots: $call started');
    } catch (err) {
      e.dispose();
      LogService.instance.add('bots: $call could not start: $err');
    }
  }

  Future<void> _stop(String call) async {
    final e = _running.remove(call);
    if (e == null) return;
    try {
      e.send({'type': 'bot.stop'});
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
  _BotEngine(this.call, this.archive) : engineId = 'bot-$call' {
    WappEventBroker.instance.registerEngine(engineId, onEvent: wake);
    _loadKv();
  }

  final String call;
  final XprsBotArchive archive;
  final String engineId;

  WasmInstance? _instance;
  WasmMemory? _memory;
  final List<String> _inbox = [];
  final Map<String, Uint8List> _kv = {};
  final Map<int, _Http> _http = {};
  int _nextHttp = 1;
  final Random _random = Random.secure();
  int _inModule = 0;
  bool _wakeLater = false;
  bool _disposed = false;

  /// The most a web answer keeps (bot.h reads at most 16 KB of it).
  static const int _bodyMax = 1 << 20;

  ProfileStorage get _files => archive.files;

  // ── calls into the module ──────────────────────────────────────────────

  void send(Map<String, Object?> msg) {
    _inbox.add(jsonEncode(msg));
    wake();
  }

  /// Wake the module for what waits for it. From inside one of its own
  /// calls, once that call returned (the runtime holds its lock).
  void wake() {
    if (_disposed) return;
    if (_inModule > 0) {
      if (_wakeLater) return;
      _wakeLater = true;
      scheduleMicrotask(() {
        _wakeLater = false;
        wake();
      });
      return;
    }
    run('module_handle_event');
  }

  void run(String export) {
    final i = _instance;
    if (i == null || _disposed) return;
    final f = i.getFunction(export);
    if (f == null) return;
    final fuel = i.fuel();
    if (fuel != null) {
      final left = fuel.fuelAdded() - fuel.fuelConsumed();
      if (left < ServerBots.fuelPerCall) {
        fuel.addFuel(ServerBots.fuelPerCall - left);
      }
    }
    _inModule++;
    try {
      f.call([]);
    } catch (e) {
      LogService.instance.add('bots: $call $export failed: $e');
    } finally {
      _inModule--;
    }
  }

  void dispose() {
    _disposed = true;
    WappEventBroker.instance.unregisterEngine(engineId);
    _instance = null;
    _memory = null;
  }

  // ── memory ─────────────────────────────────────────────────────────────

  Uint8List get _mem => _memory!.view;

  String _readStr(int ptr, int len) =>
      len <= 0 ? '' : utf8.decode(_mem.sublist(ptr, ptr + len), allowMalformed: true);

  Uint8List _readBytes(int ptr, int len) =>
      Uint8List.fromList(_mem.sublist(ptr, ptr + len));

  int _writeBytes(int ptr, int cap, List<int> b) {
    final n = b.length < cap ? b.length : cap;
    _mem.setRange(ptr, ptr + n, b);
    return n;
  }

  int _writeStr(int ptr, int cap, String s) => _writeBytes(ptr, cap, utf8.encode(s));

  // ── kv, in the archive files (kv.json, as the app keeps it) ────────────

  void _loadKv() {
    final b = _files.readBytesSync('kv.json');
    if (b == null) return;
    try {
      final m = jsonDecode(utf8.decode(b)) as Map<String, dynamic>;
      for (final e in m.entries) {
        _kv[e.key] = Uint8List.fromList((e.value as String).codeUnits);
      }
    } catch (_) {}
  }

  void _saveKv() {
    _files.writeStringSync('kv.json', jsonEncode({
      for (final e in _kv.entries) e.key: String.fromCharCodes(e.value),
    }));
  }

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
    if (!_disposed) send({'type': 'http.done', 'id': h});
  }

  // ── the imports ────────────────────────────────────────────────────────

  Future<void> load(Uint8List wasm) async {
    final module = await compileWasmModule(
      wasm,
      config: const ModuleConfig(consumeFuel: true),
    );
    final b = module.builder();
    const i32 = ValueTy.i32;

    final imports = <WasmImport>[
      WasmImport('hal', 'log', WasmFunction.voidReturn(
        (int level, int p, int n) =>
            LogService.instance.add('bot $call: ${_readStr(p, n)}'),
        params: [i32, i32, i32],
      )),
      WasmImport('hal', 'kv_get', WasmFunction(
        (int kp, int kn, int vp, int vn) {
          final v = _kv[_readStr(kp, kn)];
          return v == null ? 0 : _writeBytes(vp, vn, v);
        },
        params: [i32, i32, i32, i32], results: [i32],
      )),
      WasmImport('hal', 'kv_set', WasmFunction(
        (int kp, int kn, int vp, int vn) {
          _kv[_readStr(kp, kn)] = _readBytes(vp, vn);
          _saveKv();
          return 0;
        },
        params: [i32, i32, i32, i32], results: [i32],
      )),
      WasmImport('hal', 'msg_recv', WasmFunction(
        (int p, int n) => _inbox.isEmpty ? 0 : _writeStr(p, n, _inbox.removeAt(0)),
        params: [i32, i32], results: [i32],
      )),
      // The AI broker is the app's: a request sent here is not answered.
      WasmImport('hal', 'msg_send', WasmFunction.voidReturn(
        (int p, int n) {}, params: [i32, i32],
      )),
      WasmImport('hal', 'event_subscribe', WasmFunction(
        (int p, int n) {
          final t = _readStr(p, n);
          // Its own packets, and the posts of the groups it reads
          // (watch_groups).
          if (t != XprsBots.topic && t != 'xprs.message') return -1;
          return WappEventBroker.instance.subscribe(engineId, t);
        },
        params: [i32, i32], results: [i32],
      )),
      WasmImport('hal', 'event_available', WasmFunction(
        () => WappEventBroker.instance.availableSize(engineId),
        params: [], results: [i32],
      )),
      WasmImport('hal', 'event_recv', WasmFunction(
        (int tp, int tn, int dp, int dn) {
          final ev = WappEventBroker.instance.recv(engineId);
          if (ev == null) return 0;
          final tw = _writeStr(tp, tn - 1, ev.topic);
          _mem[tp + tw] = 0;
          final dw = _writeStr(dp, dn - 1, ev.data);
          _mem[dp + dw] = 0;
          return dw;
        },
        params: [i32, i32, i32, i32], results: [i32],
      )),
      // Its database is its own store; what the host keeps there is refused.
      WasmImport('hal', 'db_open', WasmFunction(
        (int p, int n) => 1, params: [i32, i32], results: [i32],
      )),
      WasmImport('hal', 'db_exec', WasmFunction(
        (int h, int sp, int sn, int pp, int pn) {
          final sql = _readStr(sp, sn);
          if (XprsBotArchive.touchesHost(sql)) return -1;
          try {
            archive.db.execute(sql, _params(pp, pn));
            return 0;
          } catch (_) {
            return -1;
          }
        },
        params: [i32, i32, i32, i32, i32], results: [i32],
      )),
      WasmImport('hal', 'db_query', WasmFunction(
        (int h, int sp, int sn, int pp, int pn, int op, int oc) {
          final sql = _readStr(sp, sn);
          if (oc <= 0 || XprsBotArchive.touchesHost(sql)) return -1;
          try {
            final rs = archive.db.select(sql, _params(pp, pn));
            final cols = rs.columnNames;
            final rows = [
              for (final r in rs) {for (final c in cols) c: r[c]}
            ];
            final bytes = utf8.encode(jsonEncode(rows));
            if (bytes.length > oc) return -2;
            return _writeBytes(op, oc, bytes);
          } catch (_) {
            return -1;
          }
        },
        params: [i32, i32, i32, i32, i32, i32, i32], results: [i32],
      )),
      WasmImport('hal', 'http_request2', WasmFunction(
        (int method, int up, int un, int hp, int hn, int bp, int bn, int tms) {
          final Uri uri;
          try {
            uri = Uri.parse(_readStr(up, un));
          } catch (_) {
            return -1;
          }
          if (!uri.hasScheme) return -1;
          final headers = <String, String>{};
          for (final line in _readStr(hp, hn).split('\n')) {
            final c = line.indexOf(':');
            if (c > 0) headers[line.substring(0, c).trim()] = line.substring(c + 1).trim();
          }
          final h = _nextHttp++;
          final s = _http[h] = _Http();
          final ms = tms <= 0 ? 30000 : tms.clamp(1000, 600000);
          unawaited(_fetch(h, s, method, uri, headers,
              bn > 0 ? _readBytes(bp, bn) : null, Duration(milliseconds: ms)));
          return h;
        },
        params: [i32, i32, i32, i32, i32, i32, i32, i32], results: [i32],
      )),
      WasmImport('hal', 'http_poll', WasmFunction(
        (int h) {
          final s = _http[h];
          if (s == null) return -1;
          if (!s.done) return 0;
          return s.failed ? -1 : 1;
        },
        params: [i32], results: [i32],
      )),
      WasmImport('hal', 'http_status', WasmFunction(
        (int h) => _http[h]?.status ?? -1, params: [i32], results: [i32],
      )),
      WasmImport('hal', 'http_read_response', WasmFunction(
        (int h, int p, int cap) {
          final s = _http[h];
          if (s == null || !s.done) return -1;
          final left = s.body.length - s.read;
          if (left <= 0 || cap <= 0) return 0;
          final n = left < cap ? left : cap;
          _mem.setRange(p, p + n, s.body, s.read);
          s.read += n;
          return n;
        },
        params: [i32, i32, i32], results: [i32],
      )),
      WasmImport('hal', 'http_free', WasmFunction.voidReturn(
        (int h) {
          _http.remove(h);
        },
        params: [i32],
      )),
      WasmImport('hal', 'crypto_random', WasmFunction(
        (int p, int n) {
          if (n <= 0) return 0;
          return _writeBytes(p, n, [for (var i = 0; i < n; i++) _random.nextInt(256)]);
        },
        params: [i32, i32], results: [i32],
      )),
      // One wire the bot says: the core signs it with the bot key and
      // chooses how it travels. Only its own callsign may be in f:.
      WasmImport('hal', 'bot_say', WasmFunction(
        (int p, int n) {
          final XprsPacket pk;
          try {
            final j = jsonDecode(_readStr(p, n));
            if (j is! Map) return -1;
            pk = XprsPacket.of({
              for (final e in j.entries)
                if (e.value is String) '${e.key}': e.value as String,
            });
          } catch (_) {
            return -1;
          }
          final f = (pk['f'] ?? '').toUpperCase();
          // Another network's words, carried in as a gateway (9.11.5).
          if (f != call && xprsNetworkOf(f) != null) {
            return XprsBots.instance.say(pk.encode(), gateway: call);
          }
          if (f != call) return -2;
          return XprsBots.instance.say(pk.encode());
        },
        params: [i32, i32], results: [i32],
      )),
      // What the bot does about closed groups, with its own key (core
      // xprsBotGroup): the JSON answer, or minus the size it needs.
      WasmImport('hal', 'bot_group', WasmFunction(
        (int p, int n, int o, int cap) {
          final bytes = utf8.encode(xprsBotGroup(call, _readStr(p, n)));
          if (bytes.length > cap) return -bytes.length;
          return _writeBytes(o, cap, bytes);
        },
        params: [i32, i32, i32, i32], results: [i32],
      )),
      // Moderating is the owner's own station, and this host has none.
      WasmImport('hal', 'xprs_group_moderate', WasmFunction(
        (int a, int b, int c, int d, int e, int f, int g) => -2,
        params: [i32, i32, i32, i32, i32, i32, i32], results: [i32],
      )),
      WasmImport('hal', 'xprs_send', WasmFunction(
        (int a, int b) => -1, params: [i32, i32], results: [i32],
      )),
      ..._wasi(),
    ];
    for (final imp in imports) {
      try {
        b.addImports([imp]);
      } catch (_) {
        // The module does not use it.
      }
    }
    _instance = await b.build();
    _memory = _instance!.exports['memory'] as WasmMemory?;
  }

  List<Object?> _params(int p, int n) {
    if (n <= 0) return const [];
    try {
      final v = jsonDecode(_readStr(p, n));
      return v is List ? v : const [];
    } catch (_) {
      return const [];
    }
  }

  List<WasmImport> _wasi() {
    const i32 = ValueTy.i32, i64 = ValueTy.i64;
    WasmFunction stub(List<ValueTy> params, int r) => WasmFunction(
        ([Object? a, Object? b, Object? c, Object? d]) => r,
        params: params,
        results: [i32]);
    WasmImport w(String n, List<ValueTy> params, int r) =>
        WasmImport('wasi_snapshot_preview1', n, stub(params, r));
    return [
      WasmImport('wasi_snapshot_preview1', 'random_get', WasmFunction(
        (int p, int n) {
          _writeBytes(p, n, [for (var i = 0; i < n; i++) _random.nextInt(256)]);
          return 0;
        },
        params: [i32, i32], results: [i32],
      )),
      w('args_get', [i32, i32], 0),
      w('args_sizes_get', [i32, i32], 0),
      w('environ_get', [i32, i32], 0),
      w('environ_sizes_get', [i32, i32], 0),
      w('clock_time_get', [i32, i64, i32], 0),
      w('fd_close', [i32], 0),
      w('fd_write', [i32, i32, i32, i32], 0),
      w('fd_read', [i32, i32, i32, i32], 0),
      w('fd_seek', [i32, i64, i32, i32], 29),
      w('fd_fdstat_get', [i32, i32], 0),
      w('fd_prestat_get', [i32, i32], 8),
      w('fd_prestat_dir_name', [i32, i32, i32], 8),
      w('poll_oneoff', [i32, i32, i32, i32], 0),
      WasmImport('wasi_snapshot_preview1', 'proc_exit',
          WasmFunction.voidReturn((int _) {}, params: [i32])),
    ];
  }
}
