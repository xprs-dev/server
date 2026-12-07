/*
 * Seeding an installed station before its service starts: `xprs-server
 * first-run`, which `xprs-server setup` runs with HOME set to the server's
 * data directory. It asks nothing; the questions are the setup wizard's
 * (lib/setup/wizard.dart).
 *
 *  - identity: kept when there is one; an nsec file replaces it; with
 *    neither, a new random station is created.
 *  - owners (npubs): the first is the web chat administrator, and all of
 *    them are the station's owners (XPRS.md 11.9: they administer it from
 *    their own phone, the Devices wapp). The same file the station writes
 *    when an owner is added on the wire (station/admin.json).
 *  - archive quota in GB (0 turns it off).
 *
 * No nsec ever reaches argv or a log: an imported key is read from a file.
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

/// At most this many owners (XPRS.md 11.9 `owner:` holds four).
const int kMaxOwners = 4;

class FirstRunOptions {
  const FirstRunOptions({
    this.home,
    this.nickname,
    this.callsignLength,
    this.nsecFile,
    this.owners,
    this.archiveQuotaGb,
  });

  /// The server's own HOME. Null: the process HOME (the installer sets it).
  final String? home;

  /// Name given to a new station identity (the config's nickname).
  final String? nickname;
  final int? callsignLength;

  /// Replace the station identity with the nsec in this file.
  final String? nsecFile;

  /// The owners' npubs, first is the web chat administrator. Null: leave
  /// the owners as they are; empty: no owner (claimed later).
  final List<String>? owners;
  final int? archiveQuotaGb;
}

class FirstRunResult {
  const FirstRunResult({
    required this.callsign,
    this.owners = const [],
    this.archiveQuotaGb,
  });

  final String callsign;
  final List<String> owners;
  final int? archiveQuotaGb;
}

/// One owner: the npub given, its key and the callsign it goes by.
class Owner {
  Owner._(this.npub, this.keyHex, this.callsign);

  final String npub;
  final String keyHex;

  /// The person's X1 callsign (X1 + the first four after npub1).
  final String callsign;

  /// Null when [text] is not an npub (a `nostr:` prefix is allowed).
  static Owner? parse(String text) {
    var t = text.trim();
    if (t.startsWith('nostr:')) t = t.substring(6);
    if (!NostrKeyGenerator.isValidNpub(t)) return null;
    final key = NostrCrypto.decodeNpub(t).toLowerCase();
    return Owner._(t, key, NostrKeyGenerator.deriveCallsign(t));
  }
}

/// The station's callsign for [nsec] (X3 + the first [length] after npub1).
String stationCallsignOf(String nsec, {int? length}) {
  final npub = NostrKeyGenerator.derivePublicKey(nsec);
  if (npub == null) throw FirstRunException('that is not a valid nsec');
  return NostrKeyGenerator.deriveStationCallsign(
    npub,
    length: length ?? NostrCrypto.kDefaultCallsignLength,
  );
}

Future<FirstRunResult> runFirstRun(
  FirstRunOptions o, {
  void Function(String line)? say,
}) async {
  final home = o.home ?? Platform.environment['HOME'] ?? '.';
  final out = say ?? (line) => stdout.writeln(line);
  final length = o.callsignLength ?? NostrCrypto.kDefaultCallsignLength;
  if (length < NostrCrypto.kMinCallsignLength ||
      length > NostrCrypto.kMaxCallsignLength) {
    throw FirstRunException(
      'callsign length must be '
      '${NostrCrypto.kMinCallsignLength}-${NostrCrypto.kMaxCallsignLength}',
    );
  }
  final owners = <Owner>[
    for (final n in o.owners ?? const <String>[])
      Owner.parse(n) ?? (throw FirstRunException('$n is not an npub')),
  ];
  if (owners.length > kMaxOwners) {
    throw FirstRunException('at most $kMaxOwners owners');
  }
  if (o.archiveQuotaGb != null && o.archiveQuotaGb! < 0) {
    throw FirstRunException('archive quota cannot be negative');
  }

  await initStorageRoot();
  final root = '$home/.local/share/xprs';
  setStorageRootForTest(root);

  final store = await FileKeyValueStore.open(settingsPathFor(home));
  CoreHost.openPreferences = () async => store;
  await PreferencesService.instance();
  await ProfileService.instance.load();

  final existing = ProfileService.instance.activeProfile;
  IwiProfile profile;
  if (o.nsecFile != null) {
    final nsec = _readNsec(o.nsecFile!);
    profile = ProfileService.instance.buildFromNsec(
      nsec,
      nickname: o.nickname ?? '',
      kind: CallsignKind.station,
      callsignLength: length,
    );
    if (existing != null && existing.npub == profile.npub) {
      out('Keeping station identity ${existing.callsign}.');
      profile = existing;
    } else {
      for (final p in List<IwiProfile>.of(ProfileService.instance.profiles)) {
        await ProfileService.instance.delete(p.id);
      }
      await ProfileService.instance.saveAndActivate(profile, encrypt: false);
      out('Station identity ${profile.callsign} set.');
    }
  } else if (existing != null) {
    profile = existing;
    out('Keeping station identity ${profile.callsign}.');
    // A name typed at setup is the owner's: it replaces whatever it was.
    final name = (o.nickname ?? '').trim();
    if (name.isNotEmpty && name != existing.nickname) {
      profile = existing.copyWith(nickname: name);
      await ProfileService.instance.update(profile);
      out('Station name: $name.');
    }
  } else {
    final keys = NostrKeyGenerator.generateKeyPair(callsignLength: length);
    profile = ProfileService.instance.buildFromNsec(
      keys.nsec,
      nickname: o.nickname ?? '',
      kind: CallsignKind.station,
      callsignLength: length,
    );
    await ProfileService.instance.saveAndActivate(profile, encrypt: false);
    out('Station identity ${profile.callsign} created.');
  }

  if (o.owners != null) {
    await _seedOwners(store, root, owners);
    out(
      owners.isEmpty
          ? 'No owner: the first local visitor can claim the web chat.'
          : 'Owner${owners.length > 1 ? 's' : ''}: '
                '${owners.map((w) => w.callsign).join(', ')}.',
    );
  }

  if (o.archiveQuotaGb != null) {
    final prefs = await PreferencesService.instance();
    prefs.archiveQuotaGb = o.archiveQuotaGb!;
    out(
      'Archive quota: ${o.archiveQuotaGb} GB'
      '${o.archiveQuotaGb == 0 ? ' (off)' : ''}.',
    );
  }

  return FirstRunResult(
    callsign: profile.callsign,
    owners: [for (final w in owners) w.callsign],
    archiveQuotaGb: o.archiveQuotaGb,
  );
}

String _readNsec(String path) {
  final String nsec;
  try {
    nsec = File(path).readAsStringSync().trim();
  } on FileSystemException catch (e) {
    throw FirstRunException('cannot read $path: ${e.message}');
  }
  if (!NostrKeyGenerator.isValidNsec(nsec)) {
    throw FirstRunException('$path does not hold a valid nsec');
  }
  return nsec;
}

/// The web chat administrator (the first owner) and the station's owners
/// (all of them). An empty list clears both: the station is claimed later.
Future<void> _seedOwners(
  FileKeyValueStore store,
  String root,
  List<Owner> owners,
) async {
  if (owners.isEmpty) {
    await store.remove(WebChatApi.adminKey);
  } else {
    final first = owners.first;
    await store.setString(
      WebChatApi.adminKey,
      jsonEncode({
        'call': NostrCrypto.bareCallsign(first.callsign),
        'key': first.keyHex,
      }),
    );
  }

  // The station's own record of who administers it (XprsDeviceAdmin keeps
  // the same file; `ts` is its replay guard and stays as it was).
  final f = File('$root/station/admin.json');
  Map<String, dynamic> j = {};
  if (f.existsSync()) {
    try {
      j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      j = {};
    }
  }
  j['owners'] = [for (final w in owners) w.callsign];
  await f.parent.create(recursive: true);
  await f.writeAsString(const JsonEncoder.withIndent('  ').convert(j));
}
