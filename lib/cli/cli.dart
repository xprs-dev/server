/*
 * Command line: `xprs-server [command] [options]`. No command means `run`,
 * so every pre-config invocation (`xprs-server --http-port 8080`) still works.
 *
 * Only flags the person actually typed become overrides (wasParsed), so a
 * flag's default never hides a value from the config file.
 */
import 'package:args/args.dart';

import '../autostart/autostart.dart';
import '../config/server_config.dart';

const commands = <String, String>{
  'run': 'run the server (the default)',
  'setup':
      'install or reconfigure the station on this machine, asking on the terminal',
  'maps': 'show the world maps: downloaded, downloading, or failed',
  'init-config': 'write a commented config file (--config PATH, --force)',
  'print-config': 'show the options in effect and where each came from',
  'install-service':
      'only (re)write and start the boot service, asking nothing (--system or --user, --dry-run)',
  'uninstall-service': 'remove the boot service (--system or --user)',
  'service-status': 'show whether the boot service is running',
  'first-run':
      'seed identity, owners and quota into the data directory (setup runs it)',
  'update': 'install a newer release from GitHub (--dry-run: only look)',
  'names-release':
      'free a station name whose key was lost: names-release X3ABCD',
  'sign':
      'sign packets as the station: one canonical wire a line on stdin, the signed wire on stdout',
  'collection':
      'write or read a collection (a sealed .zx), signed as the station: collection help',
  'bot': 'the bots this station runs, with the service stopped: bot help',
  'torrents':
      'your own torrents on this machine, beside the station: list, get, keep, share (help shows the commands)',
  'wapps': 'the wapps of the terminal: wapps load NAME or FILE.wapp, wapps unload NAME',
};

/// Commands that take any number of arguments after their name.
const _withArguments = {'collection', 'bot', 'wapps'};

/// Commands that take one argument after their name.
const _withArgument = {'names-release'};

class Invocation {
  Invocation({
    required this.command,
    required this.overrides,
    required this.configPath,
    required this.help,
    required this.dryRun,
    required this.force,
    required this.scope,
    required this.version,
    this.argument,
    this.arguments = const [],
    this.callsignLength,
    this.nsecFile,
    this.owners,
    this.quotaGb,
    this.maps,
    this.mapsDir,
    this.replaceIdentity = false,
    this.noInput = false,
  });

  final String command;

  /// Config keys (snake_case) given on the command line.
  final Map<String, Object?> overrides;
  final String? configPath;
  final bool help;
  final bool dryRun;
  final bool force;

  /// Null when neither --system nor --user was given.
  final ServiceScope? scope;

  /// --version: print the version and stop.
  final bool version;

  /// The argument of a command that takes one (names-release X3ABCD).
  final String? argument;

  /// The arguments of a command that takes several (collection add ...).
  final List<String> arguments;

  /// Setup / first-run choices. Null means "use the default" or "not given".
  final int? callsignLength;
  final String? nsecFile;

  /// npubs given with --owner (repeatable); ['none'] clears the owners.
  final List<String>? owners;
  final int? quotaGb;
  final bool? maps;
  final String? mapsDir;
  final bool replaceIdentity;
  final bool noInput;
}

ArgParser buildParser() => ArgParser()
  ..addOption('config', help: 'config file (default: search, see init-config)')
  ..addOption('http-port', help: 'web chat port (default 80)')
  ..addOption(
    'http-address',
    help: 'web chat address (default ::, IPv4 and IPv6)',
  )
  ..addOption('rns-port', help: 'Reticulum TCP port (default 4242)')
  ..addMultiOption(
    'hub',
    help: 'uplink host[:port], repeatable (default: the core list)',
  )
  ..addMultiOption(
    'collection-file',
    help: 'serve this collection (a sealed .zx), repeatable',
  )
  ..addMultiOption(
    'keep-collection',
    help: 'keep a copy of a collection: "ID HOLDER /path.zx", repeatable',
  )
  ..addMultiOption(
    'meshtastic-mqtt',
    help: 'listen on Meshtastic\'s MQTT broker for XPRS wires, per region '
        '(EU_868, US, ...), repeatable',
  )
  ..addMultiOption(
    'also-name',
    help: 'another name that points at this server (hub1.xprs.dev), put on '
        'its certificate after its own name, repeatable',
  )
  ..addMultiOption(
    'email-domain',
    help: 'take e-mail for this domain as a gateway into XPRS '
        '(<callsign>@<domain>), repeatable',
  )
  ..addOption('email-port', help: 'SMTP port of the e-mail gateway (default 25)')
  ..addOption('ssh-port', help: 'port of the SSH door (default 2222, 0 closes it)')
  ..addOption('email-send', help: 'Mail to other domains: off, on or mock (default off)')
  ..addOption(
    'portal-host',
    help: 'serve the portal app (xprs.dev/in) at the root of this name of '
        'this server, instead of the station\'s own page (xprs.chat)',
  )
  ..addMultiOption(
    'share-dir',
    help: 'share this directory read-only as an XPRS folder, repeatable',
  )
  ..addOption('nickname', help: 'station name (default: none, the callsign alone)')
  ..addOption('data-dir', help: "the server's own HOME (identity, archive)")
  ..addFlag(
    'public-archive',
    help: 'keep public history for others (default on)',
    defaultsTo: null,
  )
  // The old name, read as the new one (server_config.dart formerOptionNames).
  ..addFlag('public-archiver', defaultsTo: null, hide: true)
  ..addFlag(
    'public-moderators',
    help: "honour the public rooms' moderators listed at xprs.dev (default on)",
    defaultsTo: null,
  )
  ..addOption('log-file', help: 'also append the log to this file')
  ..addFlag(
    'public-name',
    help: 'nip.io name + Let\'s Encrypt HTTPS when reachable (default on)',
  )
  ..addOption('https-port', help: 'HTTPS port (default 443)')
  ..addFlag('upnp', help: 'ask the router to open ports 80/443 (default on)')
  ..addFlag(
    'lan',
    help:
        'use the local network: UDP 4242 and Reticulum LAN discovery '
        '(default on)',
  )
  ..addOption('acme-email', help: "Let's Encrypt contact (optional)")
  ..addFlag(
    'acme-staging',
    negatable: false,
    help: "Let's Encrypt staging CA (testing)",
  )
  ..addOption(
    'auto-update',
    allowed: ['stable', 'beta', 'off'],
    help: 'which releases `update` installs (default stable)',
  )
  ..addOption(
    'update-repo',
    help: 'GitHub repository with the releases (default xprs-dev/server)',
  )
  ..addOption(
    'names-keeper',
    help:
        'the keeper that names this station (default https://names.xprs.dev; "" for none)',
  )
  ..addFlag('version', negatable: false, help: 'print the version')
  ..addFlag('system', negatable: false, help: 'service for the whole machine')
  ..addFlag('user', negatable: false, help: 'service for this user only')
  ..addFlag('dry-run', negatable: false, help: 'show what would change')
  ..addFlag(
    'force',
    negatable: false,
    help:
        'init-config: overwrite an existing file; update: install although '
        'Administration switched updates off',
  )
  ..addOption(
    'callsign-length',
    help: 'setup: callsign characters for a new station, 2-5 (default 4)',
  )
  ..addOption(
    'nsec-file',
    help:
        'setup: use the station key in this file (never typed on the command line)',
  )
  ..addMultiOption(
    'owner',
    help:
        'setup: an owner npub, repeatable up to 4; the first is also the web '
        'chat administrator ("none": claimed later)',
  )
  ..addOption('quota-gb', help: 'setup: archive quota in GB; 0 turns it off')
  ..addFlag(
    'maps',
    help: 'setup: host the world maps (about 150 GB)',
    defaultsTo: null,
  )
  ..addOption(
    'maps-dir',
    help: 'setup: where the maps live (default /srv/maps)',
  )
  ..addFlag(
    'replace-identity',
    negatable: false,
    help: 'setup --no-input: replace an existing station identity',
  )
  ..addFlag(
    'no-input',
    negatable: false,
    help: 'setup: ask nothing; flags and defaults decide',
  )
  ..addFlag('help', abbr: 'h', negatable: false);

String usage() {
  final cmds = commands.entries
      .map((e) => '  ${e.key.padRight(18)}${e.value}')
      .join('\n');
  return 'xprs-server [command] [options]\n\nCommands:\n$cmds\n\n'
      'Options:\n${buildParser().usage}';
}

/// Throws [ConfigException] (bad value, unknown command) or
/// [FormatException] (unknown flag, from package:args).
Invocation parseInvocation(List<String> argv) {
  final r = buildParser().parse(argv);
  final command = r.rest.isEmpty ? 'run' : r.rest.first;
  if (!commands.containsKey(command)) {
    throw ConfigException("unknown command '$command' (try --help)");
  }
  // It has words of its own, so it is understood before all of this.
  if (command == 'torrents') {
    throw ConfigException('torrents comes first: xprs-server torrents');
  }
  final takesOne = _withArgument.contains(command);
  final takesMany = _withArguments.contains(command);
  if (!takesMany && r.rest.length > (takesOne ? 2 : 1)) {
    throw ConfigException('one command at a time, got: ${r.rest.join(' ')}');
  }
  if (takesOne && r.rest.length != 2) {
    throw ConfigException('$command needs one argument: ${commands[command]}');
  }
  if ((r['system'] as bool) && (r['user'] as bool)) {
    throw ConfigException('--system and --user exclude each other');
  }

  final o = <String, Object?>{};
  int port(String flag, String key) {
    final s = r[flag] as String;
    final n = int.tryParse(s);
    if (n == null || n < 1 || n > 65535) {
      throw ConfigException("--$flag must be a port, 1-65535, got '$s'");
    }
    return o[key] = n;
  }

  if (r.wasParsed('http-port')) port('http-port', 'http_port');
  if (r.wasParsed('rns-port')) port('rns-port', 'rns_port');
  if (r.wasParsed('http-address')) o['http_address'] = r['http-address'];
  if (r.wasParsed('hub')) o['hubs'] = r['hub'];
  if (r.wasParsed('share-dir')) o['share_dirs'] = r['share-dir'];
  if (r.wasParsed('also-name')) o['also_names'] = r['also-name'];
  if (r.wasParsed('portal-host')) o['portal_host'] = r['portal-host'];
  if (r.wasParsed('email-domain')) o['email_domains'] = r['email-domain'];
  if (r.wasParsed('email-port')) port('email-port', 'email_port');
  if (r.wasParsed('ssh-port')) o['ssh_port'] = int.tryParse('${r['ssh-port']}') ?? -1;
  if (r.wasParsed('email-send')) o['email_send'] = r['email-send'];
  if (r.wasParsed('meshtastic-mqtt')) {
    o['meshtastic_mqtt'] = r['meshtastic-mqtt'];
  }
  if (r.wasParsed('collection-file')) o['collections'] = r['collection-file'];
  if (r.wasParsed('keep-collection')) {
    o['keep_collections'] = r['keep-collection'];
  }
  if (r.wasParsed('nickname')) o['nickname'] = r['nickname'];
  if (r.wasParsed('data-dir')) o['data_dir'] = r['data-dir'];
  if (r.wasParsed('public-archiver')) {
    o['public_archiver'] = r['public-archiver'];
  }
  if (r.wasParsed('public-archive')) {
    o['public_archive'] = r['public-archive'];
  }
  if (r.wasParsed('public-moderators')) {
    o['public_moderators'] = r['public-moderators'];
  }
  if (r.wasParsed('log-file')) o['log_file'] = r['log-file'];
  if (r.wasParsed('https-port')) port('https-port', 'https_port');
  for (final (flag, key) in [
    ('public-name', 'public_name'),
    ('upnp', 'upnp'),
    ('lan', 'lan'),
    ('acme-staging', 'acme_staging'),
  ]) {
    if (r.wasParsed(flag)) o[key] = r[flag];
  }
  if (r.wasParsed('acme-email')) o['acme_email'] = r['acme-email'];
  if (r.wasParsed('auto-update')) o['auto_update'] = r['auto-update'];
  if (r.wasParsed('update-repo')) o['update_repo'] = r['update-repo'];
  if (r.wasParsed('names-keeper')) o['names_keeper'] = r['names-keeper'];

  int? number(String flag, {int? min, int? max}) {
    final s = r[flag] as String;
    final n = int.tryParse(s);
    if (n == null || (min != null && n < min) || (max != null && n > max)) {
      final range = min == null
          ? ''
          : max == null
          ? ' >= $min'
          : ' $min-$max';
      throw ConfigException("--$flag must be a number$range, got '$s'");
    }
    return n;
  }

  final callsignLength = r.wasParsed('callsign-length')
      ? number('callsign-length', min: 2, max: 5)
      : null;
  final quotaGb = r.wasParsed('quota-gb') ? number('quota-gb', min: 0) : null;
  final maps = r['maps'] as bool?;
  final mapsDir = r.wasParsed('maps-dir') ? r['maps-dir'] as String : null;
  if (mapsDir != null && !mapsDir.startsWith('/')) {
    throw ConfigException('--maps-dir must be an absolute path');
  }
  final owners = r.wasParsed('owner') ? r['owner'] as List<String> : null;
  if (owners != null && owners.length > 4) {
    throw ConfigException('at most 4 --owner');
  }

  return Invocation(
    command: command,
    overrides: o,
    configPath: r['config'] as String?,
    help: r['help'] as bool,
    dryRun: r['dry-run'] as bool,
    force: r['force'] as bool,
    scope: (r['system'] as bool)
        ? ServiceScope.system
        : (r['user'] as bool)
        ? ServiceScope.user
        : null,
    version: r['version'] as bool,
    argument: takesOne ? r.rest[1] : null,
    arguments: takesMany ? r.rest.sublist(1) : const [],
    callsignLength: callsignLength,
    nsecFile: r.wasParsed('nsec-file') ? r['nsec-file'] as String : null,
    owners: owners,
    quotaGb: quotaGb,
    maps: maps,
    mapsDir: mapsDir,
    replaceIdentity: r['replace-identity'] as bool,
    noInput: r['no-input'] as bool,
  );
}
