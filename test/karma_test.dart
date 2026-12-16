/*
 * Karma (apps/bots/karma/karma.c) on the server host, against a fake
 * Telegram Bot API on localhost: linking a Telegram account and an X1 both
 * ways, whoami, a link replaced, unlink. Only the air is a list.
 *
 * Needs the WASM runtime's native library and ../apps/bots/karma/karma.wasm:
 *
 *   WASM_RUN_DART_DYNAMIC_LIBRARY=<bundle>/lib/libwasm_run_dart.so dart test test/karma_test.dart
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/src/util/nostr_crypto.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/storage_paths.dart' show wappPackageStorage;
import 'package:xprs_core/src/services/xprs/xprs_bot_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';
import 'package:xprs_server/bots/bot_host.dart';

/// The Bot API as Karma uses it: getUpdates hands out what was queued
/// (or nothing, after a short wait), sendMessage is recorded.
class FakeTelegram {
  late HttpServer server;
  final List<Map<String, Object?>> _queue = [];
  final List<(String chat, String text)> sent = [];
  int _next = 1;
  Completer<void>? _arrived;

  String get api => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      Object? result = true;
      if (path.endsWith('/getUpdates')) {
        final offset = int.tryParse(req.uri.queryParameters['offset'] ?? '') ?? 0;
        _queue.removeWhere((u) => (u['update_id'] as int) < offset);
        if (_queue.isEmpty) {
          _arrived = Completer<void>();
          await _arrived!.future.timeout(const Duration(milliseconds: 300), onTimeout: () {});
        }
        result = List.of(_queue);
      } else if (path.endsWith('/sendMessage')) {
        sent.add((req.uri.queryParameters['chat_id'] ?? '', req.uri.queryParameters['text'] ?? ''));
      }
      req.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'ok': true, 'result': result}));
      await req.response.close();
    });
  }

  /// A person writes to the bot in a private chat.
  void write(int id, String user, String text) {
    _queue.add({
      'update_id': _next++,
      'message': {
        'message_id': _next,
        'from': {'id': id, 'is_bot': false, 'first_name': 'T', 'username': user},
        'chat': {'id': id, 'type': 'private'},
        'date': 0,
        'text': text,
      },
    });
    _arrived?.complete();
    _arrived = null;
  }
}

void main() {
  final module = File('../apps/bots/karma/karma.wasm');
  final ready = Platform.environment['WASM_RUN_DART_DYNAMIC_LIBRARY'] != null &&
      module.existsSync();

  test('Karma links a Telegram account and an X1, both ways', () async {
    final root = await Directory.systemTemp.createTemp('karma-');
    final tg = FakeTelegram();
    await tg.start();
    addTearDown(() async {
      await ServerBots.instance.stop();
      XprsBots.instance.resetForTest();
      XprsBotArchive.closeAll();
      await tg.server.close(force: true);
      await root.delete(recursive: true);
    });
    final bots = XprsBots.instance;
    final aired = <XprsPacket>[];
    final me = NostrCrypto.generateKeyPair();
    var myKey = BigInt.zero;
    for (final b in HEX.decode(me.privateKeyHex)) {
      myKey = (myKey << 8) | BigInt.from(b);
    }
    final myPub = Uint8List.fromList(
        HEX.decode(NostrCrypto.derivePublicKey(me.privateKeyHex)));
    XprsBotArchive.root = () => wappPackageStorage(root.path);
    bots
      ..resetForTest()
      ..air = ((w) async => aired.add(XprsPacket.parse(w)!))
      ..keyOf = ((c) => c == 'X1OWNR' ? myPub : null)
      ..owners = (() => ['X1OWNR'])
      ..holds = null
      ..handTo = null
      ..receiptHolders = null
      ..bind = null
      ..lx = null;

    Future<void> until(bool Function() done, [String what = '']) async {
      for (var i = 0; i < 200 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(done(), isTrue, reason: 'waited for $what');
    }

    final karma = (await bots.create(nick: 'Karma', runner: kServerRunner))!;
    final a = XprsBotArchive.of(karma.callsign)!;
    a.putBuild('', module.readAsBytesSync(), const []);
    a.files.writeStringSync('kv.json',
        jsonEncode({'telegram_token': 'TEST', 'telegram_api': tg.api}));
    await bots.update(karma.callsign, on: true);
    await ServerBots.instance.start();

    var ts = 0;
    void say(String text) => bots.offer(
        xprsSign(
            XprsPacket.parse('t:message f:X1OWNR d:${karma.callsign} '
                'ts:${xprsNowTs(DateTime.now().millisecondsSinceEpoch + 1000 * ts++)} m:$text')!,
            myKey),
        bearer: 'lan');
    String lastSaid() => aired.lastWhere((p) => p.type == 'message')['m'] ?? '';

    // Started on Telegram: /link gives a code, written to Karma on XPRS.
    tg.write(777, 'tester', '/link');
    await until(() => tg.sent.isNotEmpty, 'the code on Telegram');
    final code = RegExp(r'code: ([2-9A-Z]{6})').firstMatch(tg.sent.last.$2)!.group(1)!;
    expect(tg.sent.last.$1, '777');
    say(code.toLowerCase());
    await until(() => tg.sent.any((s) => s.$2.contains('X1OWNR')), 'Linked on Telegram');
    await until(() => aired.any((p) => (p['m'] ?? '').startsWith('All set, you are connected')), 'Linked on XPRS');

    say('whoami');
    await until(() => lastSaid().contains('@tester'), 'whoami on XPRS');
    tg.write(777, 'tester', '/whoami');
    await until(() => tg.sent.last.$2.contains('linked to X1OWNR'), 'whoami on Telegram');

    // Started on XPRS: link gives the t.me link, /start <code> finishes it
    // from another Telegram account, and the first one is told.
    say('link');
    await until(() => lastSaid().contains('t.me/XPRSkarmabot?start='), 'the link on XPRS');
    final code2 = RegExp(r'start=([2-9A-Z]{6})').firstMatch(lastSaid())!.group(1)!;
    tg.write(888, 'second', '/start $code2');
    await until(() => tg.sent.any((s) => s.$1 == '888' && s.$2.contains('X1OWNR')), 'linked 888');
    expect(tg.sent.any((s) => s.$1 == '777' && s.$2.contains('no longer linked')), isTrue);
    say('whoami');
    await until(() => lastSaid().contains('@second'), 'the new link');

    // A code is used once.
    tg.write(999, 'third', '/start $code2');
    await until(() => tg.sent.any((s) => s.$1 == '999'), 'the spent code');
    expect(tg.sent.lastWhere((s) => s.$1 == '999').$2, contains('do not recognise'));

    // Unlinked from Telegram: XPRS is told.
    tg.write(888, 'second', '/unlink');
    await until(() => aired.any((p) => (p['m'] ?? '').contains('was removed')), 'unlink told on XPRS');
    say('whoami');
    await until(() => lastSaid().contains('Nothing is connected'), 'no link left');
  }, skip: ready ? false : 'needs WASM_RUN_DART_DYNAMIC_LIBRARY and ../apps/bots/karma/karma.wasm');
}
