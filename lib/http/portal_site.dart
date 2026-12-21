/*
 * The portal on a name of its own: xprs.chat.
 *
 * xprs.dev/in is the app a browser opens to reach ANY station over Reticulum
 * (site in/, portal/docs/plan-browser-reticulum.md): the looking page finds
 * the station, in/shell.js opens the link and checks its proof, and the
 * portal page takes the document over. It is all static, so a station can
 * serve it itself, and then the address is as short as the name is:
 * xprs.chat/X3N5K5, xprs.chat/g/<group>, xprs.chat/ for the visitor's own.
 *
 * Set `portal_host` and this answers that one name; every other name of the
 * station is unchanged and still gets the station's own web chat page. The
 * files come out of the binary (lib/web/portal_shell.dart, built from the
 * site by tool/sync_shell.sh), except the two the binary already carries for
 * the station itself: the portal page and the map's libraries, which are
 * served here from those same bytes rather than a second copy.
 *
 * No rule of the visitor API lives here: `/api/...`, `/rns` and `/lib/...`
 * are the station's own doors on every name, and this hands them back.
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../web/portal_shell.dart';

class PortalSite {
  PortalSite({
    required this.host,
    required Uint8List page,
    required Map<String, Uint8List> libs,
  })  : _page = page,
        _pageGz = Uint8List.fromList(gzip.encode(page)),
        _libs = libs;

  /// The one name this answers, lower case, as the config gives it.
  final String host;

  /// `www.` before it, where a visitor typed that out of habit: sent to the
  /// name itself, so the app has ONE origin and one installed copy.
  String get wwwHost => 'www.$host';
  final Uint8List _page;
  final Uint8List _pageGz;
  final Map<String, Uint8List> _libs;
  String? _version;

  /// A name that may be a station, a group or a person: the looking page
  /// takes it from the address and says what it found. The same shape as the
  /// site's 404.html, which answers for xprs.dev.
  static final _name = RegExp(r'^/(?:g/)?[a-z0-9][a-z0-9_-]{0,15}/?$',
      caseSensitive: false);

  /// The station's own doors, on this name as on every other.
  static bool _stations(String path) =>
      path == '/rns' ||
      path.startsWith('/api/') ||
      path.startsWith('/lib/') ||
      path.startsWith('/.well-known/');

  /// True when this answered the request. Wired as StationWebServer.extra.
  Future<bool> serve(HttpRequest req) async {
    final asked = (req.headers.host ?? '').toLowerCase();
    if (asked != host && asked != wwwHost) return false;
    if (req.method != 'GET' && req.method != 'HEAD') return false;
    final path = req.uri.path;
    if (_stations(path)) return false;
    if (asked == wwwHost) {
      await req.response.redirect(Uri.parse('https://$host${req.uri}'),
          status: HttpStatus.movedPermanently);
      return true;
    }

    // The portal page and the version list are made from what the binary
    // already carries, so neither is a second copy of anything.
    if (path == '/portal.html') {
      await _send(req, _pageGz, 'text/html; charset=utf-8', day: true);
      return true;
    }
    if (path == '/version.json') {
      await _send(req, _gz(utf8.encode(_versionJson())),
          'application/json; charset=utf-8');
      return true;
    }
    // Which gateway a browser here reaches Reticulum through: this station,
    // on this same name, so the app asks nobody else to open its link.
    if (path == '/gateways.json') {
      final j = jsonEncode({
        'gateways': ['wss://$host/rns'],
      });
      await _send(req, _gz(utf8.encode(j)), 'application/json; charset=utf-8');
      return true;
    }

    final gz = portalShellGz(path == '/' || path == '/index.html'
        ? 'index.html'
        : path.substring(1));
    if (gz != null) {
      final name = path == '/' ? 'index.html' : path.substring(1);
      // The looking page and the worker are read again every visit; the rest
      // is named in version.json and kept by its hash.
      final day = name != 'index.html' && name != 'sw.js';
      await _send(req, gz, _type(name), day: day);
      return true;
    }

    // Every other address on this name is a station, a group or a person to
    // look for: the looking page says which, and says so honestly when it
    // cannot be found. It answers 200, not 404: this page is the app.
    if (_name.hasMatch(path)) {
      await _send(req, portalShellGz('index.html')!, 'text/html; charset=utf-8');
      return true;
    }
    return false;
  }

  /// A hash per file, as sw.js reads it to keep the app on the device and
  /// fetch only what changed. The same list as the site's tool/sync_in.sh,
  /// at this base. Not listed: sw.js, the manifest and the icons, which the
  /// browser fetches itself, and this list.
  String _versionJson() {
    final v = _version;
    if (v != null) return v;
    final files = <String, String>{};
    for (final n in const [
      'favicon.svg',
      'index.html',
      'shell.js',
      'xprs_packet.js',
      'rns.js',
      'logo-font.css',
    ]) {
      files['/$n'] = sha256.convert(portalShell(n)).toString();
    }
    files['/portal.html'] = sha256.convert(_page).toString();
    // gateways.json is made for this name, so its hash is of what is served.
    files['/gateways.json'] = sha256
        .convert(utf8.encode(jsonEncode({
          'gateways': ['wss://$host/rns'],
        })))
        .toString();
    for (final e in _libs.entries) {
      files['/lib/${e.key}'] =
          sha256.convert(gzip.decode(e.value)).toString();
    }
    return _version = jsonEncode({'files': files});
  }

  static Uint8List _gz(List<int> bytes) =>
      Uint8List.fromList(gzip.encode(bytes));

  static String _type(String name) {
    if (name.endsWith('.html')) return 'text/html; charset=utf-8';
    if (name.endsWith('.js')) return 'text/javascript; charset=utf-8';
    if (name.endsWith('.css')) return 'text/css; charset=utf-8';
    if (name.endsWith('.json')) return 'application/json; charset=utf-8';
    if (name.endsWith('.webmanifest')) return 'application/manifest+json';
    if (name.endsWith('.svg')) return 'image/svg+xml';
    if (name.endsWith('.png')) return 'image/png';
    return 'application/octet-stream';
  }

  /// [gz] is the file gzipped; a browser that does not take gzip gets it
  /// unpacked here, as the station's own `/lib/` answers do.
  Future<void> _send(HttpRequest req, Uint8List gz, String type,
      {bool day = false}) async {
    final res = req.response;
    final takesGzip =
        (req.headers.value(HttpHeaders.acceptEncodingHeader) ?? '')
            .toLowerCase()
            .contains('gzip');
    final body = takesGzip ? gz : Uint8List.fromList(gzip.decode(gz));
    res.headers
      ..set(HttpHeaders.contentTypeHeader, type)
      ..contentLength = body.length
      ..set(HttpHeaders.cacheControlHeader,
          day ? 'public, max-age=86400' : 'no-cache');
    if (takesGzip) res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
    if (req.method != 'HEAD') res.add(body);
    await res.close();
  }
}
