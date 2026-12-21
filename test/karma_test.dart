/*
 * Karma (apps/bots/karma/karma.c) on the server host, against a fake
 * Telegram Bot API on localhost: linking a Telegram account and an X1 both
 * ways, whoami, a link replaced, unlink, each answer on Telegram a banner
 * she drew (a JPEG) in the language of whoever wrote, with what is worth
 * copying in its caption. Only the air is a list. KARMA_SHOTS=<dir> keeps
 * the banners she drew there, to look at.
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
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bot_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';
import 'package:xprs_server/bots/bot_host.dart';

/// A banner Karma sent: to whom, its caption, the picture, the buttons.
typedef Photo = ({String chat, String caption, Uint8List jpeg, String markup});

/// The Bot API as Karma uses it: getUpdates hands out what was queued
/// (or nothing, after a short wait), sendMessage and sendPhoto are
/// recorded; a photo for a chat in [refusePhotos] is refused.
class FakeTelegram {
  late HttpServer server;
  final List<Map<String, Object?>> _queue = [];
  final List<(String chat, String text)> sent = [];

  /// Of each message sent: its reply_markup ('' for none).
  final List<String> sentMarkup = [];

  /// Of each message sent: its topic and what it answers ('' for none).
  final List<({String thread, String replyTo, int id})> sentHow = [];
  final List<Photo> photos = [];
  final Set<String> refusePhotos = {};
  /// What she set up at start: method name to its parameters.
  final Map<String, Map<String, String>> setUp = {};
  int _next = 1;
  Completer<void>? _arrived;

  /// getChatMember: '<chat>/<user>' to the status Telegram gives ('left'
  /// for anybody not listed); and how often it was asked.
  final Map<String, String> members = {};
  int memberAsks = 0;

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
      } else if (path.endsWith('/setChatMenuButton') || path.endsWith('/setMyCommands')) {
        setUp[path.substring(path.lastIndexOf('/') + 1)] = req.uri.queryParameters;
      } else if (path.endsWith('/getChatMember')) {
        final q = req.uri.queryParameters;
        memberAsks++;
        result = {'status': members['${q['chat_id']}/${q['user_id']}'] ?? 'left'};
      } else if (path.endsWith('/answerCallbackQuery')) {
        answered++;
      } else if (path.endsWith('/sendMessage')) {
        final q = req.uri.queryParameters;
        sent.add((q['chat_id'] ?? '', q['text'] ?? ''));
        sentMarkup.add(q['reply_markup'] ?? '');
        final id = 9000 + sent.length;
        sentHow.add((
          thread: q['message_thread_id'] ?? '',
          replyTo: q['reply_to_message_id'] ?? '',
          id: id,
        ));
        result = {'message_id': id};
      } else if (path.endsWith('/sendPhoto')) {
        final type = req.headers.contentType;
        final body = Uint8List.fromList(
            await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b)));
        final parts = _multipart(body, type?.parameters['boundary'] ?? '');
        final chat = utf8.decode(parts['chat_id'] ?? const []);
        if (refusePhotos.contains(chat)) {
          req.response.statusCode = 400;
        } else {
          photos.add((
            chat: chat,
            caption: utf8.decode(parts['caption'] ?? const []),
            jpeg: Uint8List.fromList(parts['photo'] ?? const []),
            markup: utf8.decode(parts['reply_markup'] ?? const []),
          ));
        }
      }
      req.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'ok': true, 'result': result}));
      await req.response.close();
    });
  }

  /// The parts of a multipart/form-data body by name.
  static Map<String, List<int>> _multipart(Uint8List body, String boundary) {
    final out = <String, List<int>>{};
    final mark = utf8.encode('--$boundary');
    int find(List<int> what, int from) {
      for (var i = from; i + what.length <= body.length; i++) {
        var ok = true;
        for (var k = 0; k < what.length && ok; k++) {
          ok = body[i + k] == what[k];
        }
        if (ok) return i;
      }
      return -1;
    }

    var at = find(mark, 0);
    while (at >= 0) {
      final head = at + mark.length + 2;
      final blank = find(utf8.encode('\r\n\r\n'), head);
      final next = find(mark, head);
      if (blank < 0 || next < 0) break;
      final headers = utf8.decode(body.sublist(head, blank));
      final name = RegExp(r'name="([^"]+)"').firstMatch(headers)?.group(1);
      if (name != null) out[name] = body.sublist(blank + 4, next - 2);
      at = next;
    }
    return out;
  }

  /// A person writes to the bot in a private chat, their Telegram set to
  /// [lang].
  void write(int id, String user, String text, {String lang = 'en'}) {
    _queue.add({
      'update_id': _next++,
      'message': {
        'message_id': _next,
        'from': {
          'id': id,
          'is_bot': false,
          'first_name': 'T',
          'username': user,
          'language_code': lang,
        },
        'chat': {'id': id, 'type': 'private'},
        'date': 0,
        'text': text,
      },
    });
    _arrived?.complete();
    _arrived = null;
  }

  /// A person taps a button under a message of hers in their private
  /// chat: Telegram hands her the button's data.
  void tap(int id, String data, {String lang = 'en'}) => _push({
        'callback_query': {
          'id': 'q$_next',
          'from': {'id': id, 'is_bot': false, 'first_name': 'T', 'language_code': lang},
          'message': {
            'message_id': 1,
            'chat': {'id': id, 'type': 'private'},
          },
          'data': data,
        },
      });

  /// How many taps she answered (answerCallbackQuery).
  int answered = 0;

  void _push(Map<String, Object?> update) {
    _queue.add({'update_id': _next++, ...update});
    _arrived?.complete();
    _arrived = null;
  }

  /// The bot was made a member (or admin) of group chat [chat].
  void addedTo(int chat, String title,
          {String type = 'supergroup', String status = 'administrator'}) =>
      _push({
        'my_chat_member': {
          'chat': {'id': chat, 'type': type, 'title': title},
          'new_chat_member': {'status': status},
        },
      });

  /// Topic [thread] named [name] opened in group chat [chat]: the service
  /// message that opens it, its id the topic's.
  void topicOpened(int chat, String title, int thread, String name) => _push({
        'message': {
          'message_id': thread,
          'from': {'id': 7, 'is_bot': false, 'first_name': 'Admin'},
          'chat': {'id': chat, 'type': 'supergroup', 'title': title, 'is_forum': true},
          'date': 1797666600,
          'message_thread_id': thread,
          'is_topic_message': true,
          'forum_topic_created': {'name': name, 'icon_color': 7322096},
        },
      });

  /// Somebody writes in group chat [chat]: the message's id. [replyTo]
  /// answers a message (written by a bot when [replyToBot]); [topic] is
  /// a topic of a group split into topics, named [topicName].
  int writeIn(int chat, String title, int id, String first, String text,
      {String type = 'supergroup',
      int? replyTo,
      bool replyToBot = false,
      int? topic,
      String topicName = ''}) {
    final mid = _next;
    _push({
      'message': {
        'message_id': mid,
        'from': {'id': id, 'is_bot': false, 'first_name': first},
        'chat': {'id': chat, 'type': type, 'title': title},
        'date': 1797666600,
        'text': text,
        if (topic != null) 'is_topic_message': true,
        if (topic != null) 'message_thread_id': topic,
        if (replyTo != null)
          'reply_to_message': {
            'message_id': replyTo,
            'from': {'id': replyToBot ? 1 : 7, 'is_bot': replyToBot},
          }
        else if (topic != null)
          'reply_to_message': {
            'message_id': topic,
            'forum_topic_created': {'name': topicName},
          },
      },
    });
    return mid;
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
    if (Platform.environment['KARMA_LOG'] != null) {
      LogService.instance.onLine = (l) => print('LOG $l');
    }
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

    final shots = Platform.environment['KARMA_SHOTS'];
    var shot = 0;
    Future<Photo> photoTo(String chat, String what) async {
      final before = tg.photos.where((p) => p.chat == chat).length;
      await until(() => tg.photos.where((p) => p.chat == chat).length > before, what);
      final p = tg.photos.lastWhere((p) => p.chat == chat);
      expect(p.jpeg.sublist(0, 3), [0xFF, 0xD8, 0xFF], reason: 'a JPEG');
      expect(p.jpeg.length, greaterThan(20000), reason: 'a drawn banner');
      if (shots != null) {
        File('$shots/${(++shot).toString().padLeft(2, '0')}-$what.jpg'.replaceAll(' ', '-'))
            .writeAsBytesSync(p.jpeg);
      }
      return p;
    }

    // At start: her menu button opens the map, her commands are listed.
    const map = 'https://hub1.xprs.dev/map/';
    await until(() => tg.setUp.length == 2, 'menu button and commands');
    final menu = jsonDecode(tg.setUp['setChatMenuButton']!['menu_button']!);
    expect(menu, {'type': 'web_app', 'text': 'Map', 'web_app': {'url': map}});
    final commands = jsonDecode(tg.setUp['setMyCommands']!['commands']!) as List;
    expect(commands.map((c) => c['command']), ['map', 'link', 'whoami', 'unlink', 'games']);

    // Hello, in the language of whoever writes, with the map under it.
    var p = photoTo('777', 'hello');
    tg.write(777, 'tester', '/start');
    var hello = await p;
    expect(hello.caption, contains('<code>${karma.callsign}</code>'));
    expect(hello.caption, startsWith('/map '));
    expect(jsonDecode(hello.markup), {
      'inline_keyboard': [
        [
          {'text': 'Open the map', 'web_app': {'url': map}}
        ]
      ]
    });
    p = photoTo('555', 'hello pt');
    tg.write(555, 'luso', 'ola', lang: 'pt-br');
    hello = await p;
    expect(hello.caption, contains('No XPRS sou'));
    expect(hello.markup, contains('Abrir o mapa'));

    // The map: on Telegram a banner with the button, on XPRS the address.
    p = photoTo('777', 'map');
    tg.write(777, 'tester', '/map');
    final shown = await p;
    expect(shown.caption, isEmpty);
    expect(jsonDecode(shown.markup)['inline_keyboard'][0][0]['web_app']['url'], map);
    say('/map');
    await until(() => lastSaid().contains(map), 'the map on XPRS');
    expect(lastSaid(), isNot(contains("'")));

    // Started on Telegram: /link gives a code, written to Karma on XPRS.
    p = photoTo('777', 'code');
    tg.write(777, 'tester', '/link');
    final coded = await p;
    expect(coded.markup, isEmpty, reason: 'only the introduction and the map have a button');
    final code = RegExp(r'<code>/link ([2-9A-Z]{6})</code>').firstMatch(coded.caption)!.group(1)!;
    p = photoTo('777', 'linked');
    say('/link ${code.toLowerCase()}');
    expect((await p).caption, '<code>X1OWNR</code>');
    await until(() => aired.any((p) => (p['m'] ?? '').startsWith('All set, you are connected')), 'Linked on XPRS');

    say('/whoami');
    await until(() => lastSaid().contains('@tester'), 'whoami on XPRS');
    p = photoTo('777', 'whoami');
    tg.write(777, 'tester', '/whoami');
    expect((await p).caption, '<code>X1OWNR</code>');

    // Started on XPRS: link gives the t.me link, /start <code> finishes it
    // from another Telegram account, and the first one is told.
    // A word without its slash is not a command: she answers with her help.
    say('link');
    await until(() => lastSaid().contains('send /link'), 'help for a bare word');
    say('/link');
    await until(() => lastSaid().contains('t.me/XPRSkarmabot?start='), 'the link on XPRS');
    final code2 = RegExp(r'start=([2-9A-Z]{6})').firstMatch(lastSaid())!.group(1)!;
    final moved = photoTo('777', 'moved');
    p = photoTo('888', 'linked second');
    tg.write(888, 'second', '/start $code2', lang: 'de');
    expect((await p).caption, '<code>X1OWNR</code>');
    expect((await moved).caption, isEmpty);
    say('/whoami');
    await until(() => lastSaid().contains('@second'), 'the new link');

    // A code is used once.
    p = photoTo('999', 'bad code');
    tg.write(999, 'third', '/start $code2', lang: 'fr');
    expect((await p).caption, isEmpty);

    // A picture Telegram refuses: the same words go as a message.
    tg.refusePhotos.add('444');
    tg.write(444, 'fourth', '/whoami', lang: 'es');
    await until(() => tg.sent.any((s) => s.$1 == '444'), 'the words instead');
    expect(tg.sent.lastWhere((s) => s.$1 == '444').$2, contains('Esta cuenta'));

    // Unlinked from Telegram: XPRS is told.
    p = photoTo('888', 'unlinked');
    tg.write(888, 'second', '/unlink', lang: 'de');
    await p;
    await until(() => aired.any((p) => (p['m'] ?? '').contains('was removed')), 'unlink told on XPRS');
    say('/whoami');
    await until(() => lastSaid().contains('Nothing is connected'), 'no link left');
  }, skip: ready ? false : 'needs WASM_RUN_DART_DYNAMIC_LIBRARY and ../apps/bots/karma/karma.wasm');

  test('Karma bridges a Telegram group and its XPRS group, both ways', () async {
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
    if (Platform.environment['KARMA_LOG'] != null) {
      LogService.instance.onLine = (l) => print('LOG $l');
    }
    final bots = XprsBots.instance;
    final carried = <XprsPacket>[];
    final aired = <XprsPacket>[];
    final me = NostrCrypto.generateKeyPair();
    var myKey = BigInt.zero;
    for (final b in HEX.decode(me.privateKeyHex)) {
      myKey = (myKey << 8) | BigInt.from(b);
    }
    final myPub = Uint8List.fromList(
        HEX.decode(NostrCrypto.derivePublicKey(me.privateKeyHex)));
    XprsBotArchive.root = () => wappPackageStorage(root.path);
    XprsGroups.instance.clear();
    // What she carries is kept here (12): a reply names the copy held.
    XprsArchive.instance.init('${root.path}/archive.zx');
    addTearDown(XprsArchive.instance.close);
    bots
      ..resetForTest()
      ..air = ((w) async => aired.add(XprsPacket.parse(w)!))
      ..airAsIs = ((w) async => carried.add(XprsPacket.parse(w)!))
      ..keyOf = ((c) => c == 'X1ANA0' ? myPub : null)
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
    await until(() => tg.setUp.length == 2, 'her start');

    // Added to a group: she founds its X5, states the Telegram group, and
    // says so there.
    const chat = -1006022650135;
    tg.addedTo(chat, 'Bridge test');
    await until(() => tg.sent.any((s) => s.$1 == '$chat'), 'her hello in the group');
    final x5 = RegExp(r'<b>(X5[0-9A-Z]+)</b>')
        .firstMatch(tg.sent.lastWhere((s) => s.$1 == '$chat').$2)!
        .group(1)!;
    expect(XprsGroups.instance.statingGroup('telegram', 'TG6022650135H'), x5);
    expect(tg.sent.last.$2, isNot(contains("'")));

    // Telegram to XPRS: the words of TG<id>, carried by her, and the name.
    final firstId = tg.writeIn(
        chat, 'Bridge test', 512345678, 'Ana Silva', 'the field test\nstarts at nine');
    await until(() => carried.any((p) => p.type == 'message'), 'the words carried in');
    final w = carried.firstWhere((p) => p.type == 'message');
    expect(w['f'], 'TG512345678');
    expect(w['d'], x5);
    expect(w['via'], karma.callsign);
    expect(w['m'], 'the field test\u2028starts at nine', reason: 'XPRS lines (7.6)');
    expect(w.has('sig'), isFalse);
    // Telegram's own id and time of it: a person's own session writes the
    // same packet for it (XprsTelegram.packetFor with x5).
    expect(w['zmid'], matches(RegExp(r'^6022650135-[0-9]+$')));
    expect(w['ts'], '2026-12-19_07:50:00');
    final n = carried.firstWhere((p) => p.type == 'identity');
    expect(n['f'], 'TG512345678');
    expect(n['nick'], 'Ana-Silva');

    // XPRS to Telegram: a post in the X5, said in the group.
    final before = tg.sent.length;
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'a1b2c3', 'type': 'message', 'call': 'X1ANA0', 'to': '#$x5',
      'content': 'see you there <3', 'title': '#$x5',
    }));
    await until(() => tg.sent.length > before, 'the post on Telegram');
    expect(tg.sent.last, ('$chat', '<b>X1ANA0</b>: see you there &lt;3'));

    // Her owner's posts too: a bridge carries everybody's words.
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'b2c3d4', 'type': 'message', 'call': 'X1OWNR', 'to': '#$x5',
      'content': 'me too', 'title': '#$x5',
    }));
    await until(() => tg.sent.length > before + 1, 'the owner post on Telegram');
    expect(tg.sent.last, ('$chat', '<b>X1OWNR</b>: me too'));

    // A reply on Telegram names what it answers as every carrier does: the
    // copy of a Telegram message held here, or the XPRS message she put
    // there.
    tg.writeIn(chat, 'Bridge test', 512345679, 'Rui', 'agreed', replyTo: firstId);
    await until(() => carried.any((p) => p['m'] == 'agreed'), 'the reply carried');
    expect(carried.lastWhere((p) => p['m'] == 'agreed')['r'], xprsIdentifier(w));
    await until(() => tg.sentHow.length >= before + 2, 'Telegram named her post');
    final hers = tg.sentHow[before].id;
    tg.writeIn(chat, 'Bridge test', 512345679, 'Rui', 'nice one',
        replyTo: hers, replyToBot: true);
    await until(() => carried.any((p) => p['m'] == 'nice one'), 'the reply to her carried');
    expect(carried.lastWhere((p) => p['m'] == 'nice one')['r'], 'a1b2c3');

    // And an answer on XPRS to her post is an answer on Telegram.
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'c3d4e5', 'type': 'message', 'call': 'X1ANA0', 'to': '#$x5',
      'content': 'yes', 'title': '#$x5',
      'packet': {'f': 'X1ANA0', 'm': 'yes', 'r': 'a1b2c3'},
    }));
    await until(() => tg.sent.length > before + 2, 'the XPRS answer on Telegram');
    expect(tg.sentHow.last.replyTo, '$hers');
    // So is an answer to words carried from Telegram.
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'c3d4e6', 'type': 'message', 'call': 'X1ANA0', 'to': '#$x5',
      'content': 'nine is fine', 'title': '#$x5',
      'packet': {'f': 'X1ANA0', 'm': 'nine is fine', 'r': xprsIdentifier(w)},
    }));
    await until(() => tg.sent.length > before + 3, 'the answer to Telegram words');
    expect(tg.sentHow.last.replyTo, '$firstId');
    // Handed again (the server replays a group when it starts): said once.
    final onceBefore = tg.sent.length;
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'c3d4e6', 'type': 'message', 'call': 'X1ANA0', 'to': '#$x5',
      'content': 'nine is fine', 'title': '#$x5',
      'packet': {'f': 'X1ANA0', 'm': 'nine is fine', 'r': xprsIdentifier(w)},
    }));
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'c3d4e7', 'type': 'message', 'call': 'X1ANA0', 'to': '#$x5',
      'content': 'and a new one', 'title': '#$x5',
    }));
    await until(() => tg.sent.length > onceBefore, 'the new post on Telegram');
    expect(tg.sent.sublist(onceBefore).map((e) => e.$2),
        ['<b>X1ANA0</b>: and a new one']);

    // A topic is a folder of the X5: made on its first words, named as
    // the topic, stating it; what is said in the folder goes to the topic.
    tg.writeIn(chat, 'Bridge test', 512345678, 'Ana Silva', 'antenna tuned',
        topic: 57, topicName: 'Antennas');
    await until(() => carried.any((p) => p['m'] == 'antenna tuned'), 'the topic words');
    final inTopic = carried.lastWhere((p) => p['m'] == 'antenna tuned');
    final folder = XprsGroups.instance.statingGroup('telegram', 'TG6022650135H57');
    expect(folder, isNotNull);
    expect(folder, isNot(x5));
    expect(inTopic['d'], folder);
    expect(inTopic.has('r'), isFalse, reason: 'the topic start is nobody s words');
    await until(() => XprsGroups.instance.nickOf(folder!) == 'Antennas', 'the folder named');
    final sentBefore = tg.sent.length;
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'f6a7b8', 'type': 'message', 'call': 'X1ANA0', 'to': '#$folder',
      'content': 'great', 'title': '#$folder',
    }));
    await until(() => tg.sent.length > sentBefore, 'the folder post on Telegram');
    expect(tg.sent.last, ('$chat', '<b>X1ANA0</b>: great'));
    expect(tg.sentHow.last.thread, '57');

    // Unsigned, anybody could be writing in that callsign: refused.
    bots.offer(
        XprsPacket.parse('t:message f:X1EVE0 d:${karma.callsign} '
            'ts:${xprsNowTs(DateTime.now().millisecondsSinceEpoch)} m:/join $x5')!,
        bearer: 'lan');
    await until(() => aired.any((p) => (p['m'] ?? '').startsWith('I could not check')), 'unsigned /join refused');
    expect(XprsGroups.instance.rosterOf(x5).roles['X1EVE0'], isNull);

    // On XPRS, /join asks her into the group: she invites the sender.
    bots.offer(
        xprsSign(
            XprsPacket.parse('t:message f:X1ANA0 d:${karma.callsign} '
                'ts:${xprsNowTs(DateTime.now().millisecondsSinceEpoch)} m:/join ${x5.toLowerCase()}')!,
            myKey),
        bearer: 'lan');
    await until(() => aired.any((p) => (p['m'] ?? '').startsWith('Done, I invited you')), '/join answered');

    // What she carried in does not go back.
    final settled = tg.sent.length;
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'd4e5f6', 'type': 'message', 'from': 'TG512345678', 'to': '#$x5',
      'packet': {'f': 'TG512345678', 'm': 'the field test', 'via': karma.callsign},
    }));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(tg.sent.length, settled);

    // Removed from the group: she can say nothing there, so she bridges
    // nothing. Added again, the same X5 comes back.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    tg.addedTo(chat, 'Bridge test', status: 'kicked');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    WappEventBroker.instance.publish('test', 'xprs.message', jsonEncode({
      'id': 'e5f6a7', 'type': 'message', 'call': 'X1ANA0', 'to': '#$x5',
      'content': 'anyone there?', 'title': '#$x5',
    }));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(tg.sent.length, settled);
    // And the X5 no longer states the group: nothing folds into it, people
    // there write with their own accounts.
    expect(XprsGroups.instance.statingGroup('telegram', 'TG6022650135H'), isNull);
    // A statement is dated to the second: the next one a second later.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    tg.addedTo(chat, 'Bridge test', status: 'member');
    await until(() => tg.sent.length > settled, 'her hello again');
    expect(tg.sent.last.$2, contains('<b>$x5</b>'));
    expect(XprsGroups.instance.statingGroup('telegram', 'TG6022650135H'), x5);

    // A topic opened on Telegram: its folder at once, before anybody
    // writes in it.
    tg.topicOpened(chat, 'Bridge test', 88, 'Logistics');
    await until(
        () => XprsGroups.instance.statingGroup('telegram', 'TG6022650135H88') != null,
        'the folder of a new topic');
    final logistics = XprsGroups.instance.statingGroup('telegram', 'TG6022650135H88')!;
    await until(() => XprsGroups.instance.nickOf(logistics) == 'Logistics', 'named');

    // The topics that were there before her: Telegram lists them to a
    // person, never to a bot, so the app of somebody in the group says each
    // one (cmd:ztopic). Anybody may command her now; she checks.
    await bots.update(karma.callsign, allow: 'all');
    var later = 0;
    Future<XprsPacket> ztopic(String arg, String name, {bool signed = true}) async {
      final p = XprsPacket.parse('t:command f:X1ANA0 d:${karma.callsign} '
          'ts:${xprsNowTs(DateTime.now().millisecondsSinceEpoch + 1000 * later++)} '
          'cmd:ztopic arg:$arg m:$name')!;
      final before = aired.length;
      bots.offer(signed ? xprsSign(p, myKey) : p, bearer: 'lan');
      await until(() => aired.skip(before).any((q) => q.type == 'result'), 'the answer to $arg');
      return aired.skip(before).firstWhere((q) => q.type == 'result');
    }

    // Not linked with her: nobody can say which Telegram account it is.
    final unlinked = await ztopic('TG6022650135H90', 'Repairs');
    expect(unlinked['code'], '403', reason: unlinked['m']);
    a.db.execute("INSERT INTO links(tg, tguser, x1, since) VALUES('512345678', 'ana', 'X1ANA0', '0')");
    // A group she does not bridge, General (the group itself), nonsense.
    expect((await ztopic('TG999H90', 'Repairs'))['code'], '404');
    expect((await ztopic('TG6022650135H1', 'General'))['code'], '400');
    expect((await ztopic('TG6022650135H9x', 'Repairs'))['code'], '400');
    // Linked, but Telegram says the account is not in the group: no folder.
    var asks = tg.memberAsks;
    expect((await ztopic('TG6022650135H90', 'Repairs'))['code'], '200');
    await until(() => tg.memberAsks > asks, 'Telegram asked');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(XprsGroups.instance.statingGroup('telegram', 'TG6022650135H90'), isNull);
    // In the group: the folder, named as the topic.
    tg.members['$chat/512345678'] = 'member';
    expect((await ztopic('TG6022650135H91', 'Bulletins and news'))['code'], '200');
    await until(
        () => XprsGroups.instance.statingGroup('telegram', 'TG6022650135H91') != null,
        'the folder of an old topic');
    final old = XprsGroups.instance.statingGroup('telegram', 'TG6022650135H91')!;
    await until(() => XprsGroups.instance.nickOf(old) == 'Bulletins_and_news',
        'named (a space is _ in a group nick, 10.1)');
    // Said again (another member, a restart): nothing new is made.
    asks = tg.memberAsks;
    final again = await ztopic('TG6022650135H91', 'Bulletins and news');
    expect(again['code'], '200');
    expect(again['m'], contains('already'));
    expect(tg.memberAsks, asks);
    expect(XprsGroups.instance.statingGroup('telegram', 'TG6022650135H91'), old);
    // Words written in that topic later go into the same folder.
    tg.writeIn(chat, 'Bridge test', 512345678, 'Ana Silva', 'first bulletin',
        topic: 91, topicName: 'Bulletins and news');
    await until(() => carried.any((q) => q['m'] == 'first bulletin'), 'words in the old topic');
    expect(carried.lastWhere((q) => q['m'] == 'first bulletin')['d'], old);

    // On Telegram, in her private chat: the topics from an account Telegram
    // says is in the group, one a line; General is the group itself.
    String said(int to) => tg.sent.lastWhere((x) => x.$1 == '$to').$2;
    tg.members['$chat/600700800'] = 'member';
    tg.write(600700800, 'bea', '/ztopics $chat\n120 Field day\n121 Repairs and parts\n1 General');
    await until(() => tg.sent.any((x) => x.$1 == '600700800'), 'her answer');
    expect(said(600700800), 'Done: 2 folders made.');
    final repairs = XprsGroups.instance.statingGroup('telegram', 'TG6022650135H121');
    expect(XprsGroups.instance.statingGroup('telegram', 'TG6022650135H120'), isNotNull);
    expect(repairs, isNotNull);
    await until(() => XprsGroups.instance.nickOf(repairs!) == 'Repairs_and_parts', 'named');
    expect(XprsGroups.instance.statingGroup('telegram', 'TG6022650135H1'), isNull);
    // Somebody not in the group: nothing is made.
    tg.write(700800900, 'eve', '/ztopics $chat\n130 Free stuff');
    await until(() => tg.sent.any((x) => x.$1 == '700800900'), 'her answer to a stranger');
    expect(said(700800900), contains('not in that group'));
    expect(XprsGroups.instance.statingGroup('telegram', 'TG6022650135H130'), isNull);
    // A group she does not bridge.
    tg.write(600700800, 'bea', '/ztopics -100999\n5 Other');
    await until(() => said(600700800).contains('do not bridge'), 'not bridged');
  }, skip: ready ? false : 'needs WASM_RUN_DART_DYNAMIC_LIBRARY and ../apps/bots/karma/karma.wasm');

  test('Karma plays Guess the number, on Telegram and on XPRS', () async {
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
    await until(() => tg.setUp.length == 2, 'her start');

    // One line written on Telegram, and what she answered: words, buttons.
    Future<(String, String)> ask(String text, {int id = 321, String lang = 'en'}) async {
      final before = tg.sent.length;
      if (text.startsWith('tap:')) {
        tg.tap(id, text.substring(4), lang: lang);
      } else {
        tg.write(id, 'player', text, lang: lang);
      }
      await until(() => tg.sent.length > before, 'an answer to "$text"');
      expect(tg.sent.last.$1, '$id');
      return (tg.sent.last.$2, tg.sentMarkup.last);
    }

    // /games: the list as keyboard buttons.
    var (said, markup) = await ask('/games');
    expect(said, contains('Pick a game'));
    expect(jsonDecode(markup)['inline_keyboard'][0][0], {'text': 'Guess the number', 'callback_data': '/play guess'});

    // A tap on the button starts a round, and the tap is answered.
    (said, markup) = await ask('tap:/play guess');
    expect(said, contains('5 guesses'));
    expect(markup, isEmpty);
    expect(tg.answered, 1);

    // What is no guess costs nothing.
    (said, _) = await ask('fifty');
    expect(said, 'Send me a number from 1 to 100.');
    (said, _) = await ask('150');
    expect(said, 'Send me a number from 1 to 100.');

    // Halving: each answer narrows it, a guess outside what she ruled out
    // costs nothing, and five guesses end the round either way.
    var won = 0, lost = 0;
    for (var round = 0; round < 40 && (won == 0 || lost == 0); round += 1) {
      if (round > 0) {
        (said, _) = await ask('tap:/play guess');
        expect(said, contains('5 guesses'));
      }
      var lo = 1, hi = 100;
      for (var g = 1; g <= 5; g += 1) {
        final n = (lo + hi) ~/ 2;
        (said, markup) = await ask('$n');
        if (said.startsWith('Higher!')) {
          lo = n + 1;
        } else if (said.startsWith('Lower!')) {
          hi = n - 1;
        } else if (said.startsWith('Yes, it was $n!') || said.startsWith('Wow, $n at the first try')) {
          won += 1;
          expect(said, g == 1 ? contains('first try') : contains('in $g guesses'));
          expect(jsonDecode(markup)['inline_keyboard'][0][0], {'text': 'Guess the number', 'callback_data': '/play guess'});
          break;
        } else {
          expect(g, 5, reason: 'only the fifth wrong guess ends it: $said');
          final m = RegExp(r'^Out of guesses! The number was (\d+)\.').firstMatch(said)!;
          final secret = int.parse(m.group(1)!);
          expect(secret, isNot(n));
          expect(secret >= lo && secret <= hi, isTrue, reason: 'her answers were true');
          expect(jsonDecode(markup)['inline_keyboard'][0][0], {'text': 'Guess the number', 'callback_data': '/play guess'});
          lost += 1;
          break;
        }
        expect(said, g == 4 ? contains('Last guess') : contains('${5 - g} guesses left'));
        if (g == 1 && round == 0) {
          final out = lo > 1 ? lo - 1 : hi + 1;
          (said, _) = await ask('$out');
          expect(said, 'It is between $lo and $hi, remember? Try a number in there.');
        }
      }
    }
    expect(won, greaterThan(0), reason: 'halving wins about one round in three');
    expect(lost, greaterThan(0));

    // /stop ends a round and tells the number.
    await ask('Guess the number');
    (said, markup) = await ask('/stop');
    expect(said, matches(RegExp(r'The number was \d+\.')));
    expect(markup, isEmpty);

    // Another command in a round ends it and runs as usual: a number
    // after it is no guess any more. (Typing the name of a game starts it.)
    (said, _) = await ask('Guess the number');
    expect(said, contains('5 guesses'));
    final photos = tg.photos.length;
    tg.write(321, 'player', '/map');
    await until(() => tg.photos.length > photos, 'the map banner');
    final sent = tg.sent.length;
    tg.write(321, 'player', '42');
    await until(() => tg.photos.length > photos + 1, 'her hello, not a guess');
    expect(tg.sent.length, sent);

    // In the language of whoever plays.
    (said, markup) = await ask('/games', id: 654, lang: 'de');
    expect(jsonDecode(markup)['inline_keyboard'][0][0]['text'], 'Errate die Zahl');
    (said, _) = await ask('tap:/play guess', id: 654, lang: 'de');
    expect(said, contains('5 Versuche'));

    // On XPRS: the same game in words.
    var ts = 0;
    String lastSaid() => aired.lastWhere((p) => p.type == 'message')['m'] ?? '';
    Future<String> say(String text) async {
      final before = aired.where((p) => p.type == 'message').length;
      await bots.offer(
          xprsSign(
              XprsPacket.parse('t:message f:X1OWNR d:${karma.callsign} '
                  'ts:${xprsNowTs(DateTime.now().millisecondsSinceEpoch + 1000 * ts)} m:$text')!,
              myKey),
          bearer: 'lan');
      ts += 1;
      await until(() => aired.where((p) => p.type == 'message').length > before, 'XPRS answer to $text');
      return lastSaid();
    }

    expect(await say('/games'), contains('Send 1 for Guess the number'));
    expect(await say('1'), contains('5 guesses'));
    expect(await say('50'), matches(RegExp(r'^(Higher!|Lower!|Wow, 50)')));
    expect(await say('/stop'), matches(RegExp(r'The number was \d+\.')));
    // A round to its end, then "1" plays again.
    expect(await say('/games'), contains('Send 1'));
    expect(await say('1'), contains('Send /stop to quit.'));
    var lo = 1, hi = 100, end = '';
    for (var g = 1; g <= 5 && end.isEmpty; g += 1) {
      final n = (lo + hi) ~/ 2;
      final a = await say('$n');
      if (a.startsWith('Higher!')) {
        lo = n + 1;
      } else if (a.startsWith('Lower!')) {
        hi = n - 1;
      } else {
        end = a;
      }
    }
    expect(end, endsWith('Send 1 to play again.'));
    expect(await say('1'), contains('5 guesses'));
    expect(await say('/stop'), matches(RegExp(r'The number was \d+\.')));
    expect(await say('/help'), contains('/games'));
    expect(aired.where((p) => p.type == 'message').every((p) => !(p['m'] ?? '').contains("'")), isTrue);
  }, skip: ready ? false : 'needs WASM_RUN_DART_DYNAMIC_LIBRARY and ../apps/bots/karma/karma.wasm');
}
