// `xprs-server torrents`: the torrents of whoever types it, at the machine
// itself (app/docs/plan-torrents-terminal.md 3). Beside the service and never in
// it: a keeper of their own, with an identity and a folder of its own, as the
// `xprs` command has it, and the same one when that is installed too.
import 'dart:io';

import 'package:wapp_host/wapp_host.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_command_io.dart';

import '../version.dart';
import '../wapps/embedded_wapps.dart';

Future<int> runTorrents(List<String> argv) async {
  final data = XprsCommand.defaultDataDir();
  final own = File('$data-command/wapps/collections.wapp');
  final code = await XprsCommand(
          name: 'xprs-server',
          programVersion: kServerVersion,
          torrentsWapp: (desk) => openTorrentsWapp(desk, [
                if (own.existsSync()) own.readAsBytesSync(),
                embeddedWapp('collections')!,
              ]))
      .run(argv);
  await stdout.flush();
  return code;
}
