/*
 * The station: the core brought up with no screen, in the order the app's
 * boot uses (lib/main.dart, PermissionGate.startGatedServices,
 * rns_autostart.dart), minus everything that is a wapp, a widget or a radio.
 *
 *   1. CoreHost: the server's answers (a JSON settings file, a heartbeat
 *      for the catch-up poll; everything else keeps its headless default —
 *      no keychain, no battery, no BLE).
 *   2. Storage root and profile: this station's OWN identity (an X3, a fixed
 *      station), made on first run, never the operator's phone profile.
 *   3. The mesh core (archive, custody, the XPRS LAN bearer, the bridge).
 *   4. Reticulum: a transport node accepting clients on TCP, with uplinks to
 *      the public hubs, kept topped up.
 *   5. The web chat (core StationWebServer), the same a phone serves.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';


import 'bots/bot_host.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/platform/heartbeat_keep_alive.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/profile/profile_service.dart';
import 'package:xprs_core/src/profile/storage_paths.dart';
import 'package:xprs_core/src/services/firmware/firmware_mirror.dart';
import 'package:xprs_core/src/services/updates/app_release_mirror.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/mesh/mesh_service.dart';
import 'package:xprs_core/src/services/mqtt/xprs_mqtt_listener_io.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/reticulum/hub_redial.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';
import 'package:xprs_core/src/services/reticulum/stun_server_io.dart';
import 'package:xprs_core/src/services/station/station_host.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_lan.dart';
import 'package:xprs_core/src/services/xprs/xprs_identity_adopt.dart';
import 'package:xprs_core/src/services/xprs/xprs_shared_folder.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_follow_io.dart';
import 'package:xprs_core/src/services/collections/collection_index_io.dart';

import 'config/server_config.dart';
import 'host/file_key_value_store.dart';

class StationConfig {
  /// Where the settings file lives (the core's tree is under $HOME, see
  /// bin/xprs_server.dart).
  final String settingsPath;
  final int rnsPort;
  final List<String>? hubs; // null: the core's default list
  final String nickname;

  /// Keep public history for others (XPRS.md 12.9.4).
  final bool publicArchiver;

  /// Honour the public rooms' moderators (XPRS.md 10.10.3).
  final bool publicModerators;

  /// Use the local network lanes (core XprsLan.enabled).
  final bool lan;

  /// Directories shared read-only as XPRS folders (`share_dirs`).
  final List<String> shareDirs;

  /// Collections served (`collections`).
  final List<String> collections;

  /// Collections kept from another station (`keep_collections`).
  final List<({String id, String holder, String path})> keepCollections;

  /// Meshtastic regions whose MQTT feed is listened to (`meshtastic_mqtt`).
  final List<String> meshtasticMqtt;

  const StationConfig({
    required this.settingsPath,
    this.rnsPort = 4242,
    this.hubs,
    this.nickname = ServerConfig.defaultNickname,
    this.publicArchiver = true,
    this.publicModerators = true,
    this.lan = true,
    this.shareDirs = const [],
    this.collections = const [],
    this.keepCollections = const [],
    this.meshtasticMqtt = const [],
  });
}

class Station {
  Station(this.config);
  final StationConfig config;
  Timer? _hubTick;
  StunServer? _stun;
  Timer? _shareTick;
  FileKeyValueStore? _store;
  WebChatApi? _api;

  String get callsign => MeshService.instance.tableCallsign;

  Future<void> start() async {
    final store = await FileKeyValueStore.open(config.settingsPath);
    _store = store;
    CoreHost.openPreferences = () async => store;
    // The heartbeat the core's catch-up poll runs on (XPRS.md 12.10.1): the
    // server asks reachable stations and archivers for the history it missed.
    CoreHost.keepAlive = HeartbeatKeepAlive(every: const Duration(seconds: 2));

    await initStorageRoot();
    final prefs = await PreferencesService.instance();
    await ProfileService.instance.load();
    await _ensureIdentity();
    if (config.hubs != null) prefs.rnsBootstrapServers = config.hubs!;

    // An always-on, mains-powered station is a public archiver that keeps
    // history for others (XPRS.md 12.9.4) unless the config says otherwise.
    await store.setBool('xprs.public', config.publicArchiver);
    await prefs.setXprsAlwaysOn(config.publicArchiver);
    await prefs.setXprsHonourPublicModerators(config.publicModerators);

    xprsBindWireCallsign();
    XprsLan.enabled = config.lan;
    await MeshService.instance.start(canAdvertise: false);
    // The bots this station runs (XPRS.md 3.3): the core holds their keys
    // and gate; their scripts run here (lib/bots/bot_host.dart).
    // A server has no person profile: a bot it runs belongs to the
    // station's owners (XPRS.md 11.9 owner:), who command it and whom
    // bot.h names as owner(). The profiles alone left Karma ownerless.
    XprsBots.instance.owners = DeviceIdentity.instance.owners;
    unawaited(ServerBots.instance.start().catchError(
        (Object e) => LogService.instance.add('bots: not started: $e')));
    // The archiver its administrator runs: the same wiring as a phone's
    // (StationHost.run): mesh settings, rooms shared with other stations.
    // Its own maps first: listed after the hubs answered (12 to 19 s), the
    // first visitors made it search other stations for a map it holds. A
    // folder never hashed before takes longer than this and is listed when
    // it is ready.
    await _listShared().timeout(const Duration(seconds: 3), onTimeout: () {});
    StationHost.instance.run(_api ??= _webChatApi());
    // The collections this station follows: it asks their holders what
    // changed, on its own slow cadence and when they come into reach.
    XprsCollectionFollows.instance.self = StationHost.instance.selfCall;
    // The archiver's index of who holds which file (XPRS.md 12.9.2): the
    // collections holders announce are indexed, never kept.
    unawaited(XprsCollectionFollows.instance
        .start()
        .then((_) => XprsCollectionIndexer.instance.start()));
    LogService.instance.add('server: mesh core up as $callsign');
  }

  /// Reticulum and the hub uplinks. Separate from [start] because dialling
  /// the hubs takes seconds per hub: the web chat comes up first.
  Future<void> startNetwork() async {
    await _startRns();
    // The same net the app keeps under its uplinks: re-dial hubs that dropped.
    _hubTick = Timer.periodic(const Duration(minutes: 5), (_) => _topUpHubs());
    RnsService.instance.onLinkDown = () => unawaited(_topUpHubs());
    // A hub that restarts is not listening yet: again in some seconds.
    final redial = HubRedial(
        attempt: _topUpHubs,
        connected: () => RnsService.instance.connectedHubs);
    RnsService.instance.uplinkDowns.listen(redial.lost);
    _shareFolders();
    unawaited(_serveCollections());
    // The released board firmware, kept and served by digest like a phone
    // does (core firmware_mirror.dart): a server is always on and on the
    // hubs, the holder a board on the internet finds first.
    startFirmwareMirror();
    // The newest app releases, read from xprs.dev every hour and served by
    // digest (core app_release_mirror.dart): the phones and desktops ask the
    // archives who holds them and fetch from here, not from the web. Always
    // on for a server, whatever its preferences. After the firmware mirror,
    // which sets the files served past the history budget.
    startAppReleaseMirror(always: true);
  }

  final List<XprsServedCollection> _collections = [];

  /// `collections`: each one's files served by hash on every lane, the
  /// kept copies too. A collection that does not open is logged and
  /// skipped. Serving starts first: a question asked while they open
  /// waits for them (XprsServedCollection.startAll).
  Future<void> _serveCollections() async {
    final have = <String>[];
    for (final p in [
      ...config.collections,
      for (final k in config.keepCollections) k.path,
    ]) {
      if (await File(p).exists()) have.add(p);
    }
    // Which version of each collection was announced, kept beside the
    // shared folders' state (HOME is the data directory).
    XprsServedCollection.stateDir =
        '${Platform.environment['HOME'] ?? '.'}/.local/share/xprs/collections';
    final serving = XprsServedCollection.startAll(have);
    final follows = XprsCollectionFollows.instance;
    await follows.start();
    for (final k in config.keepCollections) {
      if (!have.contains(k.path)) {
        // No copy yet: served from its first version kept.
        LogService.instance.add('collection ${k.path}: no copy yet; served once kept');
        unawaited(XprsCollectionBook.versions
            .firstWhere((v) => v.path == File(k.path).absolute.path)
            .then((_) => XprsServedCollection.startAll([k.path]).then(_collections.addAll),
                onError: (_) {}));
      }
      await follows.keep(k.id, k.holder, k.path);
    }
    _collections.addAll(await serving);
  }

  late final List<XprsSharedFolder> _shared = [
    for (final d in config.shareDirs)
      XprsSharedFolder(d,
          indexDir: '${Platform.environment['HOME'] ?? '.'}/.local/share/xprs/shared-folders'),
  ];

  /// Holds what the shared folders have in them; nothing is published yet.
  Future<void> _listShared() async {
    for (final f in _shared) {
      try {
        await f.list();
      } catch (e) {
        LogService.instance.add('shared folder ${f.dir}: $e');
      }
    }
  }

  /// `share_dirs`: each directory held, served and published as a folder
  /// (the core's XprsSharedFolder), looked at again every hour for files
  /// added or replaced (the maps job runs monthly).
  void _shareFolders() {
    if (config.shareDirs.isEmpty) return;
    Future<void> all() async {
      for (final f in _shared) {
        await f.refresh();
      }
    }

    unawaited(all());
    _shareTick = Timer.periodic(const Duration(hours: 1), (_) => unawaited(all()));
  }

  Future<void> _ensureIdentity() async {
    final active = ProfileService.instance.activeProfile;
    if (active != null) {
      // Still called by a former default, which nobody chose: the name
      // goes (aired with its next identity), unless the config names it.
      final old = active.nickname;
      if (ServerConfig.formerDefaultNicknames.contains(old) &&
          config.nickname != old) {
        await ProfileService.instance
            .update(active.copyWith(nickname: config.nickname));
        LogService.instance.add(config.nickname.isEmpty
            ? 'server: default name "$old" removed'
            : 'server: renamed "$old" to "${config.nickname}"');
      }
      return;
    }
    final svc = ProfileService.instance;
    final seed = svc.generatePreview();
    final profile = svc.buildFromNsec(
      seed.nsec,
      nickname: config.nickname,
      kind: CallsignKind.station,
    );
    // No keychain on a server: the profile is protected by the data
    // directory's permissions (0700, a dedicated user), not a device key.
    await svc.saveAndActivate(profile, encrypt: false);
    LogService.instance.add('server: new station identity ${profile.callsign}');
  }

  Future<void> _startRns() async {
    final rns = RnsService.instance;
    // The node's files, where the app keeps them (rns_autostart.dart): above
    // all the identity, which peers learn paths by and must survive a restart.
    final ws = wappsDataStorage(PreferencesService.instanceSync!);
    rns
      ..identityPath = ws.getAbsolutePath('rns_identity.key')
      ..relayStorePath = ws.getAbsolutePath('social.zx')
      ..callPeersPath = ws.getAbsolutePath('call_peers.json')
      ..partialStoreDir = ws.getAbsolutePath('partials')
      ..folderStorePath = ws.getAbsolutePath('folders.json')
      ..diskFoldersPath = ws.getAbsolutePath('disk_folders.json')
      ..subscriptionsPath = ws.getAbsolutePath('folder_subscriptions.json')
      ..folderExportDir = ws.getAbsolutePath('opened')
      ..serveStatsPath = ws.getAbsolutePath('serve_stats.zx')
      ..popularityPath = ws.getAbsolutePath('folder_popularity.zx')
      ..followsPath = ws.getAbsolutePath('host_follows.json')
      ..diskIndexPath = ws.getAbsolutePath('disk_index.zx')
      ..observedStorePath = ws.getAbsolutePath('observed.zx');
    final name = callsign.isNotEmpty ? callsign : 'xprs';
    // A server always accepts clients: tcpserver mode makes it a transport
    // node for whoever dials in (and speaks XPRS text on the same port).
    final ok = await rns.start(
      mode: 'tcpserver',
      port: config.rnsPort,
      announceName: name,
    );
    LogService.instance.add(
      ok
          ? 'server: Reticulum transport on tcp :${config.rnsPort}'
          : 'server: Reticulum did not start',
    );
    // Two clients of this hub that share a file ask it how the other can
    // reach them, and then need it no more (stun_server_io.dart).
    if (ok && config.lan) _stun = await StunServer.start(RnsService.stunPort);
    await _topUpHubs();
    // On Meshtastic's broker both ways (app docs/plan-mqtt.md): what it takes
    // enters through the receive door like a wire off Reticulum, and what the
    // stations around us said goes up, with this station as the gateway.
    if (config.meshtasticMqtt.isNotEmpty) {
      XprsMqttListener.instance
          .start(regions: config.meshtasticMqtt, gatewayCall: callsign);
    }
  }

  Future<void> _topUpHubs() async {
    final rns = RnsService.instance;
    if (!rns.isUp) return;
    final servers = PreferencesService.instanceSync?.rnsBootstrapServers ?? [];
    for (final entry in servers) {
      final hp = parseHostPort(entry);
      if (hp == null) continue;
      if (rns.connectedHubs.contains('${hp.$1}:${hp.$2}')) continue;
      try {
        await rns.connectUplink(hp.$1, hp.$2);
      } catch (e) {
        LogService.instance.add('server: uplink ${hp.$1}:${hp.$2} failed: $e');
      }
    }
  }

  /// The visitor API, wired exactly as the app's share server wires it:
  /// posts go in through the one receive door, reads come from the archive.
  WebChatApi webChatApi() {
    unawaited(_readPrefixes()); // so the first visitor is judged right
    return _api ??= _webChatApi();
  }

  /// The wiring every deployment shares is the core's (stationWebChatApi);
  /// the server adds where its settings live, its switches and its network.
  WebChatApi _webChatApi() => stationWebChatApi(
        appPath: () => null,
        // The administrator and the visitor settings live with the station's.
        store: _store,
        // Administration, Updates: whether `xprs-server update` (the timer's
        // job) installs newer releases. Read back in bin/xprs_server.dart.
        hostSwitches: const {'auto_update': true},
        isLocalPeer: isLocalPeer,
      );

  /// This station's own public key as an npub, or null before it has one.
  String? get ownNpub {
    final n = ProfileService.instance.activeProfile?.npub ?? '';
    return n.startsWith('npub1') ? n : null;
  }

  Uint8List? keyFor(String call) => stationKeyFor(call);

  /// The station's own network: private addresses, plus the IPv6 /64s this
  /// machine has public addresses in (an IPv6 LAN hands out public ones).
  /// The interface list is read at most once a minute.
  bool isLocalPeer(String peer) {
    if (isPrivateAddress(peer)) return true;
    if (alsoLocal?.call(peer) ?? false) return true;
    final ip = InternetAddress.tryParse(peer.split('%').first);
    if (ip == null || ip.type != InternetAddressType.IPv6) return false;
    if (DateTime.now().difference(_prefixesAt) > const Duration(minutes: 1)) {
      unawaited(_readPrefixes());
    }
    return _prefixes.contains(_prefix64(ip));
  }

  Future<void> _readPrefixes() async {
    _prefixesAt = DateTime.now();
    try {
      final l = await NetworkInterface.list(type: InternetAddressType.IPv6);
      _prefixes = {
        for (final nic in l)
          for (final a in nic.addresses)
            if (!a.isLinkLocal && !a.isLoopback) _prefix64(a),
      };
    } catch (_) {}
  }

  /// More of the station's own network, from the host: the public IPv4 a
  /// device behind this router comes back as when it opens the public name
  /// (hairpin NAT); only machines behind that NAT share it.
  bool Function(String peer)? alsoLocal;

  Set<String> _prefixes = {};
  DateTime _prefixesAt = DateTime.fromMillisecondsSinceEpoch(0);
  static String _prefix64(InternetAddress a) =>
      a.rawAddress.sublist(0, 8).join('.');

  Future<void> stop() async {
    _stun?.close();
    _stun = null;
    _hubTick?.cancel();
    _shareTick?.cancel();
    for (final c in _collections) {
      await c.stop();
    }
    _collections.clear();
  }
}

/// "host:port" (port optional, 4242). Null for a blank entry.
(String, int)? parseHostPort(String entry) {
  final s = entry.trim();
  if (s.isEmpty) return null;
  final i = s.lastIndexOf(':');
  if (i <= 0 || i == s.length - 1) return (s, 4242);
  final host = s.substring(0, i).trim();
  final port = int.tryParse(s.substring(i + 1).trim()) ?? 4242;
  if (host.isEmpty) return null;
  return (host, port);
}
