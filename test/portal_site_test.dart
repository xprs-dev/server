// The portal on a name of its own (portal_host: xprs.chat): that one name
// serves the app from xprs.dev/in at its root, every other name of the same
// server still serves this station's own page, and the station's own doors
// (/api/, /rns, /lib/) stay the station's on every name.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/station/station_web_server_io.dart';
import 'package:xprs_server/http/portal_site.dart';
import 'package:xprs_server/web/embedded_page.dart';
import 'package:xprs_server/web/portal_shell.dart';

WebChatApi _api() => WebChatApi(
      publicRows: (
              {sinceMs,
              untilMs,
              required types,
              from,
              visitor,
              room,
              required limit}) =>
          [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
    );

void main() {
  test('the app in the program is web/shell/ (run tool/sync_shell.sh if this '
      'fails)', () {
    for (final n in portalShellNames) {
      expect(portalShell(n), File('web/shell/$n').readAsBytesSync(),
          reason: 'web/shell/$n is stale in the program: '
              'run tool/sync_shell.sh');
    }
    // The looking page is the site's, with the one line that says where the
    // app's own files are rewritten for this base.
    final page = utf8.decode(portalShell('index.html'));
    expect(page, contains("window.XPRS_IN_BASE='/';"));
    expect(page, isNot(contains("window.XPRS_IN_BASE='/in/';")));
    final manifest =
        jsonDecode(utf8.decode(portalShell('manifest.webmanifest')))
            as Map<String, Object?>;
    expect(manifest['scope'], '/');
    expect(manifest['start_url'], '/');
  });

  test('the portal host serves the app; every other name the station\'s page',
      () async {
    final page = Uint8List.fromList(utf8.encode('<html>the station</html>'));
    final libs = embeddedLibs();
    final site = PortalSite(host: 'xprs.chat', page: page, libs: libs);
    final srv = StationWebServer(
        api: _api(), page: page, libs: libs, extra: site.serve);
    await srv.start(port: 0, address: '127.0.0.1');
    final http = HttpClient()..autoUncompress = true;
    try {
      Future<(int, List<int>, String?)> get(String p,
          {String host = 'xprs.chat'}) async {
        final q = await http.get('127.0.0.1', srv.port, p);
        q.headers.set(HttpHeaders.hostHeader, host);
        final r = await q.close();
        final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
        return (r.statusCode, body, r.headers.contentType?.mimeType);
      }
      Future<String> text(String p, {String host = 'xprs.chat'}) async =>
          utf8.decode((await get(p, host: host)).$2);

      // The app's root, and a station, a group and a person by name: all the
      // looking page, answered 200 (this page IS the app, not a miss).
      final looking = utf8.decode(portalShell('index.html'));
      for (final p in ['/', '/index.html', '/X3N5K5', '/x3n5k5/', '/g/lisboa']) {
        final (code, body, type) = await get(p);
        expect(code, 200, reason: p);
        expect(utf8.decode(body), looking, reason: p);
        expect(type, 'text/html', reason: p);
      }

      // The app's own files, and the two the binary already carried.
      expect((await get('/shell.js')).$3, 'text/javascript');
      expect((await get('/rns.js')).$1, 200);
      expect((await get('/icons/icon-192.png')).$1, 200);
      expect((await get('/manifest.webmanifest')).$1, 200);
      expect(await text('/portal.html'), '<html>the station</html>');

      // Its own name as the gateway, and a hash per file for sw.js.
      final gw = jsonDecode(await text('/gateways.json'));
      expect(gw['gateways'], ['wss://xprs.chat/rns']);
      final v = jsonDecode(await text('/version.json')) as Map<String, Object?>;
      final files = (v['files'] as Map).cast<String, String>();
      expect(files.keys, contains('/shell.js'));
      expect(files.keys, contains('/portal.html'));
      expect(files.keys, contains('/lib/leaflet.min.js'));
      expect(files['/shell.js']!.length, 64);

      // The station's own doors, on this name too.
      expect((await get('/lib/leaflet.min.css')).$1, 200);
      expect((await get('/api/nothing')).$1, isNot(200));

      // www. before it is habit, not a second site: one origin, one app.
      {
        final q = await http.get('127.0.0.1', srv.port, '/X3N5K5');
        q.headers.set(HttpHeaders.hostHeader, 'www.xprs.chat');
        q.followRedirects = false;
        final r = await q.close();
        await r.drain<void>();
        expect(r.statusCode, 301);
        expect(r.headers.value(HttpHeaders.locationHeader),
            'https://xprs.chat/X3N5K5');
      }

      // Every other name of the same server is untouched.
      final (code, body, _) = await get('/', host: 'x3n5k5.xprs.dev');
      expect(code, 200);
      expect(utf8.decode(body), '<html>the station</html>');
      final miss = await get('/X3N5K5', host: 'x3n5k5.xprs.dev');
      expect(miss.$1, 404);
    } finally {
      http.close(force: true);
      await srv.stop();
    }
  });
}
