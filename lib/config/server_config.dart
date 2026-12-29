/*
 * The server's options, layered: built-in default < config file < command
 * line. Every value remembers which layer it came from (`print-config`).
 *
 * The file is YAML so people can comment it. Keys are snake_case; the
 * matching command-line flags are the same words with dashes (http_port ->
 * --http-port). An unknown key is an error, not ignored: a typo in a config
 * file should not silently run the server on the wrong port.
 */
import 'dart:io';

import 'package:yaml/yaml.dart';

class ConfigException implements Exception {
  ConfigException(this.message);
  final String message;
  @override
  String toString() => message;
}

class ServerConfig {
  const ServerConfig._({
    required this.httpPort,
    required this.httpAddress,
    required this.rnsPort,
    required this.hubs,
    required this.nickname,
    required this.dataDir,
    required this.publicArchiver,
    required this.publicModerators,
    required this.logFile,
    required this.publicName,
    required this.httpsPort,
    required this.upnp,
    required this.lan,
    required this.acmeEmail,
    required this.acmeStaging,
    required this.autoUpdate,
    required this.updateRepo,
    required this.namesZone,
    required this.namesToken,
    required this.namesKeeper,
    required this.shareDirs,
    this.collections = const [],
    this.keepCollections = const [],
    this.meshtasticMqtt = const [],
    this.alsoNames = const [],
    this.index,
    this.portalHost,
    this.emailDomains = const [],
    this.emailPort = 25,
    this.sshPort = 2222,
    this.sshPublicPort = 0,
    this.emailSend = 'off',
    this.emailSendAs,
    this.emailRelay,
    this.emailRelayUser,
    this.emailRelayPassword,
    required this.sources,
  });

  final int httpPort;
  final String httpAddress;
  final int rnsPort;

  /// Uplinks as `host[:port]`. Empty: the core's own list.
  final List<String> hubs;

  final String nickname;

  /// The server's own HOME (identity, archive). Null: whatever HOME is.
  final String? dataDir;

  /// Keep public history for others (XPRS.md 12.9.4).
  final bool publicArchiver;

  /// Honour the removals of the public rooms' moderators, the keys listed
  /// at xprs.dev/moderators.json (XPRS.md 10.10.3).
  final bool publicModerators;

  /// Also append the log here. Null: stdout only (the journal under systemd).
  final String? logFile;

  /// Find a public name (nip.io) and get a certificate when the internet can
  /// reach the server (lib/net/public_name.dart).
  final bool publicName;

  /// HTTPS port once there is a certificate.
  final int httpsPort;

  /// Ask the router (UPnP) to let ports 80 and 443 in.
  final bool upnp;

  /// Use the local network (XPRS on UDP 4242 and Reticulum's LAN discovery).
  /// Off for a hosted machine whose local network is a data centre's.
  final bool lan;

  /// Contact for the Let's Encrypt account. Null: none.
  final String? acmeEmail;

  /// Use Let's Encrypt's staging CA (testing; browsers do not trust it).
  final bool acmeStaging;

  /// Which GitHub releases `xprs-server update` installs: stable (releases
  /// marked latest, no pre-releases), beta (every release) or off.
  final String autoUpdate;

  /// The GitHub repository (`owner/name`) whose releases carry the binary.
  final String updateRepo;

  /// The names keeper (XPRS.md 13.0.3): the zone this server keeps for other
  /// stations (`xprs.dev`) and the deSEC token that writes it. Both set: this
  /// server is the keeper. Null: it is not.
  final String? namesZone;
  final String? namesToken;

  /// The keeper this station asks for its own name, `https://names.xprs.dev`.
  /// Empty: it asks none.
  final String namesKeeper;

  /// One of this server's names that serves the portal app instead of this
  /// station's own page (`xprs.chat`): the app from xprs.dev/in, at the root
  /// of that name, so a link to any station is as short as the name
  /// (`xprs.chat/X3N5K5`). Null: every name gets the station's page. The
  /// name must also be in [alsoNames] (or be the station's own), so it has a
  /// certificate. See lib/http/portal_site.dart.
  final String? portalHost;

  /// The domains this server takes e-mail for, as a gateway into XPRS
  /// (docs/plan-email.md in the app): mail to `<callsign>@<domain>` becomes
  /// XPRS mail for that callsign. The domain MX record must name this
  /// server. Empty: no e-mail.
  final List<String> emailDomains;

  /// The SMTP port the e-mail gateway listens on (25; below 1024 needs the
  /// service's CAP_NET_BIND_SERVICE, which the system service has).
  final int emailPort;

  /// The port of the SSH door (app docs/plan-ssh.md): people who enrolled
  /// terminal access from their phone log in here. 2222, because port 22
  /// is the machine own OpenSSH; the router maps the public 22 here. 0
  /// closes it.
  final int sshPort;

  /// The port people use from outside when the router maps another one to
  /// [sshPort], told to those who set up access. 0: the same.
  final int sshPublicPort;

  /// Writing mail out to other domains: `off`, or `mock`, which records
  /// what it would send (the test API, `/api/email/sent` on this machine)
  /// and delivers nothing. Mail between people of [emailDomains] stays
  /// inside XPRS either way.
  final String emailSend;

  /// The domain mail to other domains is from, when `email_domains` is not
  /// trusted yet; a server with a name of its own (`<callsign>.xprs.dev`)
  /// can use that.
  final String? emailSendAs;

  /// `host:port` of a server that sends mail on to other domains, with its
  /// login; null sends straight to each domain. Never used without TLS.
  final String? emailRelay;
  final String? emailRelayUser;
  final String? emailRelayPassword;

  /// Directories shared read-only as XPRS folders (XPRS.md 7.7.3): every
  /// file in them is held, readable in ranges over HTTP and Reticulum, and
  /// listed in a signed folder (`/srv/maps`). Empty: none.
  final List<String> shareDirs;

  /// Collections served (docs/plan-collections.md): each a sealed `.zx`
  /// whose files are held and readable in ranges over HTTP, Reticulum and
  /// Bluetooth, like a shared directory's. Empty: none.
  final List<String> collections;

  /// Collections this station keeps a whole copy of, from another station:
  /// each `ID HOLDER /path.zx` (the collection's id, `xprs-server collection
  /// id`; the station that holds it; where the copy lives). The copy is
  /// served like `collections`, and each new version's tail is fetched.
  final List<({String id, String holder, String path})> keepCollections;

  /// Meshtastic regions whose MQTT feed this server listens to for XPRS
  /// wires that stock gateways uploaded (`EU_868`, `US`, ...): an XPRS entry
  /// for people with no internet of their own (app docs/plan-mqtt.md). It
  /// downloads the region's LongFast feed, about 60-70 MB an hour for
  /// EU_868, and publishes nothing. Empty: off. Few are needed.
  final List<String> meshtasticMqtt;

  /// More names that point at this server (DNS is the operator's), such as
  /// a hub's own name: tested from outside and added to the certificate
  /// after the station's own name, which stays its published address.
  final List<String> alsoNames;

  /// The key (npub) of the canonical index of callsigns this station goes by
  /// (XPRS.md 6.4.2), for a network of its own; null: hub1, everybody's.
  final String? index;

  /// key -> 'default' | the config file's path | 'command line'.
  final Map<String, String> sources;

  static const keys = <String>[
    'http_port',
    'http_address',
    'rns_port',
    'hubs',
    'nickname',
    'data_dir',
    'public_archive',
    'public_moderators',
    'log_file',
    'public_name',
    'https_port',
    'upnp',
    'lan',
    'acme_email',
    'acme_staging',
    'auto_update',
    'update_repo',
    'names_zone',
    'names_token',
    'names_keeper',
    'share_dirs',
    'collections',
    'keep_collections',
    'meshtastic_mqtt',
    'also_names',
    'index',
    'portal_host',
    'email_domains',
    'email_port',
    'ssh_port',
    'ssh_public_port',
    'email_send',
    'email_send_as',
    'email_relay',
    'email_relay_user',
    'email_relay_password',
  ];

  /// A new station's name: none. Its owner gives one (setup asks, or
  /// `nickname:`); until then the callsign alone is how it is known, rather
  /// than every server wearing the same word.
  static const defaultNickname = '';

  /// Names servers were given by default before, never chosen by an
  /// operator ("XPRS server" until 2026-11-25, then "Archiver" until
  /// 2026-12-07): a station still called one loses it, unless its config
  /// names it.
  static const formerDefaultNicknames = {'XPRS server', 'Archiver'};

  static const _defaults = <String, Object?>{
    'http_port': 80,
    'http_address': '::',
    'rns_port': 4242,
    'hubs': <String>[],
    'nickname': defaultNickname,
    'data_dir': null,
    'public_archive': true,
    'public_moderators': true,
    'log_file': null,
    'public_name': true,
    'https_port': 443,
    'upnp': true,
    'lan': true,
    'acme_email': null,
    'acme_staging': false,
    'auto_update': 'stable',
    'update_repo': 'xprs-dev/server',
    'names_zone': null,
    'names_token': null,
    'names_keeper': 'https://names.xprs.dev',
    'share_dirs': <String>[],
    'collections': <String>[],
    'keep_collections': <({String id, String holder, String path})>[],
    'meshtastic_mqtt': <String>[],
    'also_names': <String>[],
    'index': null,
    'portal_host': null,
    'email_domains': <String>[],
    'email_port': 25,
    'ssh_port': 2222,
    'ssh_public_port': 0,
    'email_send': 'off',
    'email_send_as': null,
    'email_relay': null,
    'email_relay_user': null,
    'email_relay_password': null,
  };

  /// Layers [file] then [cli] over the defaults. Both maps use the snake_case
  /// keys; [fileName] names the file in messages and in [sources].
  static ServerConfig resolve({
    Map<String, Object?> file = const {},
    String fileName = 'config file',
    Map<String, Object?> cli = const {},
  }) {
    final values = Map<String, Object?>.of(_defaults);
    final src = {for (final k in keys) k: 'default'};
    void layer(Map<String, Object?> m, String from) {
      final clean = _validate(_formerNamesRead(m), from);
      for (final e in clean.entries) {
        values[e.key] = e.value;
        src[e.key] = from;
      }
    }

    layer(file, fileName);
    layer(cli, 'command line');
    return ServerConfig._(
      httpPort: values['http_port'] as int,
      httpAddress: values['http_address'] as String,
      rnsPort: values['rns_port'] as int,
      hubs: List<String>.unmodifiable(values['hubs'] as List<String>),
      nickname: values['nickname'] as String,
      dataDir: values['data_dir'] as String?,
      publicArchiver: values['public_archive'] as bool,
      publicModerators: values['public_moderators'] as bool,
      logFile: values['log_file'] as String?,
      publicName: values['public_name'] as bool,
      httpsPort: values['https_port'] as int,
      upnp: values['upnp'] as bool,
      lan: values['lan'] as bool,
      acmeEmail: values['acme_email'] as String?,
      acmeStaging: values['acme_staging'] as bool,
      autoUpdate: values['auto_update'] as String,
      updateRepo: values['update_repo'] as String,
      namesZone: values['names_zone'] as String?,
      namesToken: values['names_token'] as String?,
      namesKeeper: values['names_keeper'] as String,
      shareDirs: List<String>.unmodifiable(
        values['share_dirs'] as List<String>,
      ),
      collections: List<String>.unmodifiable(
        values['collections'] as List<String>,
      ),
      keepCollections: List.unmodifiable(
        values['keep_collections']
            as List<({String id, String holder, String path})>,
      ),
      meshtasticMqtt: List<String>.unmodifiable(
        values['meshtastic_mqtt'] as List<String>,
      ),
      alsoNames: List<String>.unmodifiable(values['also_names'] as List<String>),
      index: values['index'] as String?,
      portalHost: values['portal_host'] as String?,
      emailDomains:
          List<String>.unmodifiable(values['email_domains'] as List<String>),
      emailPort: values['email_port'] as int,
      sshPort: values['ssh_port'] as int,
      sshPublicPort: values['ssh_public_port'] as int,
      emailSend: values['email_send'] as String,
      emailSendAs: values['email_send_as'] as String?,
      emailRelay: values['email_relay'] as String?,
      emailRelayUser: values['email_relay_user'] as String?,
      emailRelayPassword: values['email_relay_password'] as String?,
      sources: Map.unmodifiable(src),
    );
  }

  /// One line per option with where it came from, for `print-config`.
  String describe() {
    final v = <String, Object?>{
      'http_port': httpPort,
      'http_address': httpAddress,
      'rns_port': rnsPort,
      'hubs': hubs.isEmpty ? "[] (the core's list)" : hubs,
      'nickname': nickname,
      'data_dir': dataDir ?? '(HOME as it is)',
      'public_archive': publicArchiver,
      'public_moderators': publicModerators,
      'log_file': logFile ?? '(stdout only)',
      'public_name': publicName,
      'https_port': httpsPort,
      'upnp': upnp,
      'lan': lan,
      'acme_email': acmeEmail ?? '(none)',
      'acme_staging': acmeStaging,
      'auto_update': autoUpdate,
      'update_repo': updateRepo,
      'names_zone': namesZone ?? '(not a keeper)',
      // Never the token itself: print-config goes to terminals and logs.
      'names_token': namesToken == null ? '(none)' : '(set)',
      'names_keeper': namesKeeper.isEmpty ? '(none)' : namesKeeper,
      'share_dirs': shareDirs.isEmpty ? '(none)' : shareDirs,
      'collections': collections.isEmpty ? '(none)' : collections,
      'keep_collections': keepCollections.isEmpty
          ? '(none)'
          : [for (final k in keepCollections) '${k.id} ${k.holder} ${k.path}'],
      'meshtastic_mqtt': meshtasticMqtt.isEmpty ? '(off)' : meshtasticMqtt,
      'also_names': alsoNames.isEmpty ? '(none)' : alsoNames,
      'index': index ?? '(hub1)',
      'portal_host': portalHost ?? '(none)',
      'email_domains': emailDomains.isEmpty ? '(off)' : emailDomains,
      'email_port': emailPort,
      'ssh_port': sshPort == 0 ? '0 (closed)' : sshPort,
      'ssh_public_port': sshPublicPort == 0 ? '0 (the same)' : sshPublicPort,
      'email_send': emailSend,
      'email_send_as': emailSendAs ?? '(the domain of the writer)',
      'email_relay': emailRelay ?? '(none)',
      'email_relay_user': emailRelayUser ?? '(none)',
      // Never the password itself: print-config goes to terminals and logs.
      'email_relay_password': emailRelayPassword == null ? '(none)' : '(set)',
    };
    final w = keys.fold<int>(0, (m, k) => k.length > m ? k.length : m);
    return [
      for (final k in keys) '${k.padRight(w)}  ${v[k]}   [${sources[k]}]',
    ].join('\n');
  }
}

/// Options renamed, old name to new. A config file or a command line written
/// before the rename keeps working: the old name is read as the new one, and
/// the new one wins when both are given. New installations write the new
/// name only. `public_archiver` became `public_archive` on 2026-12-19, when
/// the machine was renamed from "archiver" to "archive" in everything people
/// read (app docs/renaming-archive.md). Kept as long as servers configured
/// before then run: unlike the API's old path, a config file is never
/// rewritten by an update.
const formerOptionNames = <String, String>{'public_archiver': 'public_archive'};

Map<String, Object?> _formerNamesRead(Map<String, Object?> m) {
  if (!formerOptionNames.keys.any(m.containsKey)) return m;
  final out = Map<String, Object?>.of(m);
  formerOptionNames.forEach((old, now) {
    final v = out.remove(old);
    if (!m.containsKey(old) || out.containsKey(now)) return;
    out[now] = v;
  });
  return out;
}

Map<String, Object?> _validate(Map<String, Object?> m, String from) {
  final out = <String, Object?>{};
  for (final e in m.entries) {
    final k = e.key;
    final v = e.value;
    if (!ServerConfig.keys.contains(k)) {
      throw ConfigException(
        "$from: unknown option '$k' "
        '(valid: ${ServerConfig.keys.join(', ')})',
      );
    }
    if (v == null) continue; // a key left empty means "not set"
    ConfigException bad(String want) =>
        ConfigException("$from: '$k' must be $want, got '$v'");
    switch (k) {
      case 'http_port':
      case 'https_port':
      case 'rns_port':
      case 'email_port':
        if (v is! int || v < 1 || v > 65535) throw bad('a port, 1-65535');
        out[k] = v;
      case 'ssh_port':
      case 'ssh_public_port':
        if (v is! int || v < 0 || v > 65535) throw bad('a port, 0-65535');
        out[k] = v;
      case 'public_archive':
      case 'public_moderators':
      case 'public_name':
      case 'upnp':
      case 'lan':
      case 'acme_staging':
        if (v is! bool) throw bad('true or false');
        out[k] = v;
      case 'email_send':
        final m = '$v'.trim().toLowerCase();
        // YAML reads a bare on / off as text here, some writers as a bool.
        final w = m == 'true' ? 'on' : (m == 'false' ? 'off' : m);
        if (w != 'off' && w != 'on' && w != 'mock') throw bad('off, on or mock');
        out[k] = w;
      case 'email_send_as':
        final d = '$v'.trim().toLowerCase();
        if (!RegExp(r'^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$').hasMatch(d)) {
          throw bad('a domain, for example x3abcd.xprs.dev');
        }
        out[k] = d;
      case 'email_relay':
        if (!RegExp(r'^[A-Za-z0-9.-]+:\d{1,5}$').hasMatch('$v'.trim())) {
          throw bad('host:port, for example smtp.example.org:587');
        }
        out[k] = '$v'.trim();
      case 'email_relay_user':
        out[k] = '$v'.trim();
      case 'email_relay_password':
        // Not repeated in the error.
        if ('$v'.trim().isEmpty) {
          throw ConfigException("$from: '$k' is empty");
        }
        out[k] = '$v';
      case 'hubs':
        final list = v is List ? v : [v];
        final hubs = <String>[];
        for (final h in list) {
          if (h is! String || h.trim().isEmpty) {
            throw bad('a list of host or host:port');
          }
          hubs.add(h.trim());
        }
        out[k] = hubs;
      case 'share_dirs':
        final list = v is List ? v : [v];
        final dirs = <String>[];
        for (final d in list) {
          if (d is! String || !d.trim().startsWith('/')) {
            throw bad('a list of absolute directory paths');
          }
          dirs.add(d.trim().replaceFirst(RegExp(r'/+$'), ''));
        }
        out[k] = dirs;
      case 'also_names':
        final list = v is List ? v : [v];
        final names = <String>[];
        final host = RegExp(
            r'^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$');
        for (final n in list) {
          final l = n is String ? n.trim().toLowerCase() : '';
          if (!host.hasMatch(l)) {
            throw bad('a list of host names, such as hub1.xprs.dev');
          }
          if (!names.contains(l)) names.add(l);
        }
        out[k] = names;
      case 'email_domains':
        final list = v is List ? v : [v];
        final names = <String>[];
        final host = RegExp(
            r'^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$');
        for (final n in list) {
          final l = n is String ? n.trim().toLowerCase() : '';
          if (!host.hasMatch(l)) {
            throw bad('a list of domains, such as xprs.chat');
          }
          if (!names.contains(l)) names.add(l);
        }
        out[k] = names;
      case 'index':
        final n = '$v'.trim();
        if (!RegExp(r'^npub1[a-z0-9]{58}$').hasMatch(n)) {
          throw bad('the npub of the station whose word counts on callsigns');
        }
        out[k] = n;
      case 'portal_host':
        final l = v is String ? v.trim().toLowerCase() : '';
        if (!RegExp(r'^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+'
                r'[a-z]{2,63}$')
            .hasMatch(l)) {
          throw bad('one host name, such as xprs.chat');
        }
        out[k] = l;
      case 'meshtastic_mqtt':
        final list = v is List ? v : [v];
        final regions = <String>[];
        for (final r in list) {
          if (r is! String || !RegExp(r'^[A-Z0-9_]+$').hasMatch(r.trim())) {
            throw bad('a list of Meshtastic regions, such as EU_868 or US');
          }
          regions.add(r.trim());
        }
        out[k] = regions;
      case 'collections':
        final list = v is List ? v : [v];
        final files = <String>[];
        for (final f in list) {
          if (f is! String ||
              !f.trim().startsWith('/') ||
              !f.trim().endsWith('.zx')) {
            throw bad('a list of absolute paths of .zx files');
          }
          files.add(f.trim());
        }
        out[k] = files;
      case 'keep_collections':
        final list = v is List ? v : [v];
        final keeps = <({String id, String holder, String path})>[];
        for (final e in list) {
          final parts = e is String
              ? e.trim().split(RegExp(r'\s+'))
              : const <String>[];
          if (parts.length != 3 ||
              !parts[0].endsWith('.zx') ||
              !RegExp(
                r'^X[1-5][0-9A-Z]{2,5}$',
              ).hasMatch(parts[1].toUpperCase()) ||
              !parts[2].startsWith('/') ||
              !parts[2].endsWith('.zx')) {
            throw bad('a list of "ID HOLDER /path.zx"');
          }
          keeps.add((
            id: parts[0],
            holder: parts[1].toUpperCase(),
            path: parts[2],
          ));
        }
        out[k] = keeps;
      case 'acme_email':
        if (v is! String ||
            !RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(v.trim())) {
          throw bad('an e-mail address');
        }
        out[k] = v.trim();
      case 'auto_update':
        if (v is! String || !['stable', 'beta', 'off'].contains(v.trim())) {
          throw bad('stable, beta or off');
        }
        out[k] = v.trim();
      case 'update_repo':
        if (v is! String ||
            !RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$').hasMatch(v.trim())) {
          throw bad('a GitHub repository, owner/name');
        }
        out[k] = v.trim();
      case 'names_zone':
        if (v is! String ||
            !RegExp(
              r'^[a-z0-9-]+(\.[a-z0-9-]+)+$',
            ).hasMatch(v.trim().toLowerCase())) {
          throw bad('a domain name');
        }
        out[k] = v.trim().toLowerCase();
      case 'names_token':
        if (v is! String || v.trim().isEmpty) throw bad('the deSEC token');
        out[k] = v.trim();
      case 'names_keeper':
        if (v is! String) throw bad('an https:// address, or empty for none');
        final u = v.trim();
        if (u.isNotEmpty && !RegExp(r'^https?://[^/\s]+/?$').hasMatch(u)) {
          throw bad('an https:// address, or empty for none');
        }
        out[k] = u.isEmpty ? '' : u.replaceFirst(RegExp(r'/$'), '');
      case 'http_address':
      case 'nickname':
        if (v is! String || v.trim().isEmpty) throw bad('a non-empty string');
        out[k] = v.trim();
      default: // data_dir, log_file
        if (v is! String) throw bad('a path');
        if (v.trim().isNotEmpty) out[k] = v.trim();
    }
  }
  return out;
}

/// Reads a YAML config file into the snake_case map [ServerConfig.resolve]
/// takes. An empty file is an empty map.
Map<String, Object?> loadConfigFile(String path) {
  final String text;
  try {
    text = File(path).readAsStringSync();
  } on FileSystemException catch (e) {
    throw ConfigException(
      'cannot read $path: ${e.osError?.message ?? e.message}',
    );
  }
  final Object? doc;
  try {
    doc = loadYaml(text);
  } on YamlException catch (e) {
    throw ConfigException('$path: ${e.message}');
  }
  if (doc == null) return {};
  if (doc is! Map) throw ConfigException('$path: expected "key: value" lines');
  return {for (final e in doc.entries) '${e.key}': _plain(e.value)};
}

Object? _plain(Object? v) => v is YamlList ? [for (final x in v) _plain(x)] : v;

/// Where a config file is looked for, first match wins.
List<String> configSearchPaths({Map<String, String>? env, String? home}) {
  final e = env ?? Platform.environment;
  final h = home ?? e['HOME'];
  final xdg = e['XDG_CONFIG_HOME'];
  return [
    if (xdg != null && xdg.isNotEmpty) '$xdg/xprs-server/config.yaml',
    if (h != null && h.isNotEmpty) '$h/.config/xprs-server/config.yaml',
    '/etc/xprs-server/config.yaml',
  ];
}

/// The config file to use: [explicit] (--config) or $XPRS_SERVER_CONFIG must
/// exist; otherwise the first of [configSearchPaths] that does. Null: none,
/// which is fine - the defaults and the command line are enough.
String? findConfigFile({String? explicit, Map<String, String>? env}) {
  final e = env ?? Platform.environment;
  final named = explicit ?? e['XPRS_SERVER_CONFIG'];
  if (named != null && named.isNotEmpty) {
    if (!File(named).existsSync()) {
      throw ConfigException('config file not found: $named');
    }
    return named;
  }
  for (final p in configSearchPaths(env: e)) {
    if (File(p).existsSync()) return p;
  }
  return null;
}

/// Add [dir] to an existing config's `share_dirs` without rewriting the rest
/// of the file. Handles the forms the shipped config uses: an absent key, an
/// empty list, an inline list, a scalar, and a block list.
String addShareDirToYaml(String text, String dir) {
  final lines = text.split('\n');
  final key = RegExp(r'^([ \t]*)share_dirs:[ \t]*(.*)$');
  for (var i = 0; i < lines.length; i++) {
    final m = key.firstMatch(lines[i]);
    if (m == null) continue;
    final indent = m.group(1)!;
    final rest = m.group(2)!.trim();
    final item = '$indent  ';

    if (rest.isEmpty) {
      var j = i + 1;
      var last = i;
      while (j < lines.length) {
        final line = lines[j];
        if (line.trim().isEmpty) {
          j++;
          continue;
        }
        if (!line.startsWith(item)) break;
        final v = RegExp(
          r'^[ \t]*-\s*(.*)$',
        ).firstMatch(line)?.group(1)?.trim();
        if (v == null) break;
        if (v == dir || v == '"$dir"' || v == "'$dir'") return text;
        last = j;
        j++;
      }
      lines.insert(last + 1, '$item- $dir');
      return lines.join('\n');
    }

    if (rest == '[]') {
      lines[i] = '${indent}share_dirs:';
      lines.insert(i + 1, '$item- $dir');
      return lines.join('\n');
    }

    if (rest.startsWith('[') && rest.endsWith(']')) {
      final inner = rest.substring(1, rest.length - 1).trim();
      final values = [
        for (final v in inner.split(','))
          if (v.trim().isNotEmpty) v.trim(),
      ];
      if (values.contains(dir) ||
          values.contains('"$dir"') ||
          values.contains("'$dir'")) {
        return text;
      }
      lines[i] = '${indent}share_dirs:';
      for (var k = 0; k < values.length; k++) {
        lines.insert(i + 1 + k, '$item- ${values[k]}');
      }
      lines.insert(i + 1 + values.length, '$item- $dir');
      return lines.join('\n');
    }

    if (rest == dir || rest == '"$dir"' || rest == "'$dir'") return text;
    lines[i] = '${indent}share_dirs:';
    lines.insert(i + 1, '$item- $rest');
    lines.insert(i + 2, '$item- $dir');
    return lines.join('\n');
  }

  final sep = text.isEmpty || text.endsWith('\n') ? '' : '\n';
  return '$text$sep\nshare_dirs:\n  - $dir\n';
}

/// A commented starting file. [httpPort] and [dataDir] are written live when
/// given (the service installer does); everything else is shown as a comment
/// with its default, so the file documents every option.
String defaultConfigYaml({
  int httpPort = 80,
  String? dataDir,
  List<String> shareDirs = const [],
}) =>
    '''
# XPRS server configuration.
#
# Precedence: command-line flags > this file > built-in defaults.
# Every key has a matching flag (http_port -> --http-port).
# See what is in effect with:  xprs-server print-config

# Web chat: the port and the address it listens on. Ports below 1024 need
# the service's CAP_NET_BIND_SERVICE (the system service has it) or setcap.
http_port: $httpPort
# http_address: "::"           # all addresses, IPv4 and IPv6; 127.0.0.1 for
#                                this machine only

# A public name and HTTPS, automatically. When the internet can reach this
# server (tested by Let's Encrypt connecting to port 80), it takes a nip.io
# name made from its public address (2a02-908-...-d505.nip.io, or
# 178-202-105-29.nip.io), gets a Let's Encrypt certificate for it and serves
# HTTPS. Needs http_port 80. Nothing to register; renewed automatically.
# public_name: true
# https_port: 443
# Ask the home router (UPnP) to let ports 80 and 443 in, where it allows it.
# upnp: true
# Use the local network: XPRS on UDP 4242 and Reticulum's LAN discovery, so
# stations and phones on the same network find this one directly. Turn off on
# a hosted machine, where the "local network" is a data centre's.
# lan: true
# A contact for the Let's Encrypt account (expiry notices). Optional.
# acme_email: you@example.org
# Use Let's Encrypt's staging CA: for testing, browsers do not trust it.
# acme_staging: false

# Reticulum TCP port: accepts Reticulum clients and speaks XPRS as text.
# rns_port: 4242

# Uplinks to other Reticulum hubs, host or host:port (default port 4242).
# Leave empty to use the core's built-in list.
# hubs:
#   - rns.example.org:4242

# The station's name, used when its identity is first made. None by default:
# the callsign alone. setup asks for one.
# nickname: Rooftop Lisbon

# Keep public history for other stations (an archive).
# public_archive: true

# Honour the moderators of the Regional and Global rooms: a message removed
# by a key listed at https://xprs.dev/moderators.json is dropped from what
# this station keeps and serves. Off: their removals change nothing here.
# public_moderators: true

# Keep the program current from its GitHub releases. The service installer
# adds a timer that runs `xprs-server update` every six hours: a newer
# release is downloaded, its digest checked, installed and the service
# restarted; the old program comes back if the new one does not start.
#   stable  releases marked latest (no pre-releases)
#   beta    every release
#   off     never; update by hand with `xprs-server update`
# auto_update: stable
# update_repo: xprs-dev/server

# A name of its own, <callsign>.xprs.dev (XPRS.md 13.0.3): the station asks
# the names keeper, proving its key; nothing to register. Empty: no name.
# names_keeper: https://names.xprs.dev

# Keeping the zone for other stations (one server does this): the zone and
# the deSEC token that writes its records. The token is never printed.
# names_zone: xprs.dev
# names_token: ...

# Directories shared read-only as XPRS folders: every file is held and
# readable in ranges over HTTP and Reticulum, and the folder is published,
# signed by the station. Hashed once; the hashes are kept in the data dir.
${shareDirs.isEmpty ? '# share_dirs:\n#   - /srv/maps' : 'share_dirs:\n${shareDirs.map((d) => '  - $d').join('\n')}'}

# Collections served: sealed .zx archives whose files are held and readable
# in ranges over HTTP, Reticulum and Bluetooth (xprs-server collection help).
# collections:
#   - /srv/collections/maps.zx

# Collections kept from another station: "ID HOLDER /path.zx" each. The copy
# is served too, and every new version's tail is fetched and checked.
# keep_collections:
#   - "AbC...xyz.zx X3ABCD /srv/collections/maps.zx"

# An XPRS entry on Meshtastic's public MQTT broker: XPRS wires that stock
# Meshtastic gateways uploaded for people with no internet of their own are
# taken off the broker and sent on. One Meshtastic region each (EU_868, US,
# ...). It downloads the region's LongFast feed (about 60-70 MB an hour for
# EU_868) and publishes nothing. Off by default: a few servers are enough.
# meshtastic_mqtt:
#   - EU_868

# A network of its own, with no way to the others, has a canonical index of its
# own: the station (its npub) whose word counts on who holds a callsign. The
# three archives that station leans on stand in for it when it is gone. Leave it
# out on the network everybody shares, where it is hub1.
#
# index: npub1...

# More names that point at this server, such as a hub's own name. Each is
# tested from outside and added to the HTTPS certificate after the station's
# own name, which stays its published address. The DNS records are yours.
# also_names:
#   - hub1.xprs.dev

# One of this server's names that serves the portal app (xprs.dev/in) instead
# of this station's own page, at the root of that name: a link to any station
# is then as short as the name, xprs.chat/X3N5K5, and the app installs under
# it. Put the name in also_names too (or make it the station's own), so it
# gets a certificate. Every other name is unchanged.
# portal_host: xprs.chat

# Take e-mail for these domains, as a gateway into XPRS: mail to
# <callsign>@<domain> becomes XPRS mail for that callsign, sealed so only
# its holder reads it, and goes to their archives. Each domain MX record
# must name this server, and its port 25 must be reachable. Off by default.
# email_domains:
#   - xprs.chat
# The SMTP port (25 is what other mail servers connect to).
# email_port: 25
# Mail written to other domains: off, on (delivered), or mock (recorded for
# tests at /api/email/sent on this machine, never delivered). Mail between
# people of these domains stays inside XPRS either way. Before turning it on,
# the domain needs an SPF record naming this server: v=spf1 mx -all
# email_send: off
# A domain that is new, or on a blocklist, has its mail refused whatever the
# mail says: look it up at https://check.spamhaus.org before anything else.
# Until it is trusted, mail can leave under another name of this server, such
# as its own <callsign>.xprs.dev; answers to it arrive as well.
# email_send_as: x3abcd.xprs.dev
# Some mail providers refuse mail that comes straight from a home internet
# connection. A relay (the SMTP service of a mail provider or host) sends it
# on instead; the SPF record of the domain must then include that service.
# The login is used only over TLS and is never printed.
# email_relay: smtp.example.org:587
# email_relay_user: ...
# email_relay_password: ...

# The SSH door: XPRS in a terminal, as folders. People log in with
# `ssh <callsign>@<this server>` and their private key (nsec) as the password;
# `ssh <this server>` gives a newcomer an identity. No key is kept here. Port 22
# is usually this machine own OpenSSH, so the door listens on 2222 and the
# router maps the public port 22 to it. 0 closes it.
# ssh_port: 2222
# The port outside, when the router maps another one to it: what newcomers
# are told to come back with.
# ssh_public_port: 22

# The server's own data directory (identity, archive, settings). The core
# keeps its tree under HOME, so the server sets HOME to this.
${dataDir == null ? '# data_dir: /var/lib/xprs-server' : 'data_dir: $dataDir'}

# Also append the log to this file. Default: standard output (the journal
# under systemd). Under the system service it must be inside the data dir.
# log_file: /var/lib/xprs-server/server.log
''';
