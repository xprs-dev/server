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
  'init-config': 'write a commented config file (--config PATH, --force)',
  'print-config': 'show the options in effect and where each came from',
  'install-service': 'start at boot (--system or --user, --dry-run)',
  'uninstall-service': 'remove the boot service (--system or --user)',
  'service-status': 'show whether the boot service is running',
  'first-run': 'seed identity, administrator and quota before first start',
  'update': 'install a newer release from GitHub (--dry-run: only look)',
  'names-release':
      'free a station name whose key was lost: names-release X3ABCD',
  'sign':
      'sign packets as the station: one canonical wire a line on stdin, the signed wire on stdout',
  'collection':
      'write or read a collection (a sealed .zx), signed as the station: collection help',
};

/// Commands that take any number of arguments after their name.
const _withArguments = {'collection'};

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
    this.adminNpub,
    this.adminCallsign,
    this.archiveQuotaGb,
    this.setup = false,
    this.maps,
    this.mapsSource,
    this.mapsDir,
    this.forceSetup = false,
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

  /// First-run/setup choices. Null means "use the default" or "not given".
  final int? callsignLength;
  final String? nsecFile;
  final String? adminNpub;
  final String? adminCallsign;
  final int? archiveQuotaGb;
  final bool setup;
  final bool? maps;
  final String? mapsSource;
  final String? mapsDir;
  final bool forceSetup;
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
    'share-dir',
    help: 'share this directory read-only as an XPRS folder, repeatable',
  )
  ..addOption('nickname', help: 'station name (default "Archiver")')
  ..addOption('data-dir', help: "the server's own HOME (identity, archive)")
  ..addFlag(
    'public-archiver',
    help: 'keep public history for others (default on)',
    defaultsTo: null,
  )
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
    help: 'first-run: callsign characters to show, 2-5 (default 4)',
  )
  ..addOption(
    'nsec-file',
    help: 'first-run: read an existing station nsec from this file',
  )
  ..addOption(
    'admin-npub',
    help: 'first-run: npub of the web chat administrator',
  )
  ..addOption(
    'admin-callsign',
    help: 'first-run: exact administrator callsign (default X1 + first 4)',
  )
  ..addOption(
    'archive-quota-gb',
    help: 'first-run: archive quota in GB; 0 turns it off',
  )
  ..addFlag(
    'setup',
    negatable: false,
    help: 'install-service: run first-run before starting',
  )
  ..addFlag(
    'maps',
    help: 'install-service: install the existing map helper and share it',
    defaultsTo: null,
  )
  ..addOption(
    'maps-source',
    help: 'install-service: directory with the existing map tool files',
  )
  ..addOption(
    'maps-dir',
    help: 'install-service: where the map files live (default /srv/maps)',
  )
  ..addFlag(
    'force-setup',
    negatable: false,
    help: 'first-run: replace an existing station identity',
  )
  ..addFlag(
    'no-input',
    negatable: false,
    help: 'first-run: do not prompt; use defaults',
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
  if (r.wasParsed('collection-file')) o['collections'] = r['collection-file'];
  if (r.wasParsed('keep-collection')) {
    o['keep_collections'] = r['keep-collection'];
  }
  if (r.wasParsed('nickname')) o['nickname'] = r['nickname'];
  if (r.wasParsed('data-dir')) o['data_dir'] = r['data-dir'];
  if (r.wasParsed('public-archiver')) {
    o['public_archiver'] = r['public-archiver'];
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
  final archiveQuotaGb = r.wasParsed('archive-quota-gb')
      ? number('archive-quota-gb', min: 0)
      : null;
  final maps = r['maps'] as bool?;
  final mapsSource = r.wasParsed('maps-source')
      ? r['maps-source'] as String
      : null;
  final mapsDir = r.wasParsed('maps-dir') ? r['maps-dir'] as String : null;
  if (maps == true && mapsSource == null) {
    throw ConfigException('--maps needs --maps-source DIR');
  }
  if (maps == false && mapsSource != null) {
    throw ConfigException('--no-maps and --maps-source exclude each other');
  }
  if (mapsDir != null && !mapsDir.startsWith('/')) {
    throw ConfigException('--maps-dir must be an absolute path');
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
    adminNpub: r.wasParsed('admin-npub') ? r['admin-npub'] as String : null,
    adminCallsign: r.wasParsed('admin-callsign')
        ? r['admin-callsign'] as String
        : null,
    archiveQuotaGb: archiveQuotaGb,
    setup: r['setup'] as bool,
    maps: maps,
    mapsSource: mapsSource,
    mapsDir: mapsDir,
    forceSetup: r['force-setup'] as bool,
    noInput: r['no-input'] as bool,
  );
}
