/*
 * `xprs-server bot rekey`: a bot moved onto a key made elsewhere keeps what
 * it is (script, kv, tables, name, switches) under the callsign that key
 * derives, and the old X2 is gone.
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/src/util/nostr_key_generator.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/storage_paths.dart' show wappPackageStorage;
import 'package:xprs_core/src/services/xprs/xprs_bot_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_server/bots/bot_cli.dart';
import 'package:xprs_server/bots/bot_host.dart';

void main() {
  test('rekey moves a bot, whole, onto another key', () async {
    final root = await Directory.systemTemp.createTemp('server-bot-cli-');
    addTearDown(() => root.delete(recursive: true));
    XprsBotArchive.root = () => wappPackageStorage(root.path);
    final bots = XprsBots.instance
      ..resetForTest()
      ..air = ((w) async {})
      ..keyOf = ((c) => null)
      ..owners = (() => ['X1OWNR'])
      ..holds = null
      ..handTo = null
      ..receiptHolders = null
      ..bind = null
      ..lx = null;
    addTearDown(() {
      bots.resetForTest();
      XprsBotArchive.closeAll();
    });

    final old = (await bots.create(nick: 'Karma', runner: kServerRunner))!;
    await bots.update(old.callsign, about: 'the network bot', on: true);
    final a = XprsBotArchive.of(old.callsign)!;
    a.putBuild('', Uint8List.fromList([0, 97, 115, 109]), const ['web']);
    a.files.writeStringSync('kv.json', jsonEncode({'telegram_token': 'T'}));
    a.db.execute('CREATE TABLE links(tg TEXT PRIMARY KEY, x1 TEXT)');
    a.db.execute("INSERT INTO links VALUES('42', 'X1ABCD')");

    final keys = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
    final want = NostrKeyGenerator.deriveMobileCallsign(keys.npub, length: 5)
        .toUpperCase();
    final nsec = File('${root.path}/nsec')..writeAsStringSync('${keys.nsec}\n');
    expect(await runBotCli(['rekey', old.callsign, nsec.path, '5']), 0);

    expect(bots.bot(old.callsign), isNull);
    expect(XprsBotArchive.exists(old.callsign), isFalse);
    final b = bots.bot(want)!;
    expect(b.npub, keys.npub);
    expect(b.nick, 'Karma');
    expect(b.about, 'the network bot');
    expect(b.runner, kServerRunner);
    expect(b.on, isTrue);
    final na = XprsBotArchive.of(want)!;
    expect(na.bytes('module'), [0, 97, 115, 109]);
    expect(na.uses, ['web']);
    expect(jsonDecode(utf8.decode(na.files.readBytesSync('kv.json')!))['telegram_token'], 'T');
    expect(na.db.select('SELECT x1 FROM links').first['x1'], 'X1ABCD');
  });

  test('allow says who may send a bot commands', () async {
    final root = await Directory.systemTemp.createTemp('server-bot-cli-');
    addTearDown(() => root.delete(recursive: true));
    XprsBotArchive.root = () => wappPackageStorage(root.path);
    final bots = XprsBots.instance
      ..resetForTest()
      ..air = ((w) async {})
      ..keyOf = ((c) => null)
      ..owners = (() => ['X1OWNR'])
      ..holds = null
      ..handTo = null
      ..receiptHolders = null
      ..bind = null
      ..lx = null;
    addTearDown(() {
      bots.resetForTest();
      XprsBotArchive.closeAll();
    });
    final b = (await bots.create(nick: 'Karma', runner: kServerRunner))!;
    expect(bots.bot(b.callsign)!.allow, 'owner');
    expect(await runBotCli(['allow', b.callsign, 'all']), 0);
    expect(bots.bot(b.callsign)!.allow, 'all');
    expect(await runBotCli(['allow', b.callsign.toLowerCase(), 'x1abcd', 'X1EFGH']), 0);
    expect(bots.bot(b.callsign)!.allow, 'X1ABCD,X1EFGH');
    expect(await runBotCli(['allow', b.callsign]), 2);
  });

  test('kv takes a file as its UTF-8 bytes, accents and all', () async {
    final root = await Directory.systemTemp.createTemp('server-bot-kv-');
    addTearDown(() => root.delete(recursive: true));
    XprsBotArchive.root = () => wappPackageStorage(root.path);
    final bots = XprsBots.instance
      ..resetForTest()
      ..air = ((w) async {})
      ..keyOf = ((c) => null)
      ..owners = (() => ['X1OWNR'])
      ..holds = null
      ..handTo = null
      ..receiptHolders = null
      ..bind = null
      ..lx = null;
    addTearDown(() {
      bots.resetForTest();
      XprsBotArchive.closeAll();
    });
    final b = (await bots.create(nick: 'Karma', runner: kServerRunner))!;
    final f = File('${root.path}/names.txt')..writeAsStringSync('name 1 2 Sugestões\n');
    expect(await runBotCli(['kv', b.callsign, 'sync', f.path]), 0);
    final kv = jsonDecode(utf8.decode(XprsBotArchive.of(b.callsign)!.files.readBytesSync('kv.json')!))
        as Map<String, dynamic>;
    // What the script reads back is the file's UTF-8 (one character a byte).
    expect(utf8.decode((kv['sync'] as String).codeUnits), 'name 1 2 Sugestões');
  });
}
