/*
 * `xprs-server bot ...`: the bots this station runs, from its terminal.
 * Run it with the service stopped: a bot archive belongs to one program at
 * a time. The key of a bot is made here and never leaves this machine.
 *
 *   bot list                      the bots, their callsigns and state
 *   bot create <name>             make a bot run by this server (a new X2)
 *   bot module <CALL> <file.wasm> install the built script (apps/sdk/bot.h)
 *   bot about <CALL> <text...>    what it says about itself
 *   bot on <CALL> | bot off <CALL>
 *   bot allow <CALL> <owner|all|CALLS...>
 *                                 who may send it commands (XPRS.md 11.4):
 *                                 its owners only, anybody (the script then
 *                                 decides), or the callsigns named
 *   bot kv <CALL> <key> <file>    put a value in its kv, read from a file
 *                                 (a token stays off the command line)
 *   bot identity <CALL> <idtype> [values...]
 *                                 its accounts on other networks (XPRS.md
 *                                 6.3.3), aired with its key binding; no
 *                                 values withdraws the kind
 *   bot rekey <CALL> <nsec-file> [length]
 *                                 move a bot onto a key made elsewhere (a
 *                                 vanity key): its script, kv, tables, name
 *                                 and switches go along, the old X2 is removed
 */
import 'dart:convert';
import 'dart:io';

import 'package:xprs_core/src/services/xprs/xprs_bot_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';

import 'bot_host.dart';

const botUsage = '''
xprs-server bot list
xprs-server bot create <name>
xprs-server bot module <CALL> <file.wasm>
xprs-server bot about <CALL> <text...>
xprs-server bot on <CALL> | bot off <CALL>
xprs-server bot allow <CALL> <owner|all|CALLS...>
xprs-server bot kv <CALL> <key> <file>
xprs-server bot identity <CALL> <idtype> [values...]
xprs-server bot rekey <CALL> <nsec-file> [length]
Run with the service stopped.''';

Future<int> runBotCli(List<String> args) async {
  final bots = XprsBots.instance;
  await bots.ensure(reload: true);
  if (args.isEmpty || args.first == 'help') {
    stdout.writeln(botUsage);
    return args.isEmpty ? 2 : 0;
  }
  String callOf(int i) => args.length > i ? args[i].trim().toUpperCase() : '';
  final call = callOf(1);
  final b = call.isEmpty ? null : bots.bot(call);
  switch (args.first) {
    case 'list':
      for (final x in bots.all) {
        final a = XprsBotArchive.of(x.callsign);
        stdout.writeln('${x.callsign}  ${x.nick.isEmpty ? '-' : x.nick}  '
            '${x.on ? 'on' : 'off'}  runner:${x.runner.isEmpty ? '-' : x.runner}  '
            '${a?.hasModule ?? false ? 'script' : 'no script'}');
      }
      return 0;
    case 'create':
      if (args.length < 2) break;
      final made = await bots.create(
          nick: args.sublist(1).join(' '), runner: kServerRunner);
      if (made == null) {
        stderr.writeln('could not make a bot');
        return 1;
      }
      stdout.writeln(made.callsign);
      return 0;
    case 'module':
      if (b == null || args.length < 3) break;
      final f = File(args[2]);
      if (!f.existsSync()) {
        stderr.writeln('no such file: ${args[2]}');
        return 1;
      }
      XprsBotArchive.of(call)!.putBuild('', f.readAsBytesSync(), const []);
      stdout.writeln('$call: script installed (${f.lengthSync()} bytes)');
      return 0;
    case 'about':
      if (b == null || args.length < 3) break;
      await bots.update(call, about: args.sublist(2).join(' '));
      return 0;
    case 'on':
    case 'off':
      if (b == null) break;
      await bots.update(call, on: args.first == 'on', runner: kServerRunner);
      stdout.writeln('$call: ${args.first}');
      return 0;
    case 'allow':
      if (b == null || args.length < 3) break;
      await bots.update(call, allow: args.sublist(2).join(','));
      stdout.writeln('$call: commands from ${bots.bot(call)!.allow}');
      return 0;
    case 'kv':
      if (b == null || args.length < 4) break;
      final f = File(args[3]);
      if (!f.existsSync()) {
        stderr.writeln('no such file: ${args[3]}');
        return 1;
      }
      final files = XprsBotArchive.of(call)!.files;
      final kv = <String, dynamic>{};
      final old = files.readBytesSync('kv.json');
      if (old != null) {
        try {
          kv.addAll(jsonDecode(utf8.decode(old)) as Map<String, dynamic>);
        } catch (_) {}
      }
      // kv.json keeps a value as its bytes, one character a byte (as both
      // hosts read it back): a file's UTF-8, not its text, or an accent
      // reaches the script as a broken byte.
      kv[args[2]] = String.fromCharCodes(utf8.encode(f.readAsStringSync().trim()));
      files.writeStringSync('kv.json', jsonEncode(kv));
      stdout.writeln('$call: kv ${args[2]} set');
      return 0;
    case 'identity':
      if (b == null || args.length < 3) break;
      await bots.update(call, idtype: args[2], values: args.sublist(3));
      stdout.writeln('$call: ${args[2]} ${args.length > 3 ? args.sublist(3).join(',') : 'withdrawn'}');
      return 0;
    case 'rekey':
      if (b == null || args.length < 3) break;
      final f = File(args[2]);
      if (!f.existsSync()) {
        stderr.writeln('no such file: ${args[2]}');
        return 1;
      }
      final ob = bots.bot(call)!;
      final length = args.length > 3 ? int.tryParse(args[3]) ?? 4 : 4;
      final old = XprsBotArchive.of(call)!;
      final module = old.bytes('module');
      final source = old.text('source') ?? '';
      final uses = old.uses;
      final kv = old.files.readBytesSync('kv.json');
      final oldPath = old.path;
      old.close(); // its tables are read from the file below
      final nb = await bots.adopt(
          nsec: f.readAsStringSync().trim(),
          length: length,
          nick: ob.nick,
          runner: ob.runner);
      if (nb == null) {
        stderr.writeln('that key does not make a new X2 here');
        return 1;
      }
      final na = XprsBotArchive.of(nb.callsign)!;
      if (module != null) na.putBuild(source, module, uses);
      if (kv != null) na.files.writeBytesSync('kv.json', kv);
      na.takeTablesOf(oldPath);
      await bots.update(nb.callsign,
          about: ob.about,
          allow: ob.allow,
          talk: ob.talk,
          reach: ob.reach,
          perHour: ob.perHour);
      for (final e in ob.ids.entries) {
        await bots.update(nb.callsign, idtype: e.key, values: e.value);
      }
      final wasOn = ob.on;
      await bots.remove(call);
      if (wasOn) await bots.update(nb.callsign, on: true);
      stdout.writeln('$call is now ${nb.callsign}');
      return 0;
  }
  stderr.writeln(b == null && call.isNotEmpty ? 'no bot $call\n$botUsage' : botUsage);
  return 2;
}
