/*
 * A web chat visitor writes to a person on LXMF through a running server
 * (app/docs/lxmf.md 7): an identity, then a signed t:message d:LX….
 *
 *   dart run tool/lxmf/visitor_send.dart <base url> <LX name> <words>
 *
 * Prints VISITOR <callsign> and SENT <status>. The key is thrown away.
 */
import 'dart:convert';
import 'dart:io';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'package:reticulum/src/util/nostr_key_generator.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;

Future<void> main(List<String> argv) async {
  final base = argv[0], dest = argv[1], text = argv.sublist(2).join(' ');
  final keys = NostrKeyGenerator.generateKeyPair();
  var d = BigInt.zero;
  for (final b in HEX.decode(NostrCrypto.decodeNsec(keys.nsec))) {
    d = (d << 8) | BigInt.from(b);
  }
  final c = HttpClient();
  Future<Map<String, dynamic>> post(String wire) async {
    final req = await c.openUrl('POST', Uri.parse('$base/api/xprs/send'));
    req.write(wire);
    final res = await req.close();
    final s = await utf8.decodeStream(res);
    return {'status': res.statusCode, ...jsonDecode(s) as Map<String, dynamic>};
  }

  stdout.writeln('VISITOR ${keys.callsign}');
  await post(xprsSign(
          XprsPacket.of({'t': 'identity', 'f': keys.callsign, 'ts': xprsNowTs(),
            'k': keys.npub}),
          d)
      .encode());
  final r = await post(xprsSign(
          XprsPacket.of({'t': 'message', 'f': keys.callsign, 'd': dest,
            'ts': xprsNowTs(), 'm': text}),
          d)
      .encode());
  stdout.writeln('SENT ${r['status']} ${r['ok']} ${r['error'] ?? ''}');
  c.close();
  exit(r['ok'] == true ? 0 : 1);
}
