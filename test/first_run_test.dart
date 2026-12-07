@Timeout(Duration(minutes: 6))
library;

import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart' show NostrCrypto, NostrKeyGenerator;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart' show WebChatApi;

// first-run is a separate process with its own HOME, as setup runs it. The
// program is compiled once (a kernel file) so each run starts in a second
// or two, and every run names an empty config file of its own: a machine
// with a system install (/etc/xprs-server) must not change what is tested.
void main() {
  late Directory home;
  late Directory build;
  late String dill;

  setUpAll(() async {
    build = Directory.systemTemp.createTempSync('xprs_first_run_build');
    dill = '${build.path}/xprs_server.dill';
    final r = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      'bin/xprs_server.dart',
      '-o',
      dill,
    ]);
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
  });
  tearDownAll(() => build.deleteSync(recursive: true));

  setUp(() {
    home = Directory.systemTemp.createTempSync('xprs_first_run');
    File('${home.path}/config.yaml').writeAsStringSync('');
  });
  tearDown(() {
    if (home.existsSync()) home.deleteSync(recursive: true);
  });

  Future<ProcessResult> firstRun(List<String> args) => Process.run(
    Platform.resolvedExecutable,
    [dill, 'first-run', '--config', '${home.path}/config.yaml', ...args],
    environment: {...Platform.environment, 'HOME': home.path},
  );

  String profileCallsign() {
    final f = File('${home.path}/.local/share/xprs/profiles.json');
    final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    final list = data['profiles'] as List;
    return (list.single as Map)['callsign'] as String;
  }

  String profileName() {
    final f = File('${home.path}/.local/share/xprs/profiles.json');
    final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    return ((data['profiles'] as List).single as Map)['nickname'] as String? ?? '';
  }

  Map<String, dynamic> settings() =>
      jsonDecode(
            File(
              '${home.path}/.local/share/xprs/server_settings.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;

  List<dynamic> owners() =>
      (jsonDecode(
                File(
                  '${home.path}/.local/share/xprs/station/admin.json',
                ).readAsStringSync(),
              )
              as Map)['owners']
          as List;

  test(
    'seeds a station, its owners (web chat and device) and the quota',
    () async {
      final a = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
      final b = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
      final r = await firstRun([
        '--callsign-length',
        '3',
        '--quota-gb',
        '7',
        '--owner',
        a.npub,
        '--owner',
        'nostr:${b.npub}',
      ]);
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      expect(profileCallsign(), startsWith('X3'));
      expect(profileCallsign().length, 5);

      final s = settings();
      expect(s['archive.quotaGb'], 7);
      final admin = jsonDecode(s[WebChatApi.adminKey] as String) as Map;
      final aCall = NostrKeyGenerator.deriveCallsign(a.npub);
      expect(admin['call'], NostrCrypto.bareCallsign(aCall));
      expect(admin['key'], NostrCrypto.decodeNpub(a.npub).toLowerCase());
      expect(owners(), [aCall, NostrKeyGenerator.deriveCallsign(b.npub)]);
    },
  );

  test(
    'a re-run keeps the identity, keeps the replay guard, and can clear owners',
    () async {
      final a = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
      var r = await firstRun(['--owner', a.npub]);
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      final call = profileCallsign();
      // Nobody named it: no name, not a default word.
      expect(profileName(), '');

      // The station accepted a command meanwhile: its replay guard is kept.
      final f = File('${home.path}/.local/share/xprs/station/admin.json');
      final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      j['ts'] = '2026-12-01_10:00:00';
      f.writeAsStringSync(jsonEncode(j));

      r = await firstRun(['--quota-gb', '3']);
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      expect(profileCallsign(), call);
      expect(owners(), [NostrKeyGenerator.deriveCallsign(a.npub)]);
      expect(settings()['archive.quotaGb'], 3);

      // A name given at setup names the station it keeps.
      r = await firstRun(['--nickname', 'Rooftop Lisbon']);
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      expect(profileCallsign(), call);
      expect(profileName(), 'Rooftop Lisbon');

      r = await firstRun(['--owner', 'none']);
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      expect(owners(), isEmpty);
      expect(profileName(), 'Rooftop Lisbon', reason: 'kept when not given');
      expect(settings().containsKey(WebChatApi.adminKey), isFalse);
      expect(
        (jsonDecode(f.readAsStringSync()) as Map)['ts'],
        '2026-12-01_10:00:00',
      );
    },
  );

  test('an nsec file replaces the identity; the same key keeps it', () async {
    final first = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
    final firstFile = File('${home.path}/first.nsec')
      ..writeAsStringSync(first.nsec);
    var r = await firstRun([
      '--callsign-length',
      '4',
      '--nsec-file',
      firstFile.path,
    ]);
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    expect(
      profileCallsign(),
      NostrKeyGenerator.deriveStationCallsign(first.npub, length: 4),
    );
    expect(r.stdout, isNot(contains(first.nsec)));

    r = await firstRun(['--nsec-file', firstFile.path]);
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    expect(r.stdout, contains('Keeping station identity'));

    final second = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
    final secondFile = File('${home.path}/second.nsec')
      ..writeAsStringSync(second.nsec);
    r = await firstRun([
      '--callsign-length',
      '2',
      '--nsec-file',
      secondFile.path,
    ]);
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    expect(
      profileCallsign(),
      NostrKeyGenerator.deriveStationCallsign(second.npub, length: 2),
    );

    r = await firstRun(['--owner', 'npub1notakey']);
    expect(r.exitCode, 2);
    expect(r.stderr, contains('not an npub'));
  });
}
