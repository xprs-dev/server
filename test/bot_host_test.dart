/*
 * A bot on the server, end to end in one process: the echo template
 * (apps/bots/t_echo.c over apps/sdk/bot.h, built to test/bots/echo.wasm)
 * run by ServerBots against the real core (XprsBots). Only the air is a
 * list.
 *
 * Needs the WASM runtime's native library, so it is skipped without it:
 *
 *   WASM_RUN_DART_DYNAMIC_LIBRARY=<bundle>/lib/libwasm_run_dart.so dart test test/bot_host_test.dart
 */
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/storage_paths.dart' show wappPackageStorage;
import 'package:xprs_core/src/services/xprs/xprs_bot_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';
import 'package:reticulum/src/util/nostr_crypto.dart';
import 'package:xprs_server/bots/bot_host.dart';

void main() {
  final module = File('test/bots/echo.wasm');
  final ready = Platform.environment['WASM_RUN_DART_DYNAMIC_LIBRARY'] != null &&
      module.existsSync();

  test('a bot script runs on the server and answers as the bot', () async {
    final root = await Directory.systemTemp.createTemp('server-bot-');
    addTearDown(() => root.delete(recursive: true));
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
    addTearDown(() async {
      await ServerBots.instance.stop();
      bots.resetForTest();
      XprsBotArchive.closeAll();
    });

    Future<void> settle([int n = 10]) async {
      for (var i = 0; i < n; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    final bot = (await bots.create(nick: 'Echo', runner: kServerRunner))!;
    XprsBotArchive.of(bot.callsign)!
        .putBuild('', module.readAsBytesSync(), const []);
    await bots.update(bot.callsign, on: true);
    await ServerBots.instance.start();
    await settle();
    expect(ServerBots.instance.running, contains(bot.callsign));
    aired.clear();

    XprsPacket from(String wire) => xprsSign(XprsPacket.parse(wire)!, myKey);
    bots.offer(
        from('t:message f:X1OWNR d:${bot.callsign} ts:${xprsNowTs()} m:hello server'),
        bearer: 'lan');
    await settle();
    final said = aired.lastWhere((p) => p.type == 'message');
    expect(said['m'], 'You said: hello server');
    expect(said['f'], bot.callsign);
    expect(said['d'], 'X1OWNR');

    // A bot run by another host (the Bots wapp on a phone) is not run here.
    final other = (await bots.create(nick: 'Phone', runner: 'bots'))!;
    XprsBotArchive.of(other.callsign)!
        .putBuild('', module.readAsBytesSync(), const []);
    await bots.update(other.callsign, on: true);
    await ServerBots.instance.sync();
    expect(ServerBots.instance.running, isNot(contains(other.callsign)));

    // Switched off: its engine goes.
    await bots.update(bot.callsign, on: false);
    await ServerBots.instance.sync();
    expect(ServerBots.instance.running, isEmpty);
  }, skip: ready ? false : 'needs WASM_RUN_DART_DYNAMIC_LIBRARY and test/bots/echo.wasm');
}
