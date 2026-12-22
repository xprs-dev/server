import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_server/autostart/autostart.dart';
import 'package:xprs_server/autostart/systemd.dart';
import 'package:xprs_server/cli/cli.dart';
import 'package:xprs_server/config/server_config.dart';
import 'package:xprs_server/web/embedded_page.dart';

void main() {
  group('ServerConfig', () {
    test('public name options: defaults, file, flags, validation', () {
      final d = ServerConfig.resolve();
      expect(d.publicName, isTrue);
      expect(d.httpsPort, 443);
      expect(d.upnp, isTrue);
      expect(d.acmeEmail, isNull);
      expect(d.acmeStaging, isFalse);
      expect(d.httpAddress, '::');
      final c = ServerConfig.resolve(
        file: {'public_name': false, 'acme_email': 'op@example.org'},
        cli: parseInvocation([
          '--https-port',
          '8443',
          '--no-upnp',
          '--no-lan',
          '--acme-staging',
        ]).overrides,
      );
      expect(c.publicName, isFalse);
      expect(c.acmeEmail, 'op@example.org');
      expect(c.httpsPort, 8443);
      expect(c.upnp, isFalse);
      expect(c.lan, isFalse);
      expect(c.acmeStaging, isTrue);
      expect(
        () => ServerConfig.resolve(file: {'acme_email': 'nope'}),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ServerConfig.resolve(file: {'https_port': 0}),
        throwsA(isA<ConfigException>()),
      );
      expect(defaultConfigYaml(), contains('# public_name: true'));
    });

    test('defaults', () {
      final c = ServerConfig.resolve();
      expect(c.httpPort, 80);
      expect(c.rnsPort, 4242);
      expect(c.hubs, isEmpty);
      expect(c.publicArchiver, isTrue);
      // No name unless the owner gives one: never a shared default word.
      expect(c.nickname, '');
      expect(ServerConfig.formerDefaultNicknames, contains('Archiver'));
      expect(c.publicModerators, isTrue);
      expect(c.sources['http_port'], 'default');
    });

    test('collections: absolute .zx paths, flag repeatable', () {
      expect(ServerConfig.resolve().collections, isEmpty);
      expect(
        ServerConfig.resolve(
          file: {'collections': '/srv/c/maps.zx'},
        ).collections,
        ['/srv/c/maps.zx'],
      );
      expect(
        () => ServerConfig.resolve(
          file: {
            'collections': ['maps.zx'],
          },
        ),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ServerConfig.resolve(
          file: {
            'collections': ['/srv/maps'],
          },
        ),
        throwsA(isA<ConfigException>()),
      );
      expect(parseInvocation(['run', '--collection-file', '/a.zx']).overrides, {
        'collections': ['/a.zx'],
      });
      expect(
        parseInvocation(['collection', 'list', '/a.zx', 'Music/']).arguments,
        ['list', '/a.zx', 'Music/'],
      );
      expect(defaultConfigYaml(), contains('# collections:'));
    });

    test('keep_collections: "ID HOLDER /path.zx", flag repeatable', () {
      final c = ServerConfig.resolve(
        file: {
          'keep_collections': ['AbCdEf.zx x3abcd /srv/c/maps.zx'],
        },
      );
      expect(c.keepCollections.single.id, 'AbCdEf.zx');
      expect(c.keepCollections.single.holder, 'X3ABCD');
      expect(c.keepCollections.single.path, '/srv/c/maps.zx');
      expect(
        () => ServerConfig.resolve(
          file: {
            'keep_collections': ['AbCdEf.zx /srv/c/maps.zx'],
          },
        ),
        throwsA(isA<ConfigException>()),
      );
      expect(
        parseInvocation([
          'run',
          '--keep-collection',
          'A.zx X3ABCD /a.zx',
        ]).overrides,
        {
          'keep_collections': ['A.zx X3ABCD /a.zx'],
        },
      );
    });

    test(
      'share_dirs: absolute paths, a single one or a list, flag repeatable',
      () {
        expect(ServerConfig.resolve().shareDirs, isEmpty);
        expect(
          ServerConfig.resolve(file: {'share_dirs': '/srv/maps/'}).shareDirs,
          ['/srv/maps'],
        );
        expect(
          ServerConfig.resolve(
            file: {
              'share_dirs': ['/a', '/b'],
            },
          ).shareDirs,
          ['/a', '/b'],
        );
        expect(
          () => ServerConfig.resolve(
            file: {
              'share_dirs': ['maps'],
            },
          ),
          throwsA(isA<ConfigException>()),
        );
        expect(
          parseInvocation([
            'run',
            '--share-dir',
            '/a',
            '--share-dir',
            '/b',
          ]).overrides,
          {
            'share_dirs': ['/a', '/b'],
          },
        );
        expect(defaultConfigYaml(), contains('# share_dirs:'));
      },
    );

    test('command line beats file beats default, sources recorded', () {
      final c = ServerConfig.resolve(
        file: {'http_port': 8080, 'nickname': 'From file'},
        fileName: '/etc/x.yaml',
        cli: {'http_port': 9000},
      );
      expect(c.httpPort, 9000);
      expect(c.nickname, 'From file');
      expect(c.sources['http_port'], 'command line');
      expect(c.sources['nickname'], '/etc/x.yaml');
      expect(c.sources['rns_port'], 'default');
    });

    test('unknown key and bad values are errors that name the problem', () {
      expect(
        () => ServerConfig.resolve(file: {'http_prot': 1}, fileName: 'f'),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains("unknown option 'http_prot'"),
          ),
        ),
      );
      expect(
        () => ServerConfig.resolve(file: {'http_port': 70000}),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ServerConfig.resolve(file: {'http_port': '80'}),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ServerConfig.resolve(file: {'public_archiver': 'yes'}),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ServerConfig.resolve(file: {'public_archive': 'yes'}),
        throwsA(isA<ConfigException>()),
      );
    });

    test('the former name public_archiver is still read', () {
      // A config written before 2026-12-19 keeps working.
      final old = ServerConfig.resolve(file: {'public_archiver': false});
      expect(old.publicArchiver, isFalse);
      expect(old.sources['public_archive'], 'config file');
      // Both given: the new name wins.
      final both = ServerConfig.resolve(
          file: {'public_archiver': false, 'public_archive': true});
      expect(both.publicArchiver, isTrue);
      // The command line's old flag still overrides the file.
      final cli = ServerConfig.resolve(
          file: {'public_archive': true}, cli: {'public_archiver': false});
      expect(cli.publicArchiver, isFalse);
    });

    test('there is no option to serve another page', () {
      expect(
        () => ServerConfig.resolve(file: {'page': '/tmp/x.html'}),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => parseInvocation(['--page', '/tmp/x.html']),
        throwsA(isA<FormatException>()),
      );
    });

    test('addShareDirToYaml handles the forms the shipped file uses', () {
      expect(
        addShareDirToYaml('http_port: 80\n', '/srv/maps'),
        'http_port: 80\n\nshare_dirs:\n  - /srv/maps\n',
      );
      expect(
        addShareDirToYaml('share_dirs:\nfoo: 1\n', '/srv/maps'),
        'share_dirs:\n  - /srv/maps\nfoo: 1\n',
      );
      expect(
        addShareDirToYaml('share_dirs:\n  - /a\n', '/srv/maps'),
        'share_dirs:\n  - /a\n  - /srv/maps\n',
      );
      expect(
        addShareDirToYaml('share_dirs:\n  - /srv/maps\n', '/srv/maps'),
        'share_dirs:\n  - /srv/maps\n',
      );
      expect(
        addShareDirToYaml('share_dirs: []\n', '/srv/maps'),
        'share_dirs:\n  - /srv/maps\n',
      );
      expect(
        addShareDirToYaml('share_dirs: [/a, /b]\n', '/srv/maps'),
        'share_dirs:\n  - /a\n  - /b\n  - /srv/maps\n',
      );
      expect(
        addShareDirToYaml('share_dirs: /a\n', '/srv/maps'),
        'share_dirs:\n  - /a\n  - /srv/maps\n',
      );
    });

    test('a key left empty is "not set"; one hub string becomes a list', () {
      final c = ServerConfig.resolve(
        file: {'log_file': null, 'hubs': 'a.example:4242'},
      );
      expect(c.logFile, isNull);
      expect(c.hubs, ['a.example:4242']);
    });
  });

  group('config files', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('xprs_cfg'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('the generated default file parses and means the defaults', () {
      final f = File('${dir.path}/c.yaml')
        ..writeAsStringSync(defaultConfigYaml());
      final c = ServerConfig.resolve(file: loadConfigFile(f.path));
      expect(c.httpPort, 80);
      expect(c.dataDir, isNull);
    });

    test('service config sets port and data_dir live', () {
      final f = File('${dir.path}/c.yaml')
        ..writeAsStringSync(defaultConfigYaml(httpPort: 8080, dataDir: '/d'));
      final c = ServerConfig.resolve(file: loadConfigFile(f.path));
      expect(c.httpPort, 8080);
      expect(c.dataDir, '/d');
    });

    test('hubs list, empty file, and broken yaml', () {
      final f = File('${dir.path}/c.yaml');
      f.writeAsStringSync('hubs:\n  - a:1\n  - b\n');
      expect(loadConfigFile(f.path)['hubs'], ['a:1', 'b']);
      f.writeAsStringSync('');
      expect(loadConfigFile(f.path), isEmpty);
      f.writeAsStringSync('just a string');
      expect(() => loadConfigFile(f.path), throwsA(isA<ConfigException>()));
      f.writeAsStringSync('a: [unclosed');
      expect(() => loadConfigFile(f.path), throwsA(isA<ConfigException>()));
    });

    test('lookup: explicit must exist; env; search order', () {
      final f = File('${dir.path}/c.yaml')..writeAsStringSync('');
      expect(findConfigFile(explicit: f.path, env: {}), f.path);
      expect(
        () => findConfigFile(explicit: '${dir.path}/nope', env: {}),
        throwsA(isA<ConfigException>()),
      );
      expect(findConfigFile(env: {'XPRS_SERVER_CONFIG': f.path}), f.path);
      expect(configSearchPaths(env: {'XDG_CONFIG_HOME': '/x'}, home: '/h'), [
        '/x/xprs-server/config.yaml',
        '/h/.config/xprs-server/config.yaml',
        '/etc/xprs-server/config.yaml',
      ]);
    });
  });

  group('command line', () {
    test('no command is run; only typed flags become overrides', () {
      final i = parseInvocation([
        '--http-port',
        '8080',
        '--hub',
        'a',
        '--hub',
        'b',
      ]);
      expect(i.command, 'run');
      expect(i.overrides, {
        'http_port': 8080,
        'hubs': ['a', 'b'],
      });
    });

    test('flags map to config keys', () {
      final i = parseInvocation([
        'print-config',
        '--no-public-archiver',
        '--no-public-moderators',
        '--data-dir',
        '/d',
        '--log-file',
        '/l',
        '--config',
        '/c.yaml',
      ]);
      expect(i.command, 'print-config');
      expect(i.overrides['public_archiver'], false);
      expect(i.overrides['public_moderators'], false);
      expect(parseInvocation(['print-config', '--no-public-archive'])
          .overrides['public_archive'], false);
      expect(i.overrides['data_dir'], '/d');
      expect(i.overrides['log_file'], '/l');
      expect(i.configPath, '/c.yaml');
    });

    test('setup flags are parsed; bad values fail', () {
      final i = parseInvocation([
        'setup',
        '--no-input',
        '--callsign-length',
        '3',
        '--nsec-file',
        '/k.nsec',
        '--owner',
        'npub1a',
        '--owner',
        'npub1b',
        '--quota-gb',
        '12',
        '--maps',
        '--maps-dir',
        '/srv/maps',
        '--replace-identity',
      ]);
      expect(i.command, 'setup');
      expect(i.noInput, isTrue);
      expect(i.callsignLength, 3);
      expect(i.nsecFile, '/k.nsec');
      expect(i.owners, ['npub1a', 'npub1b']);
      expect(i.quotaGb, 12);
      expect(i.maps, isTrue);
      expect(i.mapsDir, '/srv/maps');
      expect(i.replaceIdentity, isTrue);

      expect(parseInvocation(['setup', '--no-maps']).maps, isFalse);
      expect(parseInvocation(['setup']).maps, isNull);
      expect(parseInvocation(['setup']).owners, isNull);
      expect(parseInvocation(['maps']).command, 'maps');
      expect(
        () => parseInvocation(['first-run', '--callsign-length', '6']),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => parseInvocation(['setup', '--quota-gb', '-1']),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => parseInvocation(['setup', '--maps-dir', 'maps']),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => parseInvocation([
          'setup',
          for (var n = 0; n < 5; n++) ...['--owner', 'npub1x$n'],
        ]),
        throwsA(isA<ConfigException>()),
      );
    });

    test('bad port, unknown command, system+user are errors', () {
      expect(
        () => parseInvocation(['--http-port', 'x']),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => parseInvocation(['--rns-port', '0']),
        throwsA(isA<ConfigException>()),
      );
      expect(() => parseInvocation(['dance']), throwsA(isA<ConfigException>()));
      expect(
        () => parseInvocation(['install-service', '--system', '--user']),
        throwsA(isA<ConfigException>()),
      );
      expect(() => parseInvocation(['--nope']), throwsFormatException);
    });

    test('service scope', () {
      expect(parseInvocation(['install-service']).scope, isNull);
      expect(
        parseInvocation(['install-service', '--user']).scope,
        ServiceScope.user,
      );
    });
  });

  group('systemd', () {
    test('system unit: own user, capability, sandbox, boot target', () {
      final l = SystemdLayout.system();
      final u = renderUnit(
        l,
        exe: '/opt/xprs-server/xprs-server',
        configPath: l.configPath,
      );
      expect(u, contains('User=xprs'));
      expect(u, contains('Environment=HOME=/var/lib/xprs-server'));
      expect(
        u,
        contains(
          'ExecStart=/opt/xprs-server/xprs-server --config /etc/xprs-server/config.yaml',
        ),
      );
      expect(u, contains('AmbientCapabilities=CAP_NET_BIND_SERVICE'));
      expect(u, contains('WantedBy=multi-user.target'));
    });

    test('user unit: no User, no capabilities, default.target, quoted path', () {
      final l = SystemdLayout.user('/home/a b');
      final u = renderUnit(
        l,
        exe: '/home/a b/xprs-server',
        configPath: l.configPath,
      );
      expect(u, isNot(contains('User=')));
      expect(u, isNot(contains('CAP_NET_BIND_SERVICE')));
      expect(u, contains('WantedBy=default.target'));
      expect(
        u,
        contains(
          'ExecStart="/home/a b/xprs-server" --config "/home/a b/.config/xprs-server/config.yaml"',
        ),
      );
      expect(l.defaultHttpPort, 8080);
      expect(l.unitPath, '/home/a b/.config/systemd/user/xprs-server.service');
    });

    test('maps unit keeps the existing command, changes the scope', () {
      final source = File('tool/maps-monthly.service').readAsStringSync();
      final sys = renderMapsService(
        SystemdLayout.system(),
        source: source,
        mapsDir: '/srv/maps',
      );
      expect(sys, contains('User=xprs'));
      expect(sys, isNot(contains('User=brito')));
      expect(sys, contains('Environment=MAPS_DIR=/srv/maps'));
      expect(sys, contains('ExecStart=/srv/maps/bin/maps_monthly.sh'));
      expect(sys, contains('RestartPreventExitStatus=2'));

      final usr = renderMapsService(
        SystemdLayout.user('/home/a b'),
        source: source,
        mapsDir: '/home/a b/maps',
      );
      expect(usr, isNot(contains('User=')));
      expect(usr, contains('Environment="MAPS_DIR=/home/a b/maps"'));
      expect(usr, contains('ExecStart="/home/a b/maps/bin/maps_monthly.sh"'));
    });

    test('dry run with seeding and maps lists those steps in order', () async {
      final steps = await SystemdBackend().installSteps(
        const ServiceOptions(
          scope: ServiceScope.user,
          exePath: '/x/xprs-server',
          dryRun: true,
          seedArgs: ['--quota-gb', '5'],
          mapsDir: '/maps',
          startMaps: true,
        ),
      );
      final d = steps.map((s) => s.description).toList();
      final maps = d.indexWhere(
        (x) => x.contains('install the map helper in /maps/bin'),
      );
      final unit = d.indexWhere((x) => x.contains('write /'));
      final stop = d.indexWhere(
        (x) => x.contains('stop the running service before seeding'),
      );
      final seed = d.indexWhere((x) => x.contains('seed the station identity'));
      final start = d.indexWhere(
        (x) => x.contains('start the map download now'),
      );
      expect(maps, isNonNegative);
      expect(seed, isNonNegative);
      expect(unit, isNonNegative);
      expect(stop, isNonNegative);
      expect(start, greaterThan(d.indexWhere((x) => x.contains('maps timer'))));
      expect(maps, lessThan(seed));
      expect(stop, lessThan(seed));
      expect(seed, lessThan(d.indexWhere((x) => x.contains('enable at boot'))));

      final plain = await SystemdBackend().installSteps(
        const ServiceOptions(
          scope: ServiceScope.user,
          exePath: '/x/xprs-server',
          dryRun: true,
        ),
      );
      final p = plain.map((s) => s.description).join('\n');
      expect(p, isNot(contains('seed')));
      expect(p, isNot(contains('map')));
    });

    test('a system install caps the system log; a user install leaves it',
        () async {
      expect(renderJournaldLimit(), contains('[Journal]\nSystemMaxUse=1G\n'));
      expect(journaldDropIn, '/etc/systemd/journald.conf.d/50-xprs-server.conf');
      Future<String> steps(ServiceScope scope, {bool remove = false}) async {
        final o = ServiceOptions(
          scope: scope,
          exePath: '/x/xprs-server',
          dryRun: true,
        );
        final b = SystemdBackend();
        final s = remove ? await b.uninstallSteps(o) : await b.installSteps(o);
        return s.map((x) => x.description).join('\n');
      }

      expect(
        await steps(ServiceScope.system),
        contains('keep the system log under 1G ($journaldDropIn)'),
      );
      expect(await steps(ServiceScope.user), isNot(contains('system log')));
      expect(
        await steps(ServiceScope.system, remove: true),
        contains('and the log limit'),
      );
      expect(
        await steps(ServiceScope.user, remove: true),
        isNot(contains('log limit')),
      );
    });

    test('dry run lists steps and touches nothing', () async {
      final steps = await SystemdBackend().installSteps(
        const ServiceOptions(
          scope: ServiceScope.user,
          exePath: '/x/xprs-server',
          dryRun: true,
        ),
      );
      expect(
        steps.map((s) => s.description).join('\n'),
        allOf(contains('write'), contains('enable at boot')),
      );
    });
  });

  test('the page inside the program is web/chat_page.html (run '
      'tool/sync_web_chat.sh if this fails)', () {
    expect(embeddedPage(), File('web/chat_page.html').readAsBytesSync());
  });

  test('meshtastic_mqtt: regions, off by default, refused when not a region',
      () {
    expect(ServerConfig.resolve().meshtasticMqtt, isEmpty);
    expect(
      ServerConfig.resolve(file: {'meshtastic_mqtt': 'EU_868'}).meshtasticMqtt,
      ['EU_868'],
    );
    expect(
      ServerConfig.resolve(
        file: {
          'meshtastic_mqtt': ['EU_868', 'US'],
        },
      ).meshtasticMqtt,
      ['EU_868', 'US'],
    );
    expect(
      () => ServerConfig.resolve(file: {'meshtastic_mqtt': 'eu/868'}),
      throwsA(isA<ConfigException>()),
    );
    expect(defaultConfigYaml(), contains('# meshtastic_mqtt:'));
  });

  test('also_names: host names, lower case, each once; none by default', () {
    expect(ServerConfig.resolve().alsoNames, isEmpty);
    expect(
      ServerConfig.resolve(file: {'also_names': 'Hub1.XPRS.dev'}).alsoNames,
      ['hub1.xprs.dev'],
    );
    expect(
      ServerConfig.resolve(
        file: {
          'also_names': ['hub1.xprs.dev', 'map.xprs.dev', 'HUB1.xprs.dev'],
        },
      ).alsoNames,
      ['hub1.xprs.dev', 'map.xprs.dev'],
    );
    for (final badName in ['https://hub1.xprs.dev/', 'hub1', 'a b.dev', '1.2.3.4']) {
      expect(
        () => ServerConfig.resolve(file: {'also_names': badName}),
        throwsA(isA<ConfigException>()),
        reason: badName,
      );
    }
    expect(defaultConfigYaml(), contains('# also_names:'));
  });

  test('portal_host: one host name, lower case; none by default', () {
    expect(ServerConfig.resolve().portalHost, isNull);
    expect(
      ServerConfig.resolve(file: {'portal_host': ' XPRS.Chat '}).portalHost,
      'xprs.chat',
    );
    expect(
      ServerConfig.resolve(cli: {'portal_host': 'xprs.chat'}).portalHost,
      'xprs.chat',
    );
    for (final badName in [
      'https://xprs.chat/',
      'xprs',
      'a b.chat',
      '1.2.3.4',
      '',
    ]) {
      expect(
        () => ServerConfig.resolve(file: {'portal_host': badName}),
        throwsA(isA<ConfigException>()),
        reason: badName,
      );
    }
    expect(defaultConfigYaml(), contains('# portal_host:'));
  });

  test('ssh_port: 2222 by default, 0 closes it, a bad value is refused', () {
    expect(ServerConfig.resolve().sshPort, 2222);
    expect(ServerConfig.resolve().telnetPort, 0);
    expect(ServerConfig.resolve(file: {'ssh_public_port': 22}).sshPublicPort, 22);
    expect(ServerConfig.resolve(file: {'telnet_port': 2323}).telnetPort, 2323);
    expect(ServerConfig.resolve(file: {'ssh_port': 0}).sshPort, 0);
    expect(ServerConfig.resolve(file: {'ssh_port': 22}).sshPort, 22);
    expect(() => ServerConfig.resolve(file: {'ssh_port': 70000}),
        throwsA(isA<ConfigException>()));
  });

  test('email_domains and email_port: off and 25 by default', () {
    final d = ServerConfig.resolve();
    expect(d.emailDomains, isEmpty);
    expect(d.emailPort, 25);
    final c = ServerConfig.resolve(
        file: {'email_domains': [' XPRS.Chat ', 'xprs.chat'], 'email_port': 2525});
    expect(c.emailDomains, ['xprs.chat']);
    expect(c.emailPort, 2525);
    expect(
      ServerConfig.resolve(cli: {'email_domains': ['xprs.chat']}).emailDomains,
      ['xprs.chat'],
    );
    expect(() => ServerConfig.resolve(file: {'email_domains': ['@xprs.chat']}),
        throwsA(isA<ConfigException>()));
    expect(() => ServerConfig.resolve(file: {'email_port': 0}),
        throwsA(isA<ConfigException>()));
    expect(defaultConfigYaml(), contains('# email_domains:'));
    expect(d.emailSend, 'off');
    expect(ServerConfig.resolve(file: {'email_send': 'MOCK'}).emailSend, 'mock');
    expect(ServerConfig.resolve(file: {'email_send': 'on'}).emailSend, 'on');
    expect(ServerConfig.resolve(file: {'email_send': true}).emailSend, 'on');
    expect(() => ServerConfig.resolve(file: {'email_send': 'yes'}),
        throwsA(isA<ConfigException>()));
  });

  test('email_send_as: a domain, unset by default', () {
    expect(ServerConfig.resolve().emailSendAs, isNull);
    expect(ServerConfig.resolve(file: {'email_send_as': 'X3ABCD.xprs.dev'})
        .emailSendAs, 'x3abcd.xprs.dev');
    expect(() => ServerConfig.resolve(file: {'email_send_as': 'x3abcd'}),
        throwsA(isA<ConfigException>()));
  });

  test('email_relay: host:port, and its password is never printed', () {
    expect(ServerConfig.resolve().emailRelay, isNull);
    final c = ServerConfig.resolve(file: {
      'email_relay': 'smtp.example.org:587',
      'email_relay_user': 'me',
      'email_relay_password': 'hunter2',
    });
    expect(c.emailRelay, 'smtp.example.org:587');
    expect(c.emailRelayPassword, 'hunter2');
    expect('${c.describe()}', isNot(contains('hunter2')));
    expect(() => ServerConfig.resolve(file: {'email_relay': 'smtp.example.org'}),
        throwsA(isA<ConfigException>()));
  });
}
