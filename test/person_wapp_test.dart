/// The Chat of the app, unchanged, used from a terminal on a server by two
/// people at once: what one says the other reads, and nobody reads more.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';
import 'package:xprs_core/src/services/people/xprs_notices.dart';
import 'package:xprs_core/src/services/people/xprs_persons.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';
import 'package:xprs_core/src/services/station/station_browse.dart';
import 'package:xprs_core/src/services/station/station_guest.dart';
import 'package:xprs_core/src/services/terminal/term_line.dart';
import 'package:xprs_core/src/services/terminal/term_shell.dart';
import 'package:xprs_core/src/services/terminal/xprs_home.dart';
import 'package:xprs_core/src/services/terminal/xprs_users.dart';
import 'package:xprs_core/src/services/wapps/text/text_wapp.dart';
import 'package:xprs_core/src/services/terminal/terminal_stats.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_index.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;
import 'package:xprs_server/wapps/embedded_wapps.dart';
import 'package:wapp_host/wapp_host.dart';
import 'package:xprs_server/wapps/person_kv.dart';
import 'package:xprs_server/wapps/person_wapp.dart';
import 'package:xprs_server/watch/incidents.dart';

import 'support/module_host.dart';

class Person {
  Person() {
    final k = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    call = k.callsign;
    key = BigInt.parse(NostrCrypto.decodeNsec(k.nsec), radix: 16);
    pub = Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(k.npub)));
  }
  late final String call;
  late final BigInt key;
  late final Uint8List pub;
}

/// A person at a terminal: types lines, reads what came out since.
class Desk {
  Desk(this.who, WebChatApi api, {int Function()? nowMs, TextWappShelf? shelf}) {
    me = XprsPerson(who.call, who.key, api: api, nowMs: nowMs);
    home = XprsHome(me, ServerWapps.instance.offers, shelf: shelf);
    home.sh = TermShell(
        user: who.call,
        host: 'x3test',
        tree: home,
        out: _out.write,
        exit: () {},
        entered: home.entered);
    home.start();
    home.sh.line.start();
  }
  final Person who;
  late final XprsPerson me;
  late final XprsHome home;
  final _out = StringBuffer();

  final _all = StringBuffer();
  String get seenAll {
    seen;
    return '$_all';
  }

  final raw = StringBuffer();
  void forget() {
    seen;
    _all.clear();
  }

  String get seen {
    raw.write(_out);
    final s = '$_out'.replaceAll(RegExp(r'\x1b\[[0-9;]*[A-Za-z]'), '');
    _out.clear();
    _all.write(s);
    return s;
  }

  Future<TermCompletion> tab(String s) async =>
      (await home.sh.completeAt(s, s.length))!;

  Future<String> type(String line) async {
    seen;
    await home.sh.run(line);
    await settle();
    return seen;
  }
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

Future<void> soon(bool Function() ok, String what) async {
  for (var i = 0; i < 200 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  expect(ok(), isTrue, reason: what);
}

void main() {
  setUpAll(useModuleHost);
  const this_ = 'a wapp';
  late Person anna, ben, eve;
  late WebChatApi api;
  late List<String> aired;
  late Desk a, b;
  late Directory dir;
  var clock = 0;
  void Function()? whileSaid;

  setUp(() {
    XprsPerson.debugForgetPace();
    clock = DateTime.now().millisecondsSinceEpoch;
    anna = Person();
    ben = Person();
    eve = Person();
    aired = [];
    dir = Directory.systemTemp.createTempSync('person_wapp_');
    XprsArchive.instance.init('${dir.path}/archive.zx');
    ServerWapps.instance
      ..folder = Directory('${dir.path}/wapps')
      ..supply();
    XprsArchive.instance.keyResolver = (c) => {
          for (final p in [anna, ben, eve]) p.call: p.pub
        }[c.toUpperCase()];
    for (final p in [anna, ben, eve]) {
      RnsService.instance.recordCallsignPubkey(p.call, HEX.encode(p.pub));
    }
    // They keep their things here: nobody else is asked, and they are not told
    // that they have no archive.
    for (final p in [anna, ben, eve]) {
      XprsArchive.instance.recordMailboxDecl(xprsSign(
          XprsPacket.parse('t:mailbox f:${p.call} ts:2026-12-20_10:00:00 hold:X3TEST')!, p.key));
    }
    api = WebChatApi(
        publicRows: archivePublicRows,
        held: (_) => 0,
        receive: (w) {
          aired.add(w);
          whileSaid?.call();
          final p = XprsPacket.parse(w)!;
          // A public archive, as the receive door files it (XprsIngest).
          XprsArchive.instance.admit(p, bearer: 'internet', tier: Tier.stranger);
          XprsPersons.instance.offer(p, bearer: 'internet');
        },
        mayAir: (_) => true,
        selfCallsign: () => 'X3TEST',
        keyOf: (c) => XprsArchive.instance.keyResolver!(c),
        appPath: () => null,
        now: () => DateTime.fromMillisecondsSinceEpoch(clock));
    a = Desk(anna, api, nowMs: () => clock);
    b = Desk(ben, api, nowMs: () => clock);
  });
  tearDown(() {
    whileSaid = null;
    a.home.close();
    b.home.close();
    XprsArchive.instance.close();
    dir.deleteSync(recursive: true);
  });

  test('the modules are the ones the app ships, byte for byte', () {
    for (final n in ['chat', 'social']) {
      final app = File('../app/assets/wapps/$n.wapp');
      if (!app.existsSync()) return markTestSkipped('no app beside the server');
      List<int> wasm(List<int> zip) =>
          ZipDecoder().decodeBytes(zip).findFile('app.wasm')!.content as List<int>;
      expect(wasm(embeddedWapp(n)!), wasm(app.readAsBytesSync()), reason: n);
    }
  });

  test('its rooms are folders; one says something, the other sees it at once '
      'and answers', () async {
    expect(await a.type('ls'), allOf(contains('chat/'), contains('settings/')));
    expect(await a.type('ls chat'), allOf(contains('global/'), contains('regional/'), contains('local/'), isNot(contains(' chat'))));
    await a.type('cd chat/global');
    expect(a.home.sh.path, '/chat/global');
    await b.type('cd chat/global');
    // With `chat.more` a Chat wakes itself; the Chat of somebody else never.
    expect(WappEventBroker.instance.hasSubscriber('chat.more'), isFalse);
    b.seen;
    final said = await a.type("it is 5 o'clock, \"isn't\" it?");
    expect(said, contains("it is 5 o'clock, \"isn't\" it?"));
    final p = XprsPacket.parse(aired.last)!;
    expect(p['f'], anna.call);
    expect(xprsVerify(p, anna.pub), XprsSigState.verified);
    final live = b.seen;
    expect(live, contains("${anna.call}: it is 5 o'clock"));
    // By when it was said, found with Tab.
    final at = (await b.tab('reply ')).options.single;
    expect(at, matches(RegExp(r'^\d\d:\d\d:\d\d$')));
    expect(live, contains('$at  ${anna.call}'));
    expect(await b.type('reply $at yes'), contains('to ${anna.call} $at: yes'));
    expect(a.seen, contains('yes'));
    expect(await b.type('ls'), allOf(contains("o'clock"), contains('yes')));
    b.seen;
    final his = (await a.tab('like ')).options.last;
    await a.type('like $his');
    expect(b.seen, contains('${anna.call} likes ${ben.call}'));
  });

  test('Chat says first how to get into the main chat, and once', () async {
    final into = await a.type('cd chat');
    expect(into, startsWith('Type cd global to enter the main chat'));
    expect(into, allOf(contains('Type ls to see all chats'), isNot(contains('begin'))));
    expect('\n'.allMatches(into).length, lessThan(10), reason: 'short enough to be read');
    expect(await a.type('help'), isNot(contains('begin')));
    expect(await a.type('begin'), contains('Unknown command'));
    await a.type('cd global');
    expect(a.home.sh.path, '/chat/global');
    expect(await a.type('cd ..'), isNot(contains('Type cd global')));
  });

  test('the rats run in time: start, run, finish, result; a key goes on', () async {
    final sh = a.home.sh..color = true;
    final w = Stopwatch()..start();
    Future<int> until(Pattern words, {int most = 6000}) async {
      final from = w.elapsedMilliseconds;
      while (!a.seenAll.contains(words)) {
        if (w.elapsedMilliseconds - from > most) fail('$words did not come: ${a.seenAll}');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return w.elapsedMilliseconds;
    }

    Future<void> keys(String k) async {
      await Future<void>.delayed(const Duration(milliseconds: 260));
      sh.line.feed(Uint8List.fromList(utf8.encode(k)));
    }

    // The choice with [words] in it, by the number before it.
    Future<void> pick(String words) async {
      await until(words);
      await keys(RegExp(r'(\d)\. [^\d]*?' + RegExp.escape(words)).allMatches(a.seenAll).last[1]!);
    }

    await a.type('cd games');
    unawaited(sh.run('play dragon'));
    await until('What kind of fighter');
    await keys('1');
    await pick('The tavern');
    await pick('Rat race');
    await until('Which rat is yours');
    await keys('1');
    await until('How much gold do you put');
    await keys('10\r');
    final start = await until('The rats are at the start.');
    expect(a.seenAll, isNot(contains('The rats run!')));
    final run = await until('The rats run!');
    expect(a.seenAll, isNot(contains('The finish!')));
    final finish = await until('The finish!');
    expect(a.seenAll, isNot(contains(RegExp(r'You (get|lose) \d+ gold\.'))));
    final paid = await until(RegExp(r'You (get|lose) \d+ gold\.'));
    expect(run - start, inInclusiveRange(2300, 3500));
    expect(finish - run, inInclusiveRange(2300, 3500));
    expect(paid - finish, inInclusiveRange(1300, 2500));
    // Drawn in the same place: eleven lines and an empty one.
    expect('${a.raw}', contains('\x1b[12A\r\x1b[J'));

    // Once more, impatient: every key ends one wait and chooses nothing.
    await pick('Next race');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await keys('1');
    await until('How much gold do you put');
    a.forget();
    await keys('10\r');
    final again = await until('The rats are at the start.');
    for (final Pattern next in ['The rats run!', 'The finish!', RegExp(r'You (get|lose) \d+ gold\.')]) {
      sh.line.feed(Uint8List.fromList(utf8.encode('1')));
      await until(next);
    }
    expect(w.elapsedMilliseconds - again, lessThan(1500));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(a.seenAll, isNot(contains('Which rat is yours')), reason: 'the key that went on picked nothing');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('the statistics: who was here, how long, and who plays best', () async {
    PersonKv.instance.path = '${dir.path}/kv.zx';
    addTearDown(() => PersonKv.instance
      ..close()
      ..path = null);
    var now = DateTime.utc(2026, 12, 26, 12).millisecondsSinceEpoch;
    final st = TerminalStats.instance
      ..nowMs = (() => now)
      ..boards = wappBoards
      ..init('${dir.path}/stats.zx');
    addTearDown(() => st
      ..close()
      ..boards = (() => const [])
      ..nowMs = (() => DateTime.now().millisecondsSinceEpoch));
    void stay(Person p, int minutes, {bool leave = true}) {
      final v = st.enter(p.call);
      for (var i = 0; i < minutes; i++) {
        now += 60000;
        v.touch();
      }
      if (leave) v.end();
    }

    stay(anna, 12);
    final idle = st.enter(eve.call); // a window left open all night
    now += 9 * 3600 * 1000;
    idle.touch();
    idle.end();
    stay(ben, 3);
    final day = now ~/ 86400000;
    PersonKv.instance.keepShared('games', 'all/board/dragon',
        utf8.encode('Dragon\n${ben.call} 900 120 $day\n${anna.call} 4000 50 ${day - 1}\nrubbish\nX1!!!! 9 9 9'));
    PersonKv.instance.keepShared('games', 'all/board/rats', utf8.encode('Rats\n${ben.call} 30 30 $day'));
    a.home.sh.width = 60;
    final all = await a.type('cd stats');
    expect(all, contains('Best players today'));
    expect(all, matches(RegExp('1\\. ${ben.call} \\.+ 150 points')));
    expect(all, matches(RegExp('1\\. ${anna.call} \\.+ 12 min')));
    expect(all, isNot(contains(eve.call)), reason: 'an open window is no visit');
    expect(await a.type('ls'), allOf(contains('visitors'), contains('games'), contains('numbers')));
    final games = await a.type('cat games');
    expect(games, matches(RegExp('Dragon, best of all time\\r\\n +1\\. ${anna.call} \\.+ 4000 points')));
    expect(await a.type('cat visitors'), contains('9 hours ago'));
    expect(await a.type('cat numbers'), matches(RegExp(r'People today \.+ 2')));
    expect(await a.type('cat nothing'), contains('No such file'));
    expect(await a.type('set games 1'), contains('only for reading'));
    // The billboard at the login, without the one who reads it.
    final board = st.billboard(b.home.sh, ben.call);
    expect(board, allOf(contains(anna.call), contains('Best players today'), contains('150 points')));
    expect('\n'.allMatches(board).length, lessThan(10));
    // Off the lists, and still counted.
    expect(await b.type('ls settings'), contains('listed'));
    expect(await b.type('set settings/listed off'), contains('Saved'));
    expect(st.billboard(a.home.sh, anna.call), isNot(contains(ben.call)));
    expect(await a.type('cat games'), isNot(contains(ben.call)));
    expect(await a.type('cat numbers'), matches(RegExp(r'People today \.+ 2')));
    // Kept over a restart.
    st.init('${dir.path}/stats.zx');
    expect(st.listed(ben.call), isFalse);
    expect(st.time(5).first, (anna.call, 720));
    for (final w in [30, 40, 80]) {
      a.home.sh.width = w;
      for (final f in TerminalStats.files.keys) {
        for (final l in (await a.type('cat $f')).split('\n')) {
          expect(l.trimRight().runes.length, lessThanOrEqualTo(w), reason: '$f at $w: $l');
        }
      }
    }
  });

  test('what is shared goes to the first who takes it', () {
    PersonKv.instance.path = '${dir.path}/kv.zx';
    addTearDown(() => PersonKv.instance
      ..close()
      ..path = null);
    PersonKv.instance.keepShared('games', 'all/dragon/o.1', utf8.encode('x'));
    expect(PersonKv.instance.dropShared('games', 'all/dragon/o.1'), isTrue);
    expect(PersonKv.instance.dropShared('games', 'all/dragon/o.1'), isFalse);
    expect(PersonKv.instance.shared('games', 'all/dragon/o.1'), isNull);
  });

  test('a letter to another player: sealed, read in the post office, and the '
      'other one is told', () async {
    PersonKv.instance.path = '${dir.path}/kv.zx';
    addTearDown(() => PersonKv.instance
      ..close()
      ..path = null);
    Future<void> until(Desk d, Pattern w) async {
      for (var i = 0; i < 300 && !d.seenAll.contains(w); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(d.seenAll, contains(w));
    }

    Future<void> keys(Desk d, String k) async {
      await Future<void>.delayed(const Duration(milliseconds: 260));
      d.home.sh.line.feed(Uint8List.fromList(utf8.encode(k)));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    Future<void> pick(Desk d, String words) async {
      if (!RegExp(r'\d\. [^\d]*?' + RegExp.escape(words)).hasMatch(d.seenAll)) await keys(d, '9');
      await until(d, words);
      await keys(d, RegExp(r'(\d)\. [^\d]*?' + RegExp.escape(words)).allMatches(d.seenAll).last[1]!);
    }

    for (final d in [a, b]) {
      await d.type('cd games');
      unawaited(d.home.sh.run('play dragon'));
      await until(d, 'What kind of fighter');
      await keys(d, '1');
      if (d == b) {
        // Who comes second says who brought them, and that one gets a letter
        // the game writes, signed by the one who plays.
        await until(d, 'Who told you about this place');
        final n = aired.length;
        await keys(d, '2');
        await pick(d, anna.call);
        await until(d, '${anna.call} gets a private letter from you about this');
        final p = XprsPacket.parse(aired.skip(n).last)!;
        expect((p['f'], p['d']), (ben.call, anna.call));
        expect(p.has('x'), isTrue, reason: 'sealed');
        await keys(d, '1');
      }
      await until(d, 'You are in the town');
    }
    await until(a, 'wrote to you');
    a.forget();
    await keys(a, 'l');
    await until(a, 'Answer the letter from ${ben.call}');
    // Something said in Chat, not in the game.
    clock += 61000; // one message per minute
    expect(b.me.post({'to': anna.call, 'want': 3, 'text': 'Dragon: Lunch on Friday?'}).ok, isTrue);
    clock += 61000;
    await until(a, 'wrote to you');
    final n = aired.length;
    await pick(a, 'The post office');
    // One line for each player, and nothing of the rest of the mail.
    await until(a, RegExp(r'1\. ' + ben.call + ': I am in Greenhill now'));
    expect(a.seenAll, isNot(contains('Lunch on Friday')), reason: 'mail that is not of the game');
    a.forget();
    await keys(a, '1');
    await until(a, RegExp(r'\d\d:\d\d ' + ben.call + ': I am in Greenhill now'));
    await until(a, 'Your private letter to ${ben.call}');
    await keys(a, 'Shall we rob the camp tonight?\r');
    await until(a, 'Your letter is on its way to ${ben.call}');
    final p = XprsPacket.parse(aired.skip(n).last)!;
    expect(p['d'], ben.call);
    expect(p.has('x'), isTrue, reason: 'sealed');
    expect(aired.last, isNot(contains('rob the camp')));
    expect(p['tag'], 'game,dragon', reason: 'known by its label, not by its words');
    await until(b, 'wrote to you');
    b.forget();
    await keys(b, 'l');
    await pick(b, 'The post office');
    await until(b, RegExp(r'1\. ' + anna.call + ': Shall we rob the camp tonight'));
    a.forget();
    await keys(a, 'l');
    await until(a, '1. ${ben.call}: You: Shall we rob the camp');
    // 0 goes back one step at a time; only from the town it leaves the game.
    a.forget();
    await keys(a, '0');
    await until(a, 'You are in the town');
    await pick(a, 'The news board');
    await pick(a, 'The Hall of Heroes');
    await until(a, 'Your choice: ');
    expect(a.seenAll, isNot(contains('stats,')), reason: 'what a key does stands in the menu');
    a.forget();
    await keys(a, 'x');
    await until(a, 'Level: ');
    await until(a, 'x. Look at your character');
    a.forget();
    await keys(a, '0');
    await until(a, 'You are in the town');
    a.forget();
    await keys(a, '0');
    await until(a, 'Your game is saved');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('e-mail: the inbox is the folder, a message is gone into by its number, '
      'and the prompt says its title', () async {
    PersonKv.instance.path = '${dir.path}/kv.zx';
    addTearDown(() => PersonKv.instance
      ..close()
      ..path = null);
    Future<void> keys(String k) async {
      await Future<void>.delayed(const Duration(milliseconds: 260));
      a.home.sh.line.feed(Uint8List.fromList(utf8.encode(k)));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    var s = await a.type('cd emails');
    expect(s, allOf(contains('drafts/'), contains('There are no messages here.'), isNot(contains('inbox/'))));
    for (final t in ['First title', 'Second title']) {
      unawaited(a.home.sh.run('write bob@example.org'));
      await keys('$t\r');
      await keys('Some words\r');
      await keys('.\r');
      await keys('n');
    }
    s = await a.type('cd drafts');
    expect(s.indexOf('Second title'), greaterThan(s.indexOf('First title')));
    expect(await a.type('cd 2'), allOf(contains('First title'), contains('Some words')));
    expect(a.home.sh.prompt(), contains('/emails/drafts/First title'));
    expect(await a.type('previous'), contains('Second title'));
    expect(a.home.sh.cwd, ['emails', 'drafts', '1']);
    expect(await a.type('delete'), allOf(contains('Moved to Trash'), contains('First title')));
    expect(a.home.sh.cwd, ['emails', 'drafts']);
    expect(await a.type('cd first'), contains('Some words'));
    expect(await a.type('cd ..'), contains('First title'));
    expect(await a.type('1'), contains('Some words'));
    expect(await a.type('cd /emails/7'), contains('No such folder'));
    await a.type('cd /');
    expect(a.home.sh.prompt(), contains(':/'));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a player is named with the nickname of their profile', () async {
    PersonKv.instance.path = '${dir.path}/kv.zx'; // what the players share
    addTearDown(() => PersonKv.instance
      ..close()
      ..path = null);
    expect(await a.type('set settings/name Benny'), contains('Saved'));
    Future<void> into(Desk d) async {
      await d.type('cd /games');
      unawaited(d.home.sh.run('play dragon'));
      for (var i = 0; i < 200 && !d.seenAll.contains('What kind of fighter'); i++) {
        await settle();
      }
      for (final k in ['1', '9']) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        d.home.sh.line.feed(Uint8List.fromList(utf8.encode(k)));
      }
      await settle();
    }

    Future<void> pick(Desk d, String words) async {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final n = RegExp(r'(\d)\. [^\d]*?' + RegExp.escape(words)).allMatches(d.seenAll).last[1]!;
      d.home.sh.line.feed(Uint8List.fromList(utf8.encode(n)));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }

    await into(a);
    await into(b);
    await pick(b, 'Nobody. I found it myself');
    b.forget();
    b.home.sh.line.feed(Uint8List.fromList(utf8.encode('9')));
    await pick(b, 'The news board');
    await pick(b, 'See all players');
    expect(b.seenAll, contains('Benny (${anna.call}): level 1'));
    expect(b.seenAll, contains('. ${ben.call}: level 1'), reason: 'no nickname: the callsign alone');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('one message a minute, kept over a new login', () async {
    await a.type('cd chat/global');
    await a.type('one');
    final n = aired.length;
    expect(await a.type('two'), contains('one message per minute'));
    a.home.close();
    a = Desk(anna, api, nowMs: () => clock);
    await a.type('cd chat/global');
    expect(await a.type('two'), contains('one message per minute'));
    expect(aired, hasLength(n));
    clock += 60000;
    await a.type('two');
    expect(aired, hasLength(n + 1));
  });

  test('a module woken in the middle of a post does not stop the server',
      () async {
    // What a bot on the same server is: something said in a public room wakes
    // it from inside the call that says it. The runtime has one lock.
    final bot = await PersonWapp.open('chat', XprsPerson(eve.call, eve.key, api: api));
    addTearDown(bot.close);
    var woken = 0;
    whileSaid = () {
      woken++;
      unawaited(bot.send(const {'type': 'ready'}));
    };
    await a.type('cd chat/global');
    expect(await a.type('good morning'), contains('good morning'));
    expect(woken, 1);
    // And the person goes on: back, elsewhere, and again.
    expect(await a.type('ls'), contains('good morning'));
    await a.type('cd ..');
    expect(a.home.sh.path, '/chat');
    clock += 60000;
    await a.type('cd regional');
    expect(await a.type('and here'), contains('and here'));
    expect(woken, 2);
  });

  test('the process of a wapp dies: said, opened again where the person was, '
      'and on they go', () async {
    Incidents.init(dir.path);
    await a.type('cd chat/global');
    await b.type('cd chat/global');
    await a.type('before');
    final was = ModuleProcess.all.toList();
    expect(was, hasLength(2), reason: 'one each');
    final mine = was.firstWhere((p) => p != was.last);
    a.seen;
    Process.killPid(mine.pid, ProcessSignal.sigkill);
    for (var i = 0; i < 100 && !a.seenAll.contains('works again'); i++) {
      await settle();
    }
    expect(a.seenAll, contains('works again'));
    expect(a.home.sh.path, '/chat/global');
    clock += 60000;
    expect(await a.type('after'), contains('after'));
    // The other one noticed nothing but the words.
    expect(b.seen, allOf(contains('after'), isNot(contains('problem'))));
    final i = Incidents.last().single;
    expect(i['what'], contains('terminal chat'));
    expect(i['what'], contains('signal 9'));
  });

  test('a module that hangs is ended and started again', () async {
    Incidents.init(dir.path);
    final patience = ModuleProcess.typedPatience;
    ModuleProcess.typedPatience = const Duration(seconds: 2);
    addTearDown(() => ModuleProcess.typedPatience = patience);
    await a.type('cd chat/global');
    Process.killPid(ModuleProcess.all.single.pid, ProcessSignal.sigstop);
    // Typed into a wapp that does not answer: the line comes back.
    final t = Stopwatch()..start();
    await a.home.sh.run('is anybody there').timeout(const Duration(seconds: 10));
    expect(t.elapsed, lessThan(const Duration(seconds: 6)));
    for (var i = 0; i < 100 && !a.seenAll.contains('works again'); i++) {
      await settle();
    }
    expect(a.seenAll, contains('works again'));
    expect(Incidents.last().single['what'], contains('did not answer'));
    expect(Incidents.last().single['doing'], contains('cli.run say'));
    expect(await a.type('here I am'), contains('here I am'));
  });

  test('an idle one is asked for a sign of life', () async {
    Incidents.init(dir.path);
    final patience = ModuleProcess.patience;
    ModuleProcess.patience = const Duration(seconds: 1);
    addTearDown(() => ModuleProcess.patience = patience);
    await a.type('cd chat');
    await ModuleProcess.check();
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(Incidents.last(), isEmpty, reason: 'alive');
    Process.killPid(ModuleProcess.all.single.pid, ProcessSignal.sigstop);
    await ModuleProcess.check();
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(Incidents.last().single['doing'], 'a sign of life');
  });

  test('public groups: the most active, the largest, the growing; entered by '
      'name', () async {
    final w = xprsWeekOf(DateTime.now().millisecondsSinceEpoch);
    XprsGroupStats g(String name, {int posts = 0, int? members, int joins = 0}) {
      final s = XprsGroupStats(name)..members = members;
      for (final (k, n) in [('p', posts), ('s', posts ~/ 3 + 1), ('j', joins)]) {
        final sk = s.week(w).kinds[k] = XprsSketch();
        for (var i = 0; i < n; i++) {
          sk.add('$name$k$i');
        }
      }
      return s;
    }

    XprsGroupRanking.instance.put('X3OTHR', 'aa', {
      '#PORTUGAL': g('#PORTUGAL', posts: 90),
      '#PORTO': g('#PORTO', posts: 12),
    });
    addTearDown(XprsGroupRanking.instance.debugReset);
    await a.type('cd chat');
    final top = await a.type('groups');
    expect(top, contains('Most active public groups'));
    expect(top.indexOf('PORTUGAL'), lessThan(top.indexOf('PORTO ')));
    expect(top, matches(RegExp(r'PORTUGAL\s+~\d+ posts / \d+ people')));
    expect(await a.type('groups growing'), contains('No public group'));
    expect(await a.type('groups what'), contains('groups members'));
    expect(await a.type('open nowhere'), contains('No group is known'));
    await a.type('open #portugal');
    expect(a.home.sh.path, '/chat/#PORTUGAL');
    expect(await a.type('hello group'), contains('hello group'));
    expect(XprsPacket.parse(aired.last)!['d'], 'PORTUGAL');
    // Ben finds it too, goes in and reads.
    await b.type('cd chat');
    final into = await b.type('open #PORTUGAL');
    expect(into, contains('hello group'));
    expect('hello group'.allMatches(into).length, 1, reason: 'history is not news as well');
    // Anna comes back another time: her own words are there too.
    a.home.close();
    a = Desk(anna, api, nowMs: () => clock);
    await a.type('cd chat');
    expect(await a.type('open #portugal'), contains('hello group'));
    expect(b.home.sh.path, '/chat/#PORTUGAL');
    // Lost and opened again: in the same group.
    for (final p in ModuleProcess.all.toList()) {
      Process.killPid(p.pid, ProcessSignal.sigkill);
    }
    for (var i = 0; i < 100 && !b.seenAll.contains('works again'); i++) {
      await settle();
    }
    expect(b.home.sh.path, '/chat/#PORTUGAL');
    expect(await b.type('ls'), contains('hello group'));
  });

  test('Status: post, read, reply, like, correct and take back, as in the '
      'chat', () async {
    expect(await a.type('ls'), contains('status/'));
    // Signed by the person, not by the station.
    await a.type('cd status');
    await a.type('post Good morning from the hill');
    final p = XprsPacket.parse(aired.last)!;
    expect([p.type, p['f'], p['m']], ['status', anna.call, 'Good morning from the hill']);
    expect(xprsVerify(p, anna.pub), XprsSigState.verified);
    expect(p.has('d'), isFalse);

    // Ben goes in and reads it. Nothing is published by just writing.
    expect(await b.type('cd status'), contains('Good morning from the hill'));
    expect(b.home.sh.path, '/status');
    expect(b.home.sh.talk, isNull);
    final n = aired.length;
    expect(await b.type('good morning everybody'), contains('Unknown command'));
    expect(aired, hasLength(n));
    await a.type('cd status');
    clock += 60000;
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(await b.type('post the hill is in the fog'), contains('the hill is in the fog'));
    expect(XprsPacket.parse(aired.last)!.type, 'status');
    expect(a.seen, contains('the hill is in the fog'));

    // By its time, with Tab.
    final at = RegExp(r'(\d\d:\d\d:\d\d)  \S+: Good morning').firstMatch(await b.type('ls'))![1]!;
    expect((await b.tab('like ')).options.join(' '), contains(at));
    a.seen;
    await b.type('like $at');
    expect(a.seen, contains('likes'));
    clock += 60000;
    // One author, one second, one post (XPRS.md 7.6).
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(await b.type('reply $at good morning to you'),
        allOf(contains('good morning to you'), contains('to ${anna.call}')));
    expect(XprsPacket.parse(aired.last)!['r'], xprsIdentifier(p));
    expect(a.seen, contains('good morning to you'));
    final thread = await a.type('show $at');
    expect(thread, allOf(contains('from the hill'), contains('good morning to you'), isNot(contains('fog'))));

    // Her own: corrected, then taken back. Never somebody else's.
    clock += 60000;
    expect(await b.type('edit $at nonsense'), contains('no post at that time'));
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(await a.type('edit $at Good evening from the hill'), contains('Good evening'));
    expect(b.seen, contains('Good evening from the hill (edited)'));
    a.home.sh.line.feed(Uint8List.fromList(utf8.encode('delete $at\r')));
    await settle();
    a.home.sh.line.feed(Uint8List.fromList(utf8.encode('y\r')));
    await settle();
    expect(b.seen, contains('was removed'));
    expect(await b.type('ls'), isNot(contains('from the hill')));

    // Found by a word, from its folder; and still there after a new login.
    expect(await b.type('find fog'), contains('the hill is in the fog'));
    expect(await b.type('find zeppelin'), contains('Nothing was found'));
    b.home.close();
    b = Desk(ben, api, nowMs: () => clock);
    expect(await b.type('cd status'), contains('the hill is in the fog'));
    expect(await b.type('cd ..'), isNot(contains('error')));
    expect(b.home.sh.path, '/');
  });

  test('a post of another day is found by its time alone', () async {
    final old = xprsSign(XprsPacket.parse('t:status f:${anna.call} ts:2026-12-01_10:05:41 m:an older post')!, anna.key);
    XprsArchive.instance.admit(old, bearer: 'internet', tier: Tier.stranger);
    final page = await b.type('cd status');
    final at = RegExp(r'(\d\d:\d\d:\d\d)  \S+: an older post').firstMatch(page)![1]!;
    expect(await b.type('show $at'), contains('an older post'));
    expect(await b.type('show 03:03:03'), contains('no post at that time'));
  });

  test('Chat and Status open together: each hears its own', () async {
    await a.type('cd status');
    await a.type('cd /chat/global');
    await b.type('cd chat/global');
    a.seen;
    await b.type('hello chat');
    expect(a.seen, contains('hello chat'));
    clock += 60000;
    await b.type('cd /status');
    await b.type('post hello feed');
    expect(a.seen, isNot(contains('hello feed')), reason: 'she is in the chat');
    expect(await a.type('cd /status'), allOf(contains('hello feed'), isNot(contains('hello chat'))));
    clock += 60000;
    // A command of Chat works in Chat: here it is only said where, and the
    // words go nowhere.
    final n = aired.length;
    expect(await b.type('msg ${anna.call} for you alone'), contains('msg works in the folder chat. Type cd /chat first.'));
    expect(aired, hasLength(n));
    await b.type('cd /chat');
    await b.type('msg ${anna.call} for you alone');
    expect(XprsPacket.parse(aired.last)!['d'], anna.call);
    await settle();
    expect(a.seen, contains('wrote to you'), reason: 'told in Status as well');
  });

  test('people as folders: at the top and in Mesh, the same ones', () async {
    void said(Person p, String w) => XprsArchive.instance
        .admit(xprsSign(XprsPacket.parse(w)!, p.key), bearer: 'internet', tier: Tier.stranger);
    XprsUsers.debugForget();
    said(eve, 't:status f:${eve.call} ts:2026-12-20_10:00:00 m:Snow on the hill');
    await XprsArchive.instance.flushNow();
    final e = eve.call.toLowerCase();
    expect(await a.type('ls'), contains('users/'));
    expect(await a.type('ls users'), allOf(contains('available/'), contains('$e/')));
    await a.type('cd /mesh');
    expect(await a.type('ls'), contains('users/'));
    await a.type('cd /mesh/users/$e');
    expect(a.home.sh.path, '/mesh/users/$e');
    expect(await a.type('ls'), contains('1 update'));
    expect(await a.type('cd status'), contains('Snow on the hill'));
    final n = aired.length;
    expect(await a.type('like 2026-12-20 ${RegExp(r'(\d\d:\d\d:\d\d)  ').firstMatch(await a.type('ls'))![1]}'), contains('likes'));
    expect(aired.skip(n).map((w) => XprsPacket.parse(w)!.type), contains('reaction'));
    // A command of this folder is none anywhere else, and `message` stays Chat.
    await a.type('cd /');
    expect(await a.type('message hello'), contains('/chat'));
    // Short: straight to a person.
    expect(await a.type('cd /users/$e/status'), contains('Snow on the hill'));
    await b.type('cd chat');
    await a.type('cd /users/${ben.call.toLowerCase()}');
    expect(await a.type('message good evening'), contains('Sent to ${ben.call}'));
    await settle();
    expect(b.seenAll, contains('good evening'));
  });

  test('told of a private message with nothing open; the first folder has no '
      'commands of a wapp', () async {
    await a.type('cd chat');
    await a.type('msg ${ben.call} are you there');
    await settle();
    XprsPersons.instance.offer(XprsPacket.parse(aired.last)!, bearer: 'lan'); // once more
    await settle();
    expect('wrote to you'.allMatches(b.seenAll).length, 1);
    expect(b.seenAll, contains('${anna.call} wrote to you. Type cd /chat to read it.'));
    await b.type('cd /chat');
    expect(await b.type('ls'), contains(anna.call));
    expect(await b.type('msg ${anna.call}'), contains('are you there'));
    final c = Desk(eve, api);
    addTearDown(c.home.close);
    for (final w in ['play dragon', 'groups', 'post hello', 'node X3NEAR', 'open #GLOBAL', 'message ${ben.call} hi']) {
      expect(await c.type(w), contains('works in the folder'), reason: w);
      expect(c.home.sh.path, '/', reason: w);
    }
    expect((await c.tab('gro')).options, isEmpty);
    expect(await c.type('help'), allOf(isNot(contains('groups')), isNot(contains('message CALLSIGN')), isNot(contains('play'))));
    expect(c.home.firstSteps.keys, everyElement(startsWith('cd ')));
  });

  test('settings show the nsec when it is asked for, and only then', () async {
    final nsec = NostrCrypto.encodeNsec(anna.key.toRadixString(16).padLeft(64, '0'));
    expect(await a.type('ls settings'), allOf(contains('cat nsec'), isNot(contains('nsec1'))));
    expect(await a.type('ls -l settings'), isNot(contains('nsec1')));
    expect((await a.type('cat settings/nsec')).trim(), nsec);
    await a.type('cd settings');
    expect((await a.type('cat nsec')).trim(), nsec);
    expect(await a.type('set nsec something'), contains('cannot be changed'));
    expect(aired.join(), isNot(contains('nsec1')));
  });

  test('an owner unloads and loads a wapp; others have no such folder', () async {
    expect(await b.type('ls settings'), isNot(contains('wapps')));
    expect(await b.type('set settings/wapps/games off'), contains('No such file'));
    final o = Desk(eve, api, shelf: ServerWapps.instance);
    addTearDown(o.home.close);
    expect(await o.type('ls settings/wapps'), allOf(contains(RegExp(r'games .*on')), contains('Games')));
    await b.type('cd games');
    expect(await o.type('set settings/wapps/games off'), contains('Saved'));
    expect(await o.type('ls /'), isNot(contains('games/')));
    expect(await o.type('ls settings/wapps'), contains(RegExp(r'games .*off')));
    expect(await o.type('cd /games'), contains('No such folder'));
    // Somebody was in it: told, and back in the first folder.
    await b.type('ls');
    await settle();
    expect(b.seenAll, contains('games was unloaded from this station'));
    expect(b.home.sh.path, '/');
    expect((await o.tab('set settings/wapps/games o')).options, ['off', 'on']);
    expect(await o.type('set settings/wapps/games on'), contains('Saved'));
    await b.type('cd /games');
    expect(b.home.sh.path, '/games');
    expect(await b.type('look'), contains('No game is open'));
  });

  test('the program brings its wapps once: deleted stays deleted, off stays off, '
      'a newer one of the owner stays', () {
    final d = ServerWapps.instance.folder!;
    File f(String n) => File('${d.path}/$n');
    expect(f('games.wapp').existsSync(), isTrue);
    f('games.wapp').deleteSync();
    expect(ServerWapps.instance.turn('mesh', false), isNull);
    f('chat.wapp').writeAsBytesSync([1]);
    ServerWapps.instance.supply();
    expect(f('games.wapp').existsSync(), isFalse);
    expect(f('mesh.wapp').existsSync(), isFalse);
    expect(f('mesh.wapp.off').existsSync(), isTrue);
    expect(f('chat.wapp').lengthSync(), 1);
    // A program with newer ones: what is there is renewed, in its state.
    f('supplied.json').writeAsStringSync('{"games":"0.0.1","chat":"0.0.1","mesh":"0.0.1","social":"0.0.1"}');
    f('mesh.wapp.off').writeAsBytesSync([1]);
    ServerWapps.instance.supply();
    expect(f('games.wapp').existsSync(), isFalse, reason: 'deleted');
    expect(f('mesh.wapp').existsSync(), isFalse);
    expect(f('mesh.wapp.off').lengthSync(), greaterThan(1000));
    expect(f('chat.wapp').lengthSync(), greaterThan(1000));
    expect(ServerWapps.instance.add(f('nothing.wapp')), contains('no file'));
    expect(ServerWapps.instance.add(f('supplied.json')), contains('a wapp is a file like'));
    final mine = File('${dir.path}/games-9.0.0.wapp')..writeAsBytesSync(embeddedWapp('games')!);
    expect(ServerWapps.instance.add(mine), isNull);
    expect([for (final w in ServerWapps.instance.all) if (w.on) w.name], ['chat', 'collections', 'emails', 'games', 'social']);
  });

  test('inside a room msg is never said to everybody', () async {
    await a.type('cd chat/global');
    final n = aired.length;
    expect(await a.type('msg nobodyhere my secret'), contains('Please use a callsign'));
    expect(aired, hasLength(n));
    await a.type('msg ${ben.call} my secret');
    for (final w in aired.skip(n)) {
      expect(XprsPacket.parse(w)!['d'], ben.call);
      expect(w, isNot(contains('secret')));
    }
    expect(a.home.sh.path, '/chat/global');
    // Ordinary sentences stay sentences.
    clock += 60000;
    expect(await a.type('open the window please'), contains('open the window'));
  });

  test('one person, by callsign, from the folder of Chat; and an answer',
      () async {
    expect(await b.type('set settings/name Benny'), contains('Saved'));
    await a.type('cd chat');
    expect(await a.type('msg'), contains('Example'));
    // A name is not an address: anybody may wear it.
    final n = aired.length;
    expect(await a.type('msg benny shall we meet at five'), contains('Please use a callsign'));
    expect(aired, hasLength(n));
    expect(await a.type('find benny'), contains(ben.call));
    expect((await a.tab('mess')).options, ['message']);
    expect((await a.tab('message ${ben.call.substring(0, 5)}')).options, [ben.call]);
    final said = await a.type('message ${ben.call.toLowerCase()} shall we meet at five');
    expect(a.home.sh.path, '/chat');
    expect(said, contains('Sent to ${ben.call}'));
    final p = XprsPacket.parse(aired.last)!;
    expect(p['d'], ben.call);
    expect(p.has('x'), isTrue, reason: 'sealed');
    await settle();
    await b.type('cd /chat');
    final back = await b.type('msg ${anna.call.toLowerCase()} yes');
    expect(back, contains('Sent to ${anna.call}'));
    expect(b.home.sh.path, '/chat');
    await settle();
    expect(a.seen, contains('yes'));
    // Without words: the conversation, with both in it.
    expect(await a.type('message ${ben.call}'), allOf(contains('shall we meet at five'), contains('yes')));
    expect(a.home.sh.path, '/chat/${ben.call}');
    clock += 60000;
    expect(await a.type('message ${ben.call} see you'),
        allOf(contains('see you'), isNot(contains('Sent to'))), reason: 'in it already');
    clock += 60000;
    expect(await b.type('msg ${ben.call} me'), contains('That is you'));
  });

  test('a private message is sealed, opened by the two of them, and read by '
      'nobody else here', () async {
    final e = Desk(eve, api);
    addTearDown(e.home.close);
    await e.type('cd chat');
    await b.type('cd chat');
    await a.type('cd chat');
    await a.type('open ${ben.call}');
    expect(a.home.sh.path, '/chat/${ben.call}');
    expect(await a.type('for your eyes'), contains('for your eyes'));
    final p = XprsPacket.parse(aired.last)!;
    expect(p.has('x'), isTrue);
    expect(aired.last, isNot(contains('eyes')));
    await settle();
    expect(b.seen, contains('wrote to you'));
    await b.type('cd ${anna.call}');
    expect(await b.type('ls'), contains('for your eyes'));
    expect(e.seen, isNot(contains(anna.call)));
    expect(jsonEncode(e.me.history('{"limit":200}')), isNot(contains(ben.call)));

    // Gone with the session, and back from the mail held here.
    b.home.close();
    b = Desk(ben, api);
    await b.type('cd chat/${anna.call}');
    expect(await b.type('ls'), contains('for your eyes'));
  });

  test('a private message with a like on it: Chat opens at the next login, for '
      'both, and both see the like', () async {
    await a.type('cd chat');
    await a.type('message ${ben.call} the bread is ready');
    await settle();
    await b.type('cd chat/${anna.call}');
    final at = RegExp(r'\d\d:\d\d:\d\d').firstMatch(await b.type('ls'))![0]!;
    expect('likes'.allMatches(await b.type('like $at')), hasLength(1), reason: 'said once');
    expect(XprsPacket.parse(aired.last)!.type, 'reaction');
    await settle();
    for (final (who, other) in [(anna, ben), (ben, anna)]) {
      final d = Desk(who, api);
      addTearDown(d.home.close);
      expect(await d.type('cd chat'), isNot(contains('error')));
      expect(d.home.sh.path, '/chat');
      expect(await d.type('ls'), contains(other.call));
      await d.type('cd ${other.call}');
      final l = await d.type('ls');
      expect(l, contains('the bread is ready +1'));
    }
  });

  group('what happened while they were away', () {
    setUp(() => XprsNotices.instance
      ..wanted = ((c) => true)
      ..nowMs = (() => clock)
      ..init('${dir.path}/notices.zx'));
    tearDown(() {
      XprsNotices.instance
        ..close()
        ..wanted = ((_) => false)
        ..nowMs = (() => DateTime.now().millisecondsSinceEpoch);
      TerminalStats.instance.boards = () => const [];
    });
    XprsPacket sign(String w, Person by) => xprsSign(XprsPacket.parse(w)!, by.key);
    String ts() => xprsNowTs(clock);
    void heard(XprsPacket p) {
      XprsArchive.instance.admit(p, bearer: 'internet', tier: Tier.stranger);
      XprsPersons.instance.offer(p, bearer: 'internet');
    }

    /// Logs in: the desk and what stands at the end of the login.
    Future<(Desk, String)> login(Person who) async {
      final d = Desk(who, api, nowMs: () => clock);
      addTearDown(d.home.close);
      await d.home.notices.ready();
      final s = d.home.notices.summary(d.home.sh).replaceAll(RegExp(r'\x1b\[[0-9;]*[A-Za-z]'), '');
      if (Platform.environment['SHOW'] != null) print(s);
      return (d, s);
    }

    test('messages, likes, answers, mentions and the games: at the login once, '
        'and in the folder', () async {
      var (d, s) = await login(ben);
      expect(s, isEmpty, reason: 'nothing ever happened to them');
      final post = sign('t:status f:${ben.call} ts:${ts()} m:New antenna on the roof', ben);
      heard(post);
      final said = sign('t:message f:${ben.call} ts:${ts()} m:Good morning', ben);
      heard(said);
      TerminalStats.instance.boards = () => [
            (title: 'Dragon', rows: [
              (call: ben.call, points: 50, today: 0, day: 0),
              (call: anna.call, points: 10, today: 0, day: 0),
            ])
          ];
      d.home.close();
      (d, s) = await login(ben); // their place is known now
      expect(s, isEmpty);
      d.home.close();
      b.home.close();

      clock += 3600000;
      TerminalStats.instance.boards = () => [
            (title: 'Dragon', rows: [
              (call: ben.call, points: 50, today: 0, day: 0),
              (call: anna.call, points: 70, today: 0, day: 0),
            ])
          ];
      final id = xprsIdentifier(post);
      heard(sign('t:reaction f:${anna.call} ts:${ts()} r:$id add:like', anna));
      heard(sign('t:reaction f:${eve.call} ts:${ts()} r:$id add:like', eve));
      heard(sign('t:message f:${anna.call} ts:${ts()} r:${xprsIdentifier(said)} m:Good morning to you', anna));
      heard(sign('t:message f:${eve.call} ts:${ts()} m:Ask @${ben.call} about antennas', eve));
      // Said to be anna, signed by eve; and one that names somebody else.
      heard(sign('t:message f:${anna.call} ts:${ts()} m:Shame on @${ben.call}', eve));
      heard(sign('t:message f:${eve.call} ts:${ts()} m:Ask @${ben.call}X about it', eve));
      await a.type('cd chat');
      await a.type('message ${ben.call} the bread is ready');
      clock += 61000;
      await Future<void>.delayed(const Duration(milliseconds: 1100)); // a packet says the second
      await a.type('message ${ben.call} come and eat');
      await settle();

      clock += 7200000;
      (d, s) = await login(ben);
      expect(s, contains('New since your last visit'));
      expect(s, contains('${anna.call} wrote 2 messages to you: come and eat'));
      expect(s, contains('like your post: New'));
      expect(s, contains(anna.call));
      expect(s, contains('${anna.call} answered your message in global: Goo'));
      expect(s, contains('${eve.call} named you in global: Ask'));
      expect(s, contains('${anna.call} passed you in Dragon.'));
      expect(s, isNot(contains('Shame')));
      expect('named you'.allMatches(s), hasLength(1));
      expect(s.trim().split('\n').length, 6);
      for (final l in s.split('\n')) {
        expect(l.length, lessThanOrEqualTo(d.home.sh.width));
      }

      // The folder: numbers, new ones marked; the whole of one, and the way there.
      expect(await d.type('ls'), contains('notifications'));
      final all = await d.type('cd notifications');
      if (Platform.environment['SHOW'] != null) print(all);
      expect(all, allOf(contains('* '), contains('come and eat'), contains('is new')));
      expect(await d.type('ls *antenna*'), allOf(contains('New antenna'), isNot(contains('come and eat'))));
      final n = RegExp(r'(\d+)\s.*wrote 2').firstMatch(all)![1];
      // The newest stands last, where the eye is.
      final order = [for (final m in RegExp(r'^[* ]\s*(\d+)  ', multiLine: true).allMatches(all)) int.parse(m[1]!)];
      expect(order, [for (var i = order.length; i > 0; i--) i]);
      final whole = await d.type('cat $n');
      if (Platform.environment['SHOW'] != null) print(whole);
      expect(whole, allOf(contains('the bread is ready'), contains('come and eat'), contains('cd /chat/${anna.call}')));
      expect((await d.tab('cat 1')).options, isNotEmpty);

      // Chat marks who wrote until the conversation is opened.
      await d.type('cd /chat');
      expect(await d.type('ls'), contains('2 new'));
      await d.type('cd ${anna.call}');
      await d.type('cd ..');
      expect(await d.type('ls'), isNot(contains('new')));

      // Seen now, at the next login too; what is new alone is told.
      d.home.close();
      heard(sign('t:reaction f:${eve.call} ts:${ts()} r:$id remove:like', eve));
      await settle();
      (d, s) = await login(ben);
      expect(s, allOf(contains('Nothing new since your last visit'), isNot(contains('New since'))));
      expect(await d.type('cd notifications'), contains('${anna.call} likes your post'));
    });

    test('twelve things: ten at the login, all of them in the folder; the store '
        'does not say what was seen', () async {
      var (d, _) = await login(ben);
      final own = [
        for (var i = 0; i < 12; i++) sign('t:status f:${ben.call} ts:${ts()} m:Post number $i', ben)
      ];
      d.home.close();
      b.home.close();
      clock += 60000;
      for (final p in own) {
        heard(p);
        heard(sign('t:reaction f:${anna.call} ts:${ts()} r:${xprsIdentifier(p)} add:like', anna));
      }
      await settle();
      final String s;
      (d, s) = await login(ben);
      expect('likes your post'.allMatches(s), hasLength(10));
      expect(s, contains('And 2 more. Type cd notifications to see all.'));
      final all = await d.type('cd notifications');
      expect('likes your post'.allMatches(all), hasLength(12));
      expect(XprsNotices.instance.seen(ben.call, ben.key), hasLength(12));
      expect(XprsNotices.instance.seen(ben.call, eve.key), isNull);
    });

    test('a message read as it came is not news at the next login', () async {
      final (d, _) = await login(ben);
      await a.type('cd chat');
      await a.type('message ${ben.call} are you there');
      await settle();
      d.home.notices.touched();
      d.home.close();
      final (_, s) = await login(ben);
      expect(s, contains('Nothing new'));
    });
  });

  test('a visitor whose key is on their own device: what is sealed for them stays '
      'closed, and whoever waits for their mail is answered', () async {
    await a.type('cd chat');
    await a.type('message ${ben.call} the bread is ready');
    await settle();
    final v = XprsPerson.visitor(ben.call, HEX.encode(ben.pub), api: api);
    final told = <String>[], said = <Map<String, dynamic>>[];
    v.onNotice = told.add;
    v.listen(this_, {'xprs.message'}, (_, r) => said.add(r));
    await v.readMail(who: this_).timeout(const Duration(seconds: 5));
    expect(said, isEmpty);
    expect(told.single, contains('Your own device opens them'));
  });

  test('in a room a line is said, unless it has the shape of a command',
      () async {
    await a.type('cd chat/global');
    await b.type('cd chat/global');
    Future<String?> said(String line) async {
      clock += 60000;
      final n = aired.length;
      await a.type(line);
      return aired.length == n ? null : XprsPacket.parse(aired.last)!['m'];
    }

    expect(a.home.sh.prompt(), 'global> ');
    for (final w in [
      'hello there', 'like that idea', 'reply when you can', 'cd is an old thing', //
      'who is there?', 'open the door', 'exit the building', 'say it again',
    ]) {
      expect(await said(w), w);
    }
    expect(await said('//etc is a folder'), '/etc is a folder');
    for (final c in ['ls', 'ls -5', 'ls -l', 'like', 'help', '/who', '/find anna', '/nonsense', 'like 00:00:00']) {
      expect(await said(c), isNull, reason: c);
    }
    expect(await a.type('/nonsense'), contains('Unknown command'));
    expect(await a.type('cd ..'), contains('groups'), reason: 'said once');
    await a.type('cd global');
    expect(await a.type('cd ..'), isEmpty);
    expect(a.home.sh.path, '/chat');
    expect(await said('hello'), isNull, reason: 'outside a room nothing is said');
  });

  test('ls lists what was said: how many, which, with the day', () async {
    await a.type('cd chat/global');
    for (var i = 1; i <= 5; i++) {
      await a.type('line number $i');
      clock += 60000;
    }
    final all = await a.type('ls');
    expect('line number'.allMatches(all).length, 5);
    final two = await a.type('ls -2');
    expect(two, allOf(contains('number 5'), contains('number 4'), isNot(contains('number 3'))));
    expect(await a.type('ls *BER?3*'), allOf(contains('number 3'), isNot(contains('number 4'))));
    expect(await a.type('ls -l'), matches(RegExp(r'\d{4}-\d\d-\d\d \d\d:\d\d:\d\d  ')));
  });

  test('words held back stay on the line; what others say appears meanwhile',
      () async {
    await a.type('cd chat/global');
    await b.type('cd chat/global');
    a.seen;
    void keys(String k) => a.home.sh.line.feed(Uint8List.fromList(utf8.encode(k)));
    keys('first\r');
    await settle();
    keys('second\r');
    await settle();
    expect(b.seen, allOf(contains('first'), isNot(contains('second'))));
    expect(a.seen, contains('one message per minute'));
    expect(a.home.sh.line.line, isEmpty, reason: 'the next command is typed on a clean line');
    keys('\x1b[A');
    expect(a.home.sh.line.line, 'second');
    await b.type('while you wait');
    expect(a.seen, contains('while you wait'));
    expect(a.home.sh.line.line, 'second');
    clock += 60000;
    keys('\r');
    await settle();
    expect(b.seen, contains('second'));
    expect(a.home.sh.line.line, '');
  });

  test('Tab knows the rooms, the actions and the options of a wapp', () async {
    await a.type('cd chat');
    Future<List<String>> tab(String s) async => (await a.tab(s)).options;
    expect(await tab('cd glo'), ['global/']);
    expect(await tab('newg'), isEmpty, reason: 'a group is founded on a phone');
    expect(await tab('open #gl'), ['#GLOBAL']);
    expect(await tab('open x1'), isEmpty);
    expect(await tab('set settings/chan'), ['settings/chan_local']);
    expect(await tab('set settings/chan_local o'), ['off', 'on']);
    await a.type('cd global');
    expect(await tab('li'), ['like']);
    expect(await tab('/op'), ['/open']);
    expect(await tab('/open #gl'), ['#GLOBAL']);
    expect((await a.home.sh.completeAt('hello wor', 9))?.options ?? [], isEmpty);
  });

  test('a message is named by its time: today, another day, and two in one '
      'second', () async {
    final now = DateTime.now();
    String wire(DateTime t) => t.toUtc().toIso8601String().substring(0, 19).replaceFirst('T', '_');
    String two(int v) => '$v'.padLeft(2, '0');
    String day(DateTime t) => '${t.year}-${two(t.month)}-${two(t.day)}';
    String time(DateTime t) => '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
    // Noon of yesterday, and a moment ago (never before midnight).
    final old = DateTime(now.year, now.month, now.day - 1, 12, 34, 56);
    final late_ = now.subtract(Duration(seconds: now.hour + now.minute == 0 ? 0 : 50));
    void said(Person p, DateTime t, String words) => XprsArchive.instance.admit(
        xprsSign(XprsPacket.of({'t': 'message', 'f': p.call, 'ts': wire(t), 'm': words}), p.key),
        bearer: 'internet');
    said(eve, old, 'yesterday at noon');
    said(ben, late_, 'from ben');
    said(eve, late_, 'from eve');
    await XprsArchive.instance.flushNow();
    await a.type('cd chat/global');

    var t = await a.tab('like ${day(old).substring(0, 9)}');
    expect(t.options, contains('${day(old)} 12:34:56'));
    expect(t.labels['${day(old)} 12:34:56'], contains('yesterday at noon'));
    t = await a.tab('like ${time(late_).substring(0, 5)}');
    expect(t.options.toSet(), {'${time(late_)} ${ben.call}', '${time(late_)} ${eve.call}'});

    expect(await a.type('like ${time(late_)}'), contains('More than one message'));
    await a.type('like ${time(late_)} ${eve.call.toLowerCase()}');
    expect(XprsPacket.parse(aired.last)!['add'], 'like');
    await a.type('reply ${day(old)} 12:34:56 I saw it');
    final p = XprsPacket.parse(aired.last)!;
    expect(p['m'], 'I saw it');
    expect(p['r'], hasLength(6));
    expect(await a.type('like 00:00'), anyOf(contains('Nobody wrote'), contains('More than one')));
    expect(await a.type('like'), contains('Type its time'));
    clock += 60000;
    expect(await a.type('edit ${time(late_)} mine now'), contains('You wrote nothing'));
  });

  test('a link is sent with the summary of its page and its picture', () async {
    final asked = <String>[], kept = <String>[];
    final pic = 'file:${'A' * 43}.jpg';
    api
      ..linkCard = (u) async {
        asked.add(u);
        return u.contains('dead')
            ? {'ok': false, 'error': 'unreachable: no'}
            : {'ok': true, 'title': 'A page', 'line': '> A page \u2014 what it is about', 'file': pic};
      }
      ..fileKept = kept.add;
    await a.type('cd chat/global');
    await b.type('cd chat/global');
    b.seen;
    final mine = await a.type('look at https://example.com/a, nice');
    expect(asked, ['https://example.com/a']);
    final p = XprsPacket.parse(aired.last)!;
    expect(p['m'],
        'look at https://example.com/a, nice\u2028\u2028> A page \u2014 what it is about');
    expect(p['file'], pic.substring(5), reason: 'for the phones and the web page');
    expect(kept, hasLength(1));
    for (final seen in [mine, b.seen]) {
      expect(seen, contains('\u2502 A page \u2014 what it is about'));
      expect(seen, contains('[picture]'));
      expect(seen, isNot(contains('AAAAAA')));
    }
    clock += 60000;
    // A correction carries words only (XPRS.md 7.8.1).
    final at = (await a.tab('edit ')).options.last;
    final before = asked.length;
    await a.type('edit $at now https://example.com/b');
    expect(XprsPacket.parse(aired.last)!['m'], 'now https://example.com/b');
    expect(asked, hasLength(before));
    clock += 60000;
    await a.type('https://dead.example.com/x');
    expect(XprsPacket.parse(aired.last)!['m'], 'https://dead.example.com/x');
  });

  test('ls says of each thing what it is and what it says, one a line',
      () async {
    a.home.sh.color = true;
    a._out.clear();
    await a.home.sh.run('ls settings');
    final raw = '${a._out}';
    a.home.sh.color = false;
    final lines = a.seen.split('\r\n');
    expect(lines[0], matches(RegExp(r'^name +text +\(empty\)$')));
    expect(lines[1], matches(RegExp(r'^about +text +\(empty\)$')));
    expect(lines[2], matches(RegExp('^callsign +fixed +${anna.call}\$')));
    expect(raw, contains('\x1b[1mname\x1b[0m'), reason: 'can be changed');
    expect(raw, contains('\x1b[2mkey\x1b[0m'), reason: 'cannot');
    expect(lines.join('\n'), contains('set name'));

    a.home.sh.width = 40;
    for (final l in (await a.type('ls settings')).split('\r\n')) {
      expect(l.runes.length, lessThanOrEqualTo(40), reason: l);
    }
    a.home.sh.width = 80;
    await a.type('cd chat');
    a.home.sh.color = true;
    a._out.clear();
    await a.home.sh.run('ls');
    final chat = '${a._out}';
    a.home.sh.color = false;
    expect(chat, contains('\x1b[1;34mglobal/\x1b[0m'), reason: 'blue goes in');
    expect(chat, isNot(contains('newgroup')), reason: 'only what works here');
  });

  test('a long private message goes whole, although it takes many packets',
      () async {
    await b.type('cd chat');
    await a.type('cd chat');
    await a.type('open ${ben.call}');
    final words = [for (var i = 0; i < 55; i++) 'word$i'].join(' ');
    final n = aired.length;
    expect(await a.type(words), isNot(contains('Not sent')));
    expect(aired.length - n, greaterThan(5));
    await settle();
    await b.type('cd ${anna.call}');
    b.home.sh.width = 4000;
    expect(await b.type('ls'), contains(words));
  });

  test('a link to one person arrives whole, with its summary', () async {
    const url = 'https://en.wikipedia.org/wiki/Bulletin_board_system';
    api.linkCard = (u) async => {
          'ok': true,
          'line': '> Bulletin board system - Wikipedia',
          'file': 'file:${'A' * 43}.jpg',
        };
    await b.type('cd chat');
    await a.type('cd chat');
    await a.type('open ${ben.call}');
    await a.type('see $url and tell me');
    await settle();
    b.seen;
    b.home.sh.width = 400;
    await b.type('cd ${anna.call}');
    final got = await b.type('ls');
    expect(got, contains('see $url and tell me'));
    expect(got, contains('\u2502 Bulletin board system - Wikipedia'));
  });

  test('nothing a wapp puts in its message makes it somebody else speaking',
      () async {
    for (final k in ['as', 'f', 'from', 'self', 'call', 'key']) {
      XprsPerson.debugForgetPace();
      final r = a.me.post({
        'scope': 'global', 'text': 'hello', //
        k: k == 'as' ? {'call': ben.call, 'key': '1'} : ben.call,
      });
      expect(r.ok, isTrue);
      await settle();
      final p = XprsPacket.parse(aired.last)!;
      expect(p['f'], anna.call, reason: k);
      expect(xprsVerify(p, anna.pub), XprsSigState.verified);
    }
  });

  test('what a stranger writes cannot steer the terminal', () async {
    await a.type('cd chat/global');
    final evil = xprsSign(
        XprsPacket.of({
          't': 'message', 'f': eve.call, 'ts': '2612230901', //
          'm': 'hi \x1b]0;owned\x07\x1b[2J\u202e there',
        }),
        eve.key);
    XprsPersons.instance.offer(evil, bearer: 'internet');
    await settle();
    expect('${a._out}', isNot(contains('\x1b]0')));
    expect('${a._out}', isNot(contains('\x1b[2J')));
    expect('${a._out}', isNot(contains('\u202e')));
  });

  test('settings: a name, signed', () async {
    expect(await a.type('set settings/name Anna Maria'), contains('Saved.'));
    final p = XprsPacket.parse(aired.last)!;
    expect(p['nick'], 'Anna-Maria');
    expect(xprsVerify(p, anna.pub), XprsSigState.verified);
    expect(await a.type('cat settings/callsign'), contains(anna.call));
    expect(await a.type('set settings/callsign X1AAAA'), contains('Not saved'));
  });

  test('Mesh: the stations by distance as folders, one as a folder with its '
      'details, on to those it hears', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    XprsDevice d(String c, List<String> b, int age) => XprsDevice(
        callsign: c, kind: xprsKindOf(c)!, fixed: true, evidence: XprsEvidence.air, //
        bearers: b, reachable: true, services: const [], lastSeenMs: now - age * 1000);
    final m = XprsMonitor.instance..debugReset();
    final was = StationBrowse.instance.presence, here = StationBrowse.instance.here;
    addTearDown(() {
      StationBrowse.instance
        ..presence = was
        ..here = here;
      m.debugReset();
    });
    StationBrowse.instance
      ..here = (() => (lat: 49.5, lon: 8.5))
      ..presence = () => [
            d('X3NEAR', ['lan'], 5), d('X1PHNE', ['ble', 'rns'], 400), //
            d('X3FARR', ['rns'], 30), d('X3HILL', [], 60),
            for (var i = 0; i < 130; i++) d('X3${1000 + i}', ['rns'], 1000 + i),
          ];
    m.offer(
        XprsPacket.of({
          't': 'observation', 'f': 'X3NEAR', 'hears': 'X3HILL,X1PHNE', 'link': 'lora', //
          'pos': '49.7███,8.6███', 'acc': '10000', 'fw': '1.4.0', 'uptime': '26h',
        }),
        bearer: 'lan', selfCallsign: 'X3TEST');
    m.offer(XprsPacket.of({'t': 'observation', 'f': 'X3HILL', 'uptime': '3h', 'via': 'X3NEAR'}),
        bearer: 'lan', selfCallsign: 'X3TEST');

    final into = await a.type('cd mesh');
    expect(into, contains('Each folder holds the stations'));
    final top = await a.type('ls');
    expect(top, contains(RegExp(r'nearby/\s+2 stations ')));
    expect(top, contains(RegExp(r'internet/\s+131 stations ')));
    expect(top.indexOf('nearby/'), lessThan(top.indexOf('internet/')));
    expect(top, isNot(contains('radio/')));
    expect(top, isNot(contains('f_more')));

    expect('X3'.allMatches(await a.type('ls internet')).length, 131);
    expect(await a.type('ls internet/X3FA*'), contains('X3FARR/'));
    final one = await a.type('ls nearby/x3near');
    expect(one, contains(RegExp(r'version\s+1\.4\.0')));
    expect(one, contains(RegExp(r'place\s+49\.7 8\.6  within 10 km')));
    expect(one, contains(RegExp(r'hears/\s+2 stations')));
    await a.type('cd nearby/X3NEAR/hears');
    expect(await a.type('ls'), allOf(contains('X3HILL/'), contains('X1PHNE/')));
    await a.type('cd X3HILL');
    expect(await a.type('pwd'), contains('/mesh/nearby/X3NEAR/hears/X3HILL'));
    expect(await a.type('ls'), contains('heard through another station'));
    expect(await a.type('cat kind'), contains('station'));
    expect(await a.type('cd /mesh/nearby/X3NONE'), contains('No such folder'));
    expect((await a.tab('cd /mesh/nea')).options, ['/mesh/nearby/']);
    expect((await a.tab('cd /mesh/nearby/')).options, ['/mesh/nearby/X1PHNE/', '/mesh/nearby/X3NEAR/']);
    // Bluetooth and the local network in one folder, each said beside its own.
    expect(await a.type('ls /mesh/nearby'),
        allOf(contains(RegExp(r'X3NEAR/.*LAN')), contains(RegExp(r'X1PHNE/.*Bluetooth'))));

    // In Mesh only, and its own `find`.
    await a.type('cd /');
    expect(await a.type('node x3near'), contains('node works in the folder mesh'));
    await a.type('cd /mesh');
    expect(await a.type('node x3near'), contains('1.4.0'));
    expect(await a.type('find hill'), contains('relayed/X3HILL/'));
    expect(await a.type('find zeppelin'), contains('No station matches'));
    expect(await a.type('hello all'), contains('Unknown command'));
    expect(aired.where((w) => w.contains('hello all')), isEmpty);
  });

  test('what a guest reads of the stations gives nothing of the owner away', () {
    final was = StationBrowse.instance.presence, here = StationBrowse.instance.here;
    final heard = StationBrowse.instance.heardHere;
    addTearDown(() => StationBrowse.instance
      ..presence = was
      ..here = here
      ..heardHere = heard);
    StationBrowse.instance
      ..here = (() => (lat: 49.5, lon: 8.5))
      ..heardHere = ((_) => {'pos': '49.7,8.6'})
      ..presence = () => const [];
    StationBrowse.instance.forget('X3PLCE');
    // Somebody whose only packet here is a private message is not "active".
    XprsArchive.instance.admit(
        XprsPacket.of({'t': 'message', 'f': eve.call, 'd': ben.call, 'ts': '2612230901', 'x': 'sealed'}),
        bearer: 'internet', tier: Tier.stranger);
    final active = stationReadGuest({'get': 'active'})!;
    expect('$active', isNot(contains(eve.call)));
    expect('${stationReadGuest({'get': 'list'})}', isNot(contains('dist_m')));
    for (final g in ['offers', 'folders', 'items', 'visitors', 'forget']) {
      expect(stationReadGuest({'get': g, 'call': 'X3NEAR'}), isNull, reason: g);
    }
    expect(stationReadGuest({'get': 'host'})!.keys, ['call', 'station']);
  });

  test('torrents at a station: looked into, never downloaded', () async {
    final key = NostrCrypto.derivePublicKey('31' * 32), x6 = torrentX6Of(key), address = torrentAddressOf(key);
    final was = XprsArchive.instance.keyResolver!;
    XprsArchive.instance.keyResolver =
        (c) => c == x6 ? Uint8List.fromList(HEX.decode(key)) : was(c);
    final h = XprsHistoryServer.instance;
    addTearDown(() => h.keptCollection = null);
    h.keptCollection = (id) async => id != x6
        ? null
        : (
            lines: [
              for (final l in [
                't:identity f:$x6 nick:Harbour_tour',
                't:file size:140000000 file:AbD.mp4 m:Boats/Ferry.mp4',
                't:file size:41 file:AbF.txt m:Route.txt',
              ])
                XprsPacket.parse(l)!,
            ],
            about: const <String, XprsPacket>{},
          );
    expect(await a.type('ls'), contains('torrents'));
    var s = await a.type('cd torrents');
    expect(s, contains('Downloads require'));
    s = await a.type('cd $address');
    await soon(() => a.seenAll.contains('Route.txt'), 'the list');
    expect(a.seenAll, contains('Boats/'));
    a.forget();
    await a.type('get Boats');
    await soon(() => a.seenAll.contains('BOATS'), 'what to type at home');
    // Whole, however wide the terminal is.
    expect(a.seenAll.replaceAll(RegExp(r'\s'), ''), contains('xprsget$address/BOATS'));
    a.forget();
    await a.type('share /etc');
    await soon(() => a.seenAll.contains('your own computer'), 'no');
    // Another visitor is somewhere else, and hears nothing of it.
    expect(b.seenAll, isNot(contains('Ferry')));
    expect(b.seenAll, isNot(contains(address)));
  });

  test('a package put in the folder is a wapp more; taken away, one less', () async {
    final d = ServerWapps.instance.folder!;
    final f = File('${d.path}/second-1.0.0.wapp')..writeAsBytesSync(embeddedWapp('chat')!);
    File('${d.path}/broken.wapp').writeAsStringSync('nothing');
    expect([for (final o in ServerWapps.instance.offers(a.me)) o.name], ['chat', 'torrents', 'emails', 'games', 'mesh', 'second', 'status']);
    f.deleteSync();
    expect([for (final o in ServerWapps.instance.offers(a.me)) o.name], ['chat', 'torrents', 'emails', 'games', 'mesh', 'status']);
  });
}
