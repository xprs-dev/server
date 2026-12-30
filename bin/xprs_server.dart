/*
 * xprs-server: the XPRS server edition.
 *
 *   xprs-server [command] [options]       (xprs-server --help)
 *
 * Commands: run (default), setup, maps, init-config, print-config,
 * install-service, uninstall-service, service-status, update. Options come from the command line, a
 * YAML config file and built-in defaults, in that order (lib/config).
 *
 * The core keeps its files under $HOME/.local/share/xprs (storage_paths.dart),
 * so the server runs with HOME set to its own data directory (the service
 * unit does this, or `data_dir` / --data-dir makes the server restart itself
 * that way): its identity and archive never mix with an operator's phone or
 * desktop profile on the same machine.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_canonical.dart';
import 'package:xprs_core/src/services/xprs/xprs_directory.dart';
import 'package:xprs_core/src/services/xprs/xprs_hosting.dart';
import 'package:xprs_core/src/services/xprs/xprs_primary.dart';
import 'package:xprs_core/src/services/xprs/xprs_triplicate.dart';
import 'package:xprs_core/src/services/bridges/terminal/xprs_terminal.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/names/desec_dns_io.dart';
import 'package:xprs_core/src/services/names/names_keeper.dart';
import 'package:xprs_core/src/services/names/xprs_port_probe_io.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/platform/stall_watch.dart';
import 'package:xprs_core/src/profile/profile_service.dart';
import 'package:xprs_core/src/profile/storage_paths.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_station_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_station_facts.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/station/rns_gateway_io.dart';
import 'package:xprs_core/src/services/station/station_host.dart';
import 'package:xprs_core/src/services/station/email/email_dkim_key_io.dart';
import 'package:xprs_core/src/services/station/email/email_listener_io.dart';
import 'package:xprs_core/src/services/station/email/email_outbound_io.dart'
    show EmailRelay;
import 'package:xprs_core/src/services/station/station_reach_io.dart';
import 'package:xprs_core/src/services/terminal/terminal_stats.dart';
import 'package:wapp_host/wapp_host.dart';
import 'package:xprs_server/watch/incidents.dart';
import 'package:xprs_server/watch/standstill.dart';
import 'package:xprs_server/wapps/person_kv.dart';
import 'package:xprs_server/wapps/person_wapp.dart';
import 'package:xprs_server/bots/bot_cli.dart';
import 'package:xprs_core/src/services/xprs/xprs_bot_archive.dart';
import 'package:xprs_server/autostart/autostart.dart';
import 'package:xprs_server/cli/cli.dart';
import 'package:xprs_server/cli/collection_cli.dart';
import 'package:xprs_server/cli/torrents_cli.dart';
import 'package:xprs_server/config/server_config.dart';
import 'package:xprs_server/host/file_key_value_store.dart';
import 'package:xprs_server/http/portal_site.dart';
import 'package:xprs_server/host/paths.dart';
import 'package:xprs_server/maps/maps_status.dart';
import 'package:xprs_server/maps/maps_systemd.dart';
import 'package:xprs_server/setup/first_run.dart';
import 'package:xprs_server/setup/setup_host.dart';
import 'package:xprs_server/setup/term.dart';
import 'package:xprs_server/setup/wizard.dart';
import 'package:xprs_server/host/zx_names_store.dart';
import 'package:xprs_core/src/services/station/station_web_server_io.dart';
import 'package:xprs_server/autostart/systemd.dart';
import 'package:xprs_server/station.dart';
import 'package:xprs_server/update/updater.dart';
import 'package:xprs_server/version.dart';
import 'package:xprs_server/web/embedded_page.dart';

/// A station runs unattended: an error nobody awaited is logged, not fatal.
/// A failure before the station is up still ends the process (exit 1), so a
/// supervisor sees it and restarts.
bool _up = false;

/// Set in the child when the server re-launched itself with a new HOME.
const _childMark = 'XPRS_SERVER_CHILD';

Future<void> main(List<String> argv) async {
  // One of the processes its modules run in (app packages/wapp_host).
  if (argv.length == 1 && argv.first == 'module-host') return moduleChildMain();
  // The torrents of whoever types it: nothing of the station is opened.
  if (argv.isNotEmpty && argv.first == 'torrents') exit(await runTorrents(argv));
  // Names whatever holds this isolate for a quarter of a second
  // (performance.md 8.29); the line goes to the journal with the rest.
  final watch = StallWatch(
    report: LogService.instance.add,
    label: 'server isolate',
  );
  await runZonedGuarded(
    () async {
      // Mistakes by the person at the keyboard get a one-line message, not a
      // stack trace; only a real bug reaches the zone handler below.
      try {
        await _main(argv);
      } on ConfigException catch (e) {
        stderr.writeln('xprs-server: $e');
        exit(2);
      } on ServiceException catch (e) {
        stderr.writeln('xprs-server: $e');
        exit(1);
      } on UpdateException catch (e) {
        stderr.writeln('xprs-server: $e');
        exit(1);
      } on FirstRunException catch (e) {
        stderr.writeln('xprs-server: $e');
        exit(2);
      }
    },
    zoneSpecification: watch.spec,
    (e, st) {
      LogService.instance.add('server: uncaught $e');
      stderr.writeln(st);
      if (!_up) exit(1);
    },
  );
}

Future<void> _main(List<String> argv) async {
  final Invocation inv;
  try {
    inv = parseInvocation(argv);
  } on FormatException catch (e) {
    stderr.writeln('xprs-server: ${e.message}\n\n${usage()}');
    exit(2);
  }
  if (inv.help) {
    stdout.writeln(usage());
    return;
  }
  if (inv.version) {
    stdout.writeln('xprs-server $kServerVersion');
    return;
  }

  switch (inv.command) {
    case 'setup':
      return _setup(inv);
    case 'maps':
      return _maps(inv);
    case 'init-config':
      return _initConfig(inv);
    case 'install-service':
    case 'uninstall-service':
    case 'service-status':
      return _service(inv);
  }

  final configPath = findConfigFile(explicit: inv.configPath);
  final config = ServerConfig.resolve(
    file: configPath == null ? const {} : loadConfigFile(configPath),
    fileName: configPath ?? 'config file',
    cli: inv.overrides,
  );
  if (inv.command == 'print-config') {
    stdout.writeln(
      configPath == null
          ? 'config file: none found (searched ${configSearchPaths().join(', ')})'
          : 'config file: $configPath',
    );
    stdout.writeln(config.describe());
    return;
  }
  if (inv.command == 'first-run') {
    return _firstRun(inv, config, argv, configPath);
  }
  if (inv.command == 'update') return _update(inv, config);
  if (inv.command == 'names-release') return _namesRelease(inv, config);
  if (inv.command == 'sign') return _sign(config);
  if (inv.command == 'collection') {
    return _collection(inv, config, argv, configPath);
  }
  if (inv.command == 'bot') return _bot(inv, config, argv, configPath);
  if (inv.command == 'wapps') return _wapps(inv, config, argv, configPath);
  await _run(config, argv, configPath);
}

/// `xprs-server first-run`: seed the station's identity, web chat
/// administrator and archive quota before the service starts. The installer
/// runs it as a child with HOME already set to the data directory.
Future<void> _firstRun(
  Invocation inv,
  ServerConfig config,
  List<String> argv,
  String? configPath,
) async {
  final dataDir = config.dataDir;
  if (dataDir != null &&
      dataDir != Platform.environment['HOME'] &&
      Platform.environment[_childMark] == null) {
    await Directory(dataDir).create(recursive: true);
    exit(await _relaunch(dataDir, argv, configPath));
  }

  final owners = inv.owners;
  await runFirstRun(
    FirstRunOptions(
      nickname: config.nickname,
      callsignLength: inv.callsignLength,
      nsecFile: inv.nsecFile,
      owners: owners == null
          ? null
          : (owners.length == 1 && owners.first.toLowerCase() == 'none')
          ? const []
          : owners,
      archiveQuotaGb: inv.quotaGb,
    ),
  );
}

/// `xprs-server setup`: the installer's questions and the install itself
/// (lib/setup/wizard.dart). The one-line installer downloads the program and
/// runs this.
Future<void> _setup(Invocation inv) async {
  final scope = inv.scope ?? ServiceScope.system;
  final term = TtyTerm(interactive: !inv.noInput && !inv.dryRun ? null : false);
  final wizard = SetupWizard(
    term,
    SystemSetupHost(
      exePath: Platform.resolvedExecutable,
      configPath: inv.configPath,
    ),
    version: kServerVersion,
  );
  if (scope == ServiceScope.system && !inv.dryRun && !_isRoot()) {
    throw ServiceException(
      'setting up the system service needs root: '
      'sudo ${Platform.resolvedExecutable} setup   (or --user for your own)',
    );
  }
  if (SystemdBackend.isDartVm(Platform.resolvedExecutable) && !inv.dryRun) {
    throw ServiceException(
      'this is the Dart VM, not the compiled server: '
      'dart compile exe bin/xprs_server.dart -o build/xprs-server, '
      'then sudo ./build/xprs-server setup',
    );
  }
  await wizard.run(
    SetupRequest(
      scope: scope,
      noInput: inv.noInput,
      dryRun: inv.dryRun,
      nsecFile: inv.nsecFile == null ? null : File(inv.nsecFile!).absolute.path,
      callsignLength: inv.callsignLength,
      owners: inv.owners,
      quotaGb: inv.quotaGb,
      maps: inv.maps,
      mapsDir: inv.mapsDir,
      replaceIdentity: inv.replaceIdentity,
      nickname: inv.overrides['nickname'] as String?,
    ),
  );
}

bool _isRoot() {
  final r = Process.runSync('id', ['-u']);
  return r.exitCode == 0 && (r.stdout as String).trim() == '0';
}

/// `xprs-server maps`: the world maps folder and the timer that fills it.
Future<void> _maps(Invocation inv) async {
  final scope = mapsTimerScope();
  var dir = inv.mapsDir;
  if (dir == null) {
    final cfgPath = findConfigFile(explicit: inv.configPath);
    if (cfgPath != null) {
      try {
        final c = ServerConfig.resolve(
          file: loadConfigFile(cfgPath),
          fileName: cfgPath,
          cli: const {},
        );
        for (final d in c.shareDirs) {
          if (File('$d/bin/maps_monthly.sh').existsSync() ||
              File('$d/planet.pmtiles').existsSync()) {
            dir = d;
            break;
          }
        }
      } on ConfigException {
        dir = null;
      }
    }
  }
  dir ??= scope == ServiceScope.user
      ? '${Platform.environment['HOME']}/.local/share/xprs-server/maps'
      : '/srv/maps';
  final m = MapsStatus.read(dir);
  final s = await readMapsService(scope);
  stdout.writeln('World maps in $dir');
  stdout.writeln('  ${m.summary(service: s)}');
  if (m.planet != null) {
    stdout.writeln(
      '  ${m.planet!.name.padRight(28)} ${MapsStatus.gb(m.planet!.bytes)}',
    );
  }
  for (final c in m.cuts) {
    stdout.writeln('  ${c.name.padRight(28)} ${MapsStatus.gb(c.bytes)}');
  }
  if (m.downloadBuild != null) {
    stdout.writeln(
      '  ${'${m.downloadBuild}.part'.padRight(28)} '
      '${MapsStatus.gb(m.downloadBytes)}'
      '${m.downloadTotal == null ? '' : ' of ${MapsStatus.gb(m.downloadTotal!)}'}',
    );
  }
  if (s.lastLine != null && s.lastLine!.isNotEmpty) {
    stdout.writeln('  last: ${s.lastLine}');
  }
  if (!s.installed) {
    stdout.writeln('  The map timer is not installed: sudo xprs-server setup');
  }
}

Future<void> _run(
  ServerConfig config,
  List<String> argv,
  String? configPath,
) async {
  // The core reads HOME once. If data_dir names another one, start again as a
  // child with it (once; the mark stops a loop), passing the resolved config
  // path because HOME also moves the config search.
  final dataDir = config.dataDir;
  if (dataDir != null &&
      dataDir != Platform.environment['HOME'] &&
      Platform.environment[_childMark] == null) {
    await Directory(dataDir).create(recursive: true);
    exit(await _relaunch(dataDir, argv, configPath));
  }

  final log = config.logFile == null
      ? null
      : File(config.logFile!).openWrite(mode: FileMode.append);
  LogService.instance.onLine = (l) {
    stdout.writeln(l);
    log?.writeln(l);
  };

  final home = Platform.environment['HOME'] ?? '.';
  // The one web chat page, from the portal repo, compiled into the program
  // (tool/sync_web_chat.sh). There is no option to serve another: every
  // station serves the same page (test/web_page_test.dart).
  final Uint8List pageBytes = embeddedPage();
  final libs = embeddedLibs();

  if (config.index != null) xprsSetPrimary(config.index!);
  // Built with -DXPRS_BENCH_FAST=true, a test on one machine sees in minutes
  // what takes a network hours: an announcement is stale, two archives compare.
  if (const bool.fromEnvironment('XPRS_BENCH_FAST')) {
    XprsCanonical.stale = const Duration(minutes: 3);
    XprsCanonical.askEvery = const Duration(seconds: 50);
    XprsCanonical.learnEvery = const Duration(minutes: 1);
    XprsDirectoryAnnouncer.every = const Duration(seconds: 30);
    XprsDirectoryAnnouncer.heartbeat = const Duration(minutes: 1);
    XprsTriplicate.compareEvery = const Duration(minutes: 2);
    XprsHosting.againAfter = const Duration(minutes: 1);
    XprsHosting.sayAfter = const Duration(seconds: 10);
    XprsTriplicate.tryAgain = const Duration(minutes: 1);
    XprsTriplicate.handAfter = const Duration(seconds: 3);
  }

  final station = Station(
    StationConfig(
      settingsPath: settingsPathFor(home),
      rnsPort: config.rnsPort,
      hubs: config.hubs.isEmpty ? null : config.hubs,
      nickname: config.nickname,
      publicArchiver: config.publicArchiver,
      publicModerators: config.publicModerators,
      lan: config.lan,
      shareDirs: config.shareDirs,
      collections: config.collections,
      keepCollections: config.keepCollections,
      meshtasticMqtt: config.meshtasticMqtt,
    ),
  );
  // What went wrong before, said at every start: somebody reads this log when
  // something is odd, and the last run may not have been able to say it.
  Incidents.init(config.dataDir ?? home);
  ModuleProcess.onIncident = Incidents.note;
  ModuleProcess.onDoing = Standstill.doing;
  for (final i in Incidents.last(5)) {
    LogService.instance.add('incident before: ${i['t']} ${i['what']}; ${i['action']}'
        '${i['doing'] == null ? '' : ' (doing: ${i['doing']})'}');
  }
  await station.start();
  await Standstill.start();

  final api = station.webChatApi();
  // The visitor API over Reticulum links, as a phone answers it
  // (StationHost.serve); a server is claimed by its operator from a phone in
  // the room, never by itself. And the gateway browsers reach it by
  // (portal/docs/plan-browser-reticulum.md).
  await StationHost.instance.serve(true, claim: false);
  final gateway = RnsGateway(api: api, station: () => station.callsign);
  // One of this server's names may serve the portal app instead of this
  // station's page (portal_host: xprs.chat, lib/http/portal_site.dart). The
  // same site answers on the plain server and on the HTTPS one below.
  final portalHost = config.portalHost;
  final site = portalHost == null
      ? null
      : PortalSite(host: portalHost, page: pageBytes, libs: libs);
  if (site != null) {
    LogService.instance.add('portal: the app from xprs.dev/in at https://$portalHost/');
  }
  final web = StationWebServer(
      api: api, page: pageBytes, libs: libs, extra: site?.serve)
    ..gateway = gateway;
  var address = config.httpAddress;
  if (address == '::') {
    address = await web.startAnywhere(port: config.httpPort);
  } else {
    await web.start(port: config.httpPort, address: address);
  }

  LogService.instance.add(
    'server: $kServerVersion, ${station.callsign} web chat ready',
  );
  _up = true;
  unawaited(station.startNetwork());

  // The names keeper (XPRS.md 13.0.3): this server keeps <callsign>.<zone>
  // for every station that proves its key. One server does this.
  NamesKeeper? keeper;
  ZxNamesStore? namesStore;
  DesecDns? desec;
  Timer? namesTimer;
  final zone = config.namesZone, token = config.namesToken;
  if (zone != null && token != null) {
    final npub = station.ownNpub;
    if (npub == null) {
      LogService.instance.add('names: this station has no key yet; keeper off');
    } else {
      namesStore = ZxNamesStore.open('${namesDirFor(home)}/names.zx');
      desec = DesecDns(zone: zone, token: token);
      keeper = NamesKeeper(
        zone: zone,
        store: namesStore,
        dns: desec,
        ownCallsign: station.callsign,
        ownKeyHex: NostrCrypto.decodeNpub(npub).toLowerCase(),
        log: LogService.instance.add,
      );
      api.names = keeper;
      // Every claimant is tested from outside on 13.4's port: a ping that
      // must come back signed by the claimant (xprs_port_probe_io.dart).
      keeper.probePort = (address, call, keyHex) => xprsPortAnswers(
        address,
        NamesKeeper.rnsPort,
        asker: station.callsign,
        call: call,
        keyHex: keyHex,
      );
      final k = keeper;
      namesTimer = Timer.periodic(const Duration(minutes: 1), (_) async {
        await _namesReleaseRequests(k, namesDirFor(home));
        await k.sweep();
      });
      LogService.instance.add(
        'names: keeping $zone (${namesStore.length} names) for other stations',
      );
    }
  }

  // How the internet reaches this station directly: its name, the router,
  // the certificate (core StationReach, which a phone runs too).
  StationReach? reach;
  if (config.publicName) {
    final r = reach = StationReach(
      api: api,
      web: web,
      newServer: () =>
          StationWebServer(
              api: api, page: pageBytes, libs: libs, extra: site?.serve)
            ..gateway = gateway,
      dir: '$home/.local/share/xprs/tls',
      callsign: () => station.callsign,
      npub: () => station.ownNpub ?? '',
      httpPort: config.httpPort,
      httpsPort: config.httpsPort,
      address: address,
      rnsPort: config.rnsPort,
      upnp: config.upnp,
      staging: config.acmeStaging,
      email: config.acmeEmail,
      namesKeeper: config.namesKeeper,
      keeper: keeper,
      alsoNames: config.alsoNames,
    );
    await r.start();
    station.alsoLocal = r.isOwnPublic;
  }

  // The e-mail gateway (core XprsEmailGateway, the app docs/plan-email.md):
  // mail to <callsign>@<domain> becomes XPRS mail for that callsign. STARTTLS
  // with the station certificate when it has one.
  XprsEmailGateway? email;
  if (config.emailDomains.isNotEmpty) {
    final g = XprsEmailGateway(
      domains: config.emailDomains.toSet(),
      spoolDir: '$home/.local/share/xprs/email-spool',
      tlsDir: config.publicName ? '$home/.local/share/xprs/tls' : null,
      port: config.emailPort,
      hostname: 'mail.${config.emailDomains.first}',
      send: config.emailSend,
      relay: _emailRelay(config),
      sendAs: config.emailSendAs,
    );
    g.stationNames = () => [
          for (final u in reach?.urls ?? const <String>[])
            if (Uri.tryParse(u)?.host case final h?
                when h.startsWith('${station.callsign.toLowerCase()}.'))
              h
        ];
    try {
      await g.start();
      email = g;
      // A keeper writes DNS for its own zone: the key mail is signed with
      // goes under its own name there, with nothing for anybody to do.
      final dns = desec, zone = config.namesZone, key = g.dkim;
      if (dns != null && zone != null && key != null) {
        final own = station.callsign.toLowerCase();
        unawaited(dns
            .setTxt('${EmailDkimKey.selector}._domainkey.$own', key.record)
            // And that this server, by its address, may send for the name.
            .then((_) => dns.setTxt(own, 'v=spf1 a -all'))
            // And what to do with mail that claims the name and is neither
            // (RFC 7489): refuse it. Receivers distrust a name without this.
            .then((_) => dns.setTxt('_dmarc.$own', 'v=DMARC1; p=reject'))
            // And that mail to it is taken here: a sender nobody can answer
            // is another reason to distrust it.
            .then((_) => dns.setMx(own, '$own.$zone'))
            .then((_) => LogService.instance
                .add('email: the signing key, SPF, DMARC and MX are published for $own.$zone'))
            .catchError((Object e) => LogService.instance
                .add('email: the signing key was not published: $e')));
      }
      StationWebServer.emailApi = g.serveHttp;
    } catch (e) {
      LogService.instance
          .add('email: cannot listen on port ${config.emailPort}: $e');
    }
  }

  // The SSH door (core XprsTerminal, the app docs/plan-ssh.md), as
  // the config says.
  // Wapps in the terminal: what is in this folder.
  ServerWapps.instance.folder = Directory('${xprsBaseDir()}/wapps');
  try {
    ServerWapps.instance.supply();
  } on FileSystemException catch (e) {
    LogService.instance.add('terminal: the wapps were not written: $e');
  }
  XprsTerminal.shelf = ServerWapps.instance;
  PersonKv.instance.path = '${xprsBaseDir()}/wapps-kept/kv.zx';
  XprsTerminal.wapps = ServerWapps.instance.offers;
  TerminalStats.instance.boards = wappBoards;
  await XprsTerminal.instance
      .configure(
          ssh: config.sshPort,
          publicSsh: config.sshPublicPort);

  final done = Completer<void>();
  // The owner's station API (firmware docs/station-api.md): what only the
  // server knows of itself, beside the addresses and disk the core reads.
  // A restart stops cleanly and exits non-zero, so the service manager
  // (Restart=on-failure) starts it again.
  var restarting = false;
  final reached = reach;
  XprsStationApi.instance
    ..netExtras = (() async {
      final urls = reached?.urls ?? const <String>[];
      return [
        ...await xprsWifiItems(),
        xprsZdItem('port', ['web', config.httpPort]),
        // HTTPS is served only with a public name (its certificate).
        if (urls.any((u) => u.startsWith('https:')))
          xprsZdItem('port', ['https', config.httpsPort]),
        xprsZdItem('port', ['rns', config.rnsPort]),
        if (reached?.publicIPv4 != null)
          xprsZdItem('pub', [reached!.publicIPv4!, config.httpPort]),
        for (final u in urls) xprsZdItem('name', [Uri.tryParse(u)?.host ?? u]),
      ];
    })
    ..restart = () {
      LogService.instance.add('server: restarting, as its owner asked');
      restarting = true;
      if (!done.isCompleted) done.complete();
    };
  for (final sig in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    sig.watch().listen((_) {
      if (!done.isCompleted) done.complete();
    });
  }
  await done.future;
  LogService.instance.add('server: stopping');
  namesTimer?.cancel();
  namesStore?.close();
  PersonKv.instance.close();
  desec?.close();
  await reach?.stop();
  await email?.stop();
  await web.stop();
  // The archive writes behind, up to 20 s: what was heard since goes to disk
  // now. Never done before 2026-12-23, so a restart lost the last seconds of
  // everything, an e-mail its sender had been told was taken among them.
  final archive = XprsArchive.instance;
  final before = archive.admitted;
  await archive
      .flushNow()
      .timeout(const Duration(seconds: 15), onTimeout: () {});
  LogService.instance.add(
      'server: archive written (${archive.admitted - before} packet(s))');
  await station.stop();
  await log?.close();
  exit(restarting ? 75 : 0);
}

/// The server mail to other domains goes through, when the config names one.
EmailRelay? _emailRelay(ServerConfig config) {
  final r = config.emailRelay;
  if (r == null) return null;
  final at = r.lastIndexOf(':');
  return EmailRelay(r.substring(0, at), int.parse(r.substring(at + 1)),
      user: config.emailRelayUser ?? '',
      password: config.emailRelayPassword ?? '');
}

/// Runs this same program again with HOME=[home]; returns its exit code.
Future<int> _relaunch(
  String home,
  List<String> argv,
  String? configPath,
) async {
  final args = [
    ...argv,
    if (configPath != null &&
        !argv.any((a) => a == '--config' || a.startsWith('--config='))) ...[
      '--config',
      File(configPath).absolute.path,
    ],
  ];
  final p = await Process.start(
    Platform.resolvedExecutable,
    args,
    environment: {...Platform.environment, 'HOME': home, _childMark: '1'},
    mode: ProcessStartMode.inheritStdio,
  );
  for (final sig in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    sig.watch().listen((s) => p.kill(s));
  }
  return p.exitCode;
}

/// `xprs-server update [--dry-run]`: the timer's job, also runnable by hand.
/// The channel and repository come from the config (auto_update, update_repo).
Future<void> _update(Invocation inv, ServerConfig config) async {
  final channel = UpdateChannel.parse(config.autoUpdate)!;
  if (channel == UpdateChannel.off) {
    stdout.writeln('auto_update is off; nothing to do');
    return;
  }
  final exe = Platform.resolvedExecutable;
  if (SystemdBackend.isDartVm(exe)) {
    throw UpdateException(
      'this is the Dart VM, not the compiled server; nothing to update',
    );
  }
  final home = config.dataDir ?? Platform.environment['HOME'] ?? '.';
  if (!inv.force && !await _adminAllowsUpdates(settingsPathFor(home))) {
    stdout.writeln(
      'automatic updates are switched off in Administration '
      '(xprs-server update --force installs anyway)',
    );
    return;
  }
  final updater = Updater(
    channel: channel,
    current: kServerVersion,
    exePath: exe,
    repo: config.updateRepo,
    log: stdout.writeln,
  );
  try {
    final backend = AutostartBackend.forPlatform();
    final scope = await backend.installedScope(exe);
    // A system station installed before the log limit existed gets it here.
    if (!inv.dryRun &&
        scope == ServiceScope.system &&
        backend is SystemdBackend &&
        SystemdBackend.isRoot() &&
        await SystemdBackend.ensureLogLimit()) {
      stdout.writeln('the system log is now kept under $journaldMaxUse');
    }
    final check = await updater.check();
    stdout.writeln('${check.describe(updater.arch)} (${channel.name} channel)');
    if (!check.newer) return;
    if (inv.dryRun) {
      stdout.writeln(
        '[dry run] would install ${check.release!.version} over $exe',
      );
      return;
    }
    final ok = await updater.apply(
      check,
      restart: scope == null ? null : () => backend.restart(scope),
      healthy: scope == null ? null : () => backend.isActive(scope),
    );
    if (ok && scope == null) {
      stdout.writeln('no service runs $exe: restart the server yourself');
    }
  } finally {
    updater.close();
  }
}

/// `xprs-server names-release X3ABCD`: the operator frees a label whose key
/// was lost. A local command: it leaves a request in the keeper's directory,
/// which the running keeper acts on within a minute (the record store is the
/// keeper's alone). Nothing on the network can do this.
Future<void> _namesRelease(Invocation inv, ServerConfig config) async {
  if (config.namesZone == null) {
    throw ConfigException('this server keeps no names (names_zone is not set)');
  }
  final call = (inv.argument ?? '').trim().toUpperCase().split('-').first;
  if (!RegExp(r'^X[1-5][0-9A-Z]{2,5}$').hasMatch(call)) {
    throw ConfigException("'${inv.argument}' is not a callsign");
  }
  final home = config.dataDir ?? Platform.environment['HOME'] ?? '.';
  final f = File('${namesDirFor(home)}/release.txt');
  if (inv.dryRun) {
    stdout.writeln(
      '[dry run] would ask the keeper to free ${call.toLowerCase()}.${config.namesZone}',
    );
    return;
  }
  try {
    await f.parent.create(recursive: true);
    await f.writeAsString('$call\n', mode: FileMode.append, flush: true);
  } on FileSystemException catch (e) {
    throw ConfigException(
      'cannot write ${f.path}: ${e.osError?.message ?? e.message}'
      ' (the system service keeps its files as root: sudo)',
    );
  }
  stdout.writeln(
    'asked the keeper to free ${call.toLowerCase()}.${config.namesZone}; '
    'it acts within a minute (journalctl -u xprs-server)',
  );
}

/// The keeper reads the operator's release requests and frees each label.
Future<void> _namesReleaseRequests(NamesKeeper k, String dir) async {
  final f = File('$dir/release.txt');
  if (!f.existsSync()) return;
  final List<String> lines;
  try {
    lines = await f.readAsLines();
    await f.delete();
  } on FileSystemException catch (e) {
    LogService.instance.add('names: cannot read release requests: $e');
    return;
  }
  for (final l in lines) {
    final call = l.trim();
    if (call.isEmpty) continue;
    final done = await k.release(call);
    LogService.instance.add(
      'names: operator release of $call: ${done ? 'freed' : 'no such name'}',
    );
  }
}

/// The administrator's switch (Administration, Updates): the `auto_update`
/// host switch the station keeps with its settings (WebChatApi.hostSwitches).
/// No file, no setting, or a damaged one: on.
Future<bool> _adminAllowsUpdates(String settingsPath) async {
  if (!File(settingsPath).existsSync()) return true;
  final store = await FileKeyValueStore.open(settingsPath);
  final raw = store.getString(WebChatApi.settingsKey);
  if (raw == null) return true;
  try {
    return (jsonDecode(raw) as Map)['auto_update'] != false;
  } catch (_) {
    return true;
  }
}

Future<void> _initConfig(Invocation inv) async {
  final target = inv.configPath ?? configSearchPaths().first;
  final f = File(target);
  if (f.existsSync() && !inv.force) {
    throw ConfigException('$target exists; use --force to overwrite it');
  }
  if (inv.dryRun) {
    stdout.writeln('[dry run] would write $target');
    return;
  }
  await f.parent.create(recursive: true);
  await f.writeAsString(defaultConfigYaml());
  stdout.writeln('wrote $target');
}

Future<void> _service(Invocation inv) async {
  final backend = AutostartBackend.forPlatform();
  final scope = inv.scope ?? ServiceScope.system;
  if (inv.command == 'service-status') {
    exit(await backend.status(scope));
  }
  final installing = inv.command == 'install-service';
  String? mapsDir;
  if (inv.maps == true) {
    mapsDir =
        inv.mapsDir ??
        (scope == ServiceScope.system
            ? SystemdLayout.system().defaultMapsDir
            : SystemdLayout.user(
                Platform.environment['HOME'] ?? '.',
                xdgConfig: Platform.environment['XDG_CONFIG_HOME'],
              ).defaultMapsDir);
  }
  final opts = ServiceOptions(
    scope: scope,
    exePath: Platform.resolvedExecutable,
    configPath: inv.configPath,
    dryRun: inv.dryRun,
    mapsDir: mapsDir,
  );
  final steps = installing
      ? await backend.installSteps(opts)
      : await backend.uninstallSteps(opts);
  await runSteps(steps, dryRun: inv.dryRun);
  if (!inv.dryRun) {
    stdout.writeln(
      installing ? 'installed (${backend.name}, ${scope.name}).' : 'removed.',
    );
    for (final n in backend.notes(scope, installing: installing)) {
      stdout.writeln(n);
    }
  }
}

/// `xprs-server sign`: the operator signs as the station (its key is the
/// station's own, in the data directory): one canonical wire a line on
/// stdin, the signed wire on stdout, an empty line for one that does not
/// parse. Run as the service's user with its HOME. What it signs then goes
/// through the station's API like anything else; whoever holds this key is
/// the station's operator (API-HTTP.md, /api/admin).
/// `collection ...`: signed as the station, whose identity is in the data
/// directory (the core reads HOME, so a data_dir elsewhere starts again as
/// a child with it, as `run` does).
Future<void> _collection(
  Invocation inv,
  ServerConfig config,
  List<String> argv,
  String? configPath,
) async {
  final dataDir = config.dataDir;
  if (dataDir != null &&
      dataDir != Platform.environment['HOME'] &&
      Platform.environment[_childMark] == null) {
    exit(await _relaunch(dataDir, argv, configPath));
  }
  final store = await FileKeyValueStore.open(
    settingsPathFor(Platform.environment['HOME'] ?? '.'),
  );
  CoreHost.openPreferences = () async => store;
  await initStorageRoot();
  await PreferencesService.instance();
  await ProfileService.instance.load();
  exitCode = await runCollection(
    inv.arguments,
    () => ProfileService.instance.activeProfile?.nsec,
  );
}

/// `xprs-server bot ...`: the bots of this station, with the service
/// stopped (lib/bots/bot_cli.dart).
Future<void> _bot(
  Invocation inv,
  ServerConfig config,
  List<String> argv,
  String? configPath,
) async {
  final dataDir = config.dataDir;
  if (dataDir != null &&
      dataDir != Platform.environment['HOME'] &&
      Platform.environment[_childMark] == null) {
    exit(await _relaunch(dataDir, argv, configPath));
  }
  final store = await FileKeyValueStore.open(
    settingsPathFor(Platform.environment['HOME'] ?? '.'),
  );
  CoreHost.openPreferences = () async => store;
  await initStorageRoot();
  await PreferencesService.instance();
  await ProfileService.instance.load();
  exitCode = await runBotCli(inv.arguments);
  XprsBotArchive.closeAll();
}

/// `xprs-server wapps [load NAME|FILE | unload NAME]`: the wapps of the
/// terminal. The running server sees the change by itself.
Future<void> _wapps(
  Invocation inv,
  ServerConfig config,
  List<String> argv,
  String? configPath,
) async {
  final dataDir = config.dataDir;
  if (dataDir != null &&
      dataDir != Platform.environment['HOME'] &&
      Platform.environment[_childMark] == null) {
    exit(await _relaunch(dataDir, argv, configPath));
  }
  await initStorageRoot();
  final w = ServerWapps.instance..folder = Directory('${xprsBaseDir()}/wapps');
  final a = inv.arguments;
  String? why;
  if (a.length == 2 && a[0] == 'load') {
    why = a[1].endsWith('.wapp') ? w.add(File(a[1])) : w.turn(a[1], true);
  } else if (a.length == 2 && a[0] == 'unload') {
    why = w.turn(a[1], false);
  } else if (a.isNotEmpty) {
    why = 'wapps, wapps load NAME, wapps load FILE.wapp or wapps unload NAME';
  }
  if (why != null) {
    stderr.writeln(why);
    exitCode = 1;
    return;
  }
  for (final e in w.all) {
    stdout.writeln('${e.on ? 'loaded  ' : 'unloaded'}  ${e.name.padRight(12)} ${e.info}');
  }
}

Future<void> _sign(ServerConfig config) async {
  final store = await FileKeyValueStore.open(
    settingsPathFor(Platform.environment['HOME'] ?? '.'),
  );
  CoreHost.openPreferences = () async => store;
  await initStorageRoot();
  await PreferencesService.instance();
  await ProfileService.instance.load();
  final d = xprsProfileScalar();
  if (d == null) {
    stderr.writeln('no station identity in this data directory');
    exitCode = 1;
    return;
  }
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final p = XprsPacket.parse(line.trim());
    stdout.writeln(p == null ? '' : xprsSign(p, d).encode());
  }
}
