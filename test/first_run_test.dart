import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart' show NostrCrypto, NostrKeyGenerator;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart' show WebChatApi;

void main() {
  late Directory home;
  setUp(() {
    home = Directory.systemTemp.createTempSync('xprs_first_run');
  });
  tearDown(() {
    if (home.existsSync()) home.deleteSync(recursive: true);
  });

  Future<ProcessResult> firstRun(List<String> args) => Process.run(
    Platform.resolvedExecutable,
    ['run', 'bin/xprs_server.dart', 'first-run', ...args],
    workingDirectory: Directory.current.path,
    environment: {...Platform.environment, 'HOME': home.path},
  );

  String profileCallsign() {
    final f = File('${home.path}/.local/share/xprs/profiles.json');
    final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    final list = data['profiles'] as List;
    return (list.single as Map)['callsign'] as String;
  }

  Map<String, dynamic> settings() =>
      jsonDecode(
            File(
              '${home.path}/.local/share/xprs/server_settings.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;

  test('noninteractive setup seeds station, administrator and quota', () async {
    final keys = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
    final adminCall = NostrKeyGenerator.deriveCallsign(keys.npub, length: 4);
    final r = await firstRun([
      '--no-input',
      '--callsign-length',
      '3',
      '--archive-quota-gb',
      '7',
      '--admin-npub',
      keys.npub,
      '--admin-callsign',
      adminCall,
    ]);
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    expect(profileCallsign(), startsWith('X3'));
    expect(profileCallsign().length, 5);

    final s = settings();
    expect(s['archive.quotaGb'], 7);
    final admin = jsonDecode(s[WebChatApi.adminKey] as String) as Map;
    expect(admin['call'], NostrCrypto.bareCallsign(adminCall));
    expect(admin['key'], NostrCrypto.decodeNpub(keys.npub).toLowerCase());
  });

  test(
    'a second run with an nsec file replaces the station identity',
    () async {
      final first = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
      final firstFile = File('${home.path}/first.nsec')
        ..writeAsStringSync(first.nsec);
      var r = await firstRun([
        '--no-input',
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

      final second = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
      final secondFile = File('${home.path}/second.nsec')
        ..writeAsStringSync(second.nsec);
      r = await firstRun([
        '--no-input',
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
    },
  );
}
