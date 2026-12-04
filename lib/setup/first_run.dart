/*
 * First-run setup for an installed station.
 *
 * The installer calls this before the service starts, with HOME already set
 * to the server's data directory. It writes the station identity, the web
 * chat administrator, and the archive quota, so the first service start finds
 * them instead of generating a random identity of its own.
 *
 * No nsec ever reaches argv or a log. An imported key is read from a file
 * (automation) or /dev/tty with echo off (interactive).
 */
import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart' show NostrCrypto, NostrKeyGenerator;
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/profile/iwi_profile.dart';
import 'package:xprs_core/src/profile/profile_service.dart';
import 'package:xprs_core/src/profile/storage_paths.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/web_chat_api.dart' show WebChatApi;

import '../host/file_key_value_store.dart';
import '../host/paths.dart';

class FirstRunException implements Exception {
  FirstRunException(this.message);
  final String message;
  @override
  String toString() => message;
}

typedef FirstRunAsk = String? Function(String prompt, {bool secret});
typedef FirstRunSay = void Function(String line);

class FirstRunOptions {
  const FirstRunOptions({
    this.home,
    this.nickname,
    this.callsignLength,
    this.nsecFile,
    this.adminNpub,
    this.adminCallsign,
    this.archiveQuotaGb,
    this.force = false,
    this.interactive = true,
  });

  /// The server's own HOME. Null: the process HOME (the installer sets it).
  final String? home;

  /// Name given to a new station identity (the config's nickname).
  final String? nickname;
  final int? callsignLength;

  /// Read an existing station nsec from this file. Never from argv.
  final String? nsecFile;
  final String? adminNpub;
  final String? adminCallsign;
  final int? archiveQuotaGb;
  final bool force;
  final bool interactive;
}

class FirstRunResult {
  const FirstRunResult({
    required this.callsign,
    this.adminCall,
    this.archiveQuotaGb,
  });

  final String callsign;
  final String? adminCall;
  final int? archiveQuotaGb;
}

Future<FirstRunResult> runFirstRun(
  FirstRunOptions o, {
  FirstRunAsk? ask,
  FirstRunSay? say,
}) async {
  final home = o.home ?? Platform.environment['HOME'] ?? '.';
  final out = say ?? (line) => stdout.writeln(line);

  await initStorageRoot();
  setStorageRootForTest('$home/.local/share/xprs');

  final store = await FileKeyValueStore.open(settingsPathFor(home));
  CoreHost.openPreferences = () async => store;
  await PreferencesService.instance();
  await ProfileService.instance.load();

  final existing = ProfileService.instance.activeProfile;
  IwiProfile profile;
  if (existing != null && !o.force && o.nsecFile == null) {
    profile = existing;
    out('Keeping station identity ${profile.callsign}.');
  } else {
    if (existing != null) {
      for (final p in List<IwiProfile>.of(ProfileService.instance.profiles)) {
        await ProfileService.instance.delete(p.id);
      }
    }
    profile = await _chooseIdentity(o, ask, out);
    await ProfileService.instance.saveAndActivate(profile, encrypt: false);
    out('Station identity ${profile.callsign} created.');
  }

  final adminCall = await _seedAdmin(store, o, out);
  if (o.archiveQuotaGb != null) {
    if (o.archiveQuotaGb! < 0) {
      throw FirstRunException('archive quota cannot be negative');
    }
    final prefs = await PreferencesService.instance();
    prefs.archiveQuotaGb = o.archiveQuotaGb!;
    out(
      'Archive quota: ${o.archiveQuotaGb} GB'
      '${o.archiveQuotaGb == 0 ? ' (off)' : ''}.',
    );
  }

  return FirstRunResult(
    callsign: profile.callsign,
    adminCall: adminCall,
    archiveQuotaGb: o.archiveQuotaGb,
  );
}

Future<IwiProfile> _chooseIdentity(
  FirstRunOptions o,
  FirstRunAsk? ask,
  FirstRunSay out,
) async {
  if (o.nsecFile != null) {
    return _importIdentity(o, ask, out);
  }

  final length = o.callsignLength ?? NostrCrypto.kDefaultCallsignLength;
  _checkLength(length);

  if (!o.interactive || ask == null) {
    return _stationPreview(length, o.nickname);
  }

  while (true) {
    final p = _stationPreview(length, o.nickname);
    out('');
    out('Station callsign: ${p.callsign}');
    final a = ask('[Enter] keep   [r] another   [i] import nsec: ');
    if (a == null) {
      throw FirstRunException(
        'cannot read the terminal; use --no-input to accept the default '
        'station identity',
      );
    }
    final v = a.trim().toLowerCase();
    if (v.isEmpty) return p;
    if (v == 'r') continue;
    if (v == 'i') return _importIdentity(o, ask, out);
    out('Type Enter to keep, r for another, or i to import.');
  }
}

IwiProfile _stationPreview(int length, String? nickname) {
  final keys = NostrKeyGenerator.generateKeyPair(callsignLength: length);
  return ProfileService.instance.buildFromNsec(
    keys.nsec,
    nickname: nickname ?? '',
    kind: CallsignKind.station,
    callsignLength: length,
  );
}

Future<IwiProfile> _importIdentity(
  FirstRunOptions o,
  FirstRunAsk? ask,
  FirstRunSay out,
) async {
  var nsec = '';
  if (o.nsecFile != null) {
    try {
      nsec = File(o.nsecFile!).readAsStringSync().trim();
    } on FileSystemException catch (e) {
      throw FirstRunException('cannot read ${o.nsecFile}: ${e.message}');
    }
  } else if (o.interactive && ask != null) {
    final a = ask('Station nsec (hidden): ', secret: true);
    nsec = (a ?? '').trim();
  }
  if (nsec.isEmpty) {
    throw FirstRunException('no station nsec supplied');
  }
  if (!NostrKeyGenerator.isValidNsec(nsec)) {
    throw FirstRunException('that is not a valid nsec');
  }

  final length = o.callsignLength ?? _askLength(ask);
  _checkLength(length);
  final profile = ProfileService.instance.buildFromNsec(
    nsec,
    nickname: o.nickname ?? '',
    kind: CallsignKind.station,
    callsignLength: length,
  );
  out('Imported station callsign: ${profile.callsign}');
  return profile;
}

int _askLength(FirstRunAsk? ask) {
  if (ask == null) return NostrCrypto.kDefaultCallsignLength;
  final a = ask(
    'Callsign length 2-5 [${NostrCrypto.kDefaultCallsignLength}]: ',
  );
  final s = (a ?? '').trim();
  if (s.isEmpty) return NostrCrypto.kDefaultCallsignLength;
  final n = int.tryParse(s);
  if (n == null) {
    throw FirstRunException('callsign length must be a number 2-5');
  }
  return n;
}

void _checkLength(int length) {
  if (length < NostrCrypto.kMinCallsignLength ||
      length > NostrCrypto.kMaxCallsignLength) {
    throw FirstRunException(
      'callsign length must be '
      '${NostrCrypto.kMinCallsignLength}-${NostrCrypto.kMaxCallsignLength}',
    );
  }
}

Future<String?> _seedAdmin(
  FileKeyValueStore store,
  FirstRunOptions o,
  FirstRunSay out,
) async {
  final npub = (o.adminNpub ?? '').trim();
  if (npub.isEmpty) return null;
  if (!NostrKeyGenerator.isValidNpub(npub)) {
    throw FirstRunException('administrator is not a valid npub');
  }

  final key = NostrCrypto.decodeNpub(npub).toLowerCase();
  final call = (o.adminCallsign ?? NostrKeyGenerator.deriveCallsign(npub))
      .trim()
      .toUpperCase();
  if (!NostrCrypto.callsignMatchesKey(call, key)) {
    throw FirstRunException(
      'administrator callsign $call does not match that npub',
    );
  }
  final bare = NostrCrypto.bareCallsign(call);
  await store.setString(
    WebChatApi.adminKey,
    jsonEncode({'call': bare, 'key': key}),
  );
  out('Web chat administrator: $bare.');
  return bare;
}

/// Ask on the controlling terminal, never on stdin: the installer may be
/// running from `curl | sh`, where stdin is the script.
class Tty {
  static bool get available {
    if (stdin.hasTerminal) return true;
    if (!Platform.isLinux) return false;
    try {
      final f = File('/dev/tty').openSync(mode: FileMode.read);
      f.closeSync();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static String? ask(String prompt, {bool secret = false}) {
    final useStdin = stdin.hasTerminal;
    if (!useStdin && !available) return null;
    if (secret) _stty(['-echo']);
    try {
      _write(prompt);
      if (useStdin) {
        try {
          return stdin.readLineSync();
        } on StdinException {
          return null;
        }
      }
      final f = File('/dev/tty').openSync(mode: FileMode.read);
      try {
        final bytes = <int>[];
        while (true) {
          final b = f.readByteSync();
          if (b == -1) return null;
          if (b == 10) break;
          if (b != 13) bytes.add(b);
        }
        return utf8.decode(bytes, allowMalformed: true);
      } finally {
        f.closeSync();
      }
    } on FileSystemException {
      return null;
    } finally {
      if (secret) _stty(['echo']);
    }
  }

  static void _write(String prompt) {
    if (stdin.hasTerminal) {
      stdout.write(prompt);
      return;
    }
    try {
      final out = File('/dev/tty').openSync(mode: FileMode.writeOnly);
      try {
        out.writeFromSync(utf8.encode(prompt));
        out.flushSync();
      } finally {
        out.closeSync();
      }
    } on FileSystemException {
      stdout.write(prompt);
    }
  }

  static void _stty(List<String> args) {
    try {
      Process.runSync('stty', ['-F', '/dev/tty', ...args]);
    } catch (_) {
      // A terminal that cannot change echo is not a reason to fail setup.
    }
  }
}
