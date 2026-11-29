// The page the server gives visitors must be the portal repo's page, byte
// for byte: one page for every station (firmware, app, server), maintained
// in ONE place. This fails when ../portal changed and the server was not
// re-synced (fix: tool/sync_web_chat.sh, then rebuild).
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/station/station_web_server_io.dart';
import 'package:xprs_server/web/embedded_page.dart';

void main() {
  final build = File('../portal/tool/build.py');
  test('the embedded page is the webchat build, byte for byte', () async {
    final out = await Directory.systemTemp.createTemp('webchat');
    try {
      final r = await Process.run(
          'python3', [build.path, '--out', out.path]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final fresh = File('${out.path}/chat_page.html').readAsBytesSync();
      expect(embeddedPage(), fresh,
          reason: 'the server carries a stale web chat page: '
              'run tool/sync_web_chat.sh and rebuild');
      expect(File('web/chat_page.html').readAsBytesSync(), fresh,
          reason: 'web/chat_page.html is stale: run tool/sync_web_chat.sh');
      // And every library the page loads from this server (/lib/<name>).
      final libs = embeddedLibs();
      final want = Directory('${out.path}/lib')
          .listSync()
          .whereType<File>()
          .where((f) => !f.path.endsWith('.json'));
      expect(libs.keys.toSet(), {for (final f in want) f.uri.pathSegments.last},
          reason: 'the server carries other libraries than the page loads: '
              'run tool/sync_web_chat.sh and rebuild');
      for (final f in want) {
        expect(gzip.decode(libs[f.uri.pathSegments.last]!), f.readAsBytesSync(),
            reason: '${f.path} is stale in the server: run tool/sync_web_chat.sh');
      }
    } finally {
      await out.delete(recursive: true);
    }
  }, skip: build.existsSync() ? false : 'portal is not checked out next to this repo');

  test('the page\'s libraries are served from the server itself, gzipped', () async {
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
    );
    final libs = embeddedLibs();
    final srv = StationWebServer(api: api, page: Uint8List(0), libs: libs);
    await srv.start(port: 0, address: '127.0.0.1');
    final http = HttpClient()..autoUncompress = false;
    try {
      Future<HttpClientResponse> get(String p, {bool gz = true}) async {
        final r = await http.get('127.0.0.1', srv.port, p);
        if (!gz) r.headers.removeAll(HttpHeaders.acceptEncodingHeader);
        return r.close();
      }
      var r = await get('/lib/leaflet.min.js');
      final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(r.statusCode, 200);
      expect(r.headers.value(HttpHeaders.contentEncodingHeader), 'gzip');
      expect(r.headers.contentType?.mimeType, 'text/javascript');
      expect(body, libs['leaflet.min.js']);
      r = await get('/lib/leaflet.min.css', gz: false);
      final plain = await r.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(r.headers.value(HttpHeaders.contentEncodingHeader), isNull);
      expect(r.headers.contentType?.mimeType, 'text/css');
      expect(plain, gzip.decode(libs['leaflet.min.css']!));
      r = await get('/lib/nothing.js');
      await r.drain<void>();
      expect(r.statusCode, 404);
      r = await get('/lib/../web/chat_page.html');
      await r.drain<void>();
      expect(r.statusCode, 404);
    } finally {
      http.close(force: true);
      await srv.stop();
    }
  });
}
