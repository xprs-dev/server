# Reusable code (server)

Read this before writing something new. The bulk of what the server reuses is
the core; `../core/docs/reusable.md` lists it.

| What | Where | Reuse it for |
|---|---|---|
| `FileKeyValueStore` | `lib/host/file_key_value_store.dart` | any host of the core with no shared_preferences: the core's `KeyValueStore` over one JSON file, atomic replace, writes coalesced per event-loop turn, a damaged file kept aside |
| `StationWebServer`, `RnsGateway`, `StationReach` | core `services/station/*_io.dart` | moved to core 2026-11-29: the web side, the browser gateway and the public name, the same on a phone. The server only passes its config |
| `Station.webChatApi()` | `lib/station.dart` | the core's `stationWebChatApi` with the server's store and network; `StationHost.run` does the rest of the wiring, as on a phone |
| `parseHostPort` | `lib/station.dart` | `host[:port]` hub entries, default 4242. Duplicates `_parseHostPort` in the app's `rns_autostart.dart`: move both to core when either changes |
| `LogService.onLine` | core `services/log_service.dart` | a host that prints the log (console, journal) |
| `tool/smoke_send.dart` | | signing an XPRS packet with a throwaway key and posting it as a visitor; the pattern for any API smoke test |
| `HeartbeatKeepAlive` | core `platform/heartbeat_keep_alive.dart` | the core's heartbeat on a host with no native one; the server and the desktop app both use it (2 s) |
| `ServerConfig` + `loadConfigFile` / `findConfigFile` | `lib/config/server_config.dart` | layered options (default < YAML file < flags) that remember their source, strict on unknown keys. A host with a config file (the desktop app's headless mode, the CLI) can copy the pattern; `defaultConfigYaml` documents every key as comments |
| `parseInvocation` | `lib/cli/cli.dart` | `command [flags]` where only flags actually typed become overrides (`wasParsed`), so defaults never hide the file's values |
| `AutostartBackend` / `ServiceStep` / `runSteps` | `lib/autostart/autostart.dart` | boot integration per OS as dry-runnable steps. Nothing in it is server-specific except names: a candidate for core so the desktop app's "start with the computer" can add launchd and Windows backends to the same interface |
| `SystemdBackend`, `renderUnit` | `lib/autostart/systemd.dart` | a systemd unit (system or user) generated from the binary's own path |
| `tool/embed_page.dart` + `embeddedPage()` | `tool/`, `lib/web/embedded_page.dart` | shipping a data file inside a `dart compile exe` binary (gzip + base64 in a generated const). Any host that must be a single file |
| `tool/public_name_check.dart` | | what the public-name loop sees from a machine (public addresses, nip.io names, the UPnP router), changing nothing |
| `Station.isLocalPeer` | `lib/station.dart` | "is this visitor on our network": private addresses plus the IPv6 /64s the machine holds (read at most once a minute) |
| `Updater` | `lib/update/updater.dart` | a compiled program that follows its GitHub releases: `/releases/latest` (stable) or `/releases` (beta) by channel, the asset for `uname -m`, the `.sha256` beside it, download and digest check, atomic replace through `.new` keeping `.prev`, restart, and rollback when the service is not active afterwards. `XPRS_UPDATE_API` redirects the API host, so a test serves GitHub from a local `HttpServer` (test/update_test.dart). Any single-binary host (the desktop app's headless mode, a future CLI) can reuse it as is |
| `compareSemver` | `lib/update/updater.dart` | the app's `update_models.dart` function, copied: pre-release aware, build metadata ignored. Move to the core when a third host needs it |
| `renderUpdateService` / `renderUpdateTimer` | `lib/autostart/systemd.dart` | a oneshot service plus a timer with boot delay, period, jitter and `Persistent=true`: the shape for any periodic job the installer should set up |
| `tool/update_version.dart` + `lib/version.dart` | | the app's pattern: a generated constant from `pubspec.yaml`, with a test that fails when they differ |
| `ZxNamesStore` | `lib/host/zx_names_store.dart` | the core's `NamesStore` over a zxdb key-value store (one `.zx` file, JSON rows, group commit): the shape for any small keyed table a host keeps for the core without SQLite |
| `_namesRelease` / `_namesReleaseRequests` | `bin/xprs_server.dart` | an operator command that reaches a running service through a request file in the service's own directory, acted on by its tick: the pattern for any local-only administrative act on a sandboxed service |
| `SetupTerm` / `TtyTerm` / `ScriptedTerm` | `lib/setup/term.dart` | a pretty terminal for any interactive command: banner, sections, aligned fields, framed cards, ✔/! marks, colour only on a real terminal (NO_COLOR, TERM=dumb), ASCII when the locale is not UTF-8; questions on /dev/tty so `curl | sh` works. `ScriptedTerm` answers from a list for tests |
| `SetupWizard` + `SetupHost` | `lib/setup/wizard.dart` | a question flow that only talks to a terminal and a host interface, so every path is tested with scripted answers and a fake machine (test/wizard_test.dart). The shape for any further interactive command |
| `QuotaPlan`, `diskSpaceOf`, `bytesUnder` | `lib/setup/disk.dart` | disk size and free space (`df -Pk`, Linux and macOS), and a "share of what is really available" menu: free + already own − still to come − margin |
| `MapsStatus` / `readMapsService` | `lib/maps/maps_status.dart`, `maps_systemd.dart` | reading a background download's state from its folder (part file + a hidden state file with the expected size) plus its systemd unit and timer; one line for a person. The pattern for any long job the server runs beside itself |
| `tool/embed_maps.dart` + `mapsFile()` | `lib/maps/maps_files.dart` | small text files (scripts, units) inside the binary as base64, with a test that fails when the generated file is stale: the program installs them itself, no download |
| `StationState.read` | `lib/setup/station_state.dart` | what an installed station is (callsign, owners, web chat admin, quota, maps folder, port) from its files, without starting it |
| `runFirstRun` owners | `lib/setup/first_run.dart` | seeding owners: the first npub is the web chat administrator (`WebChatApi.adminKey`), all are written to `station/admin.json` as `XprsDeviceAdmin` keeps it (its `ts` replay guard untouched) |


## The Reticulum gateway (`lib/http/rns_gateway.dart`)

`/rns` on the web server: browsers connect by WebSocket and become quiet
clients of the node (spec/API-HTTP.md, "A gateway"). Control frames `hello`
and `resolve`; per-client limits. `tool/gateway_probe.dart` (Dart) and
`tool/gateway_browser_check.py` (headless Chromium with rns.js) exercise it.

## The page's libraries in the binary (2026-11-29)

`tool/embed_page.dart` embeds `web/lib/*` next to the page: `embeddedLibs()`
gives name -> gzipped bytes, and `StationWebServer(libs:)` answers
`/lib/<name>` with them (gzip or plain, a day's cache). The app's
`ShareAppService._lib` gives the same from its assets. A further
static file the page needs goes the same way, never to a CDN.

## Collections on a server (2026-11-30)

- `collections:` in the config (or `--collection-file`, repeatable): each
  sealed `.zx` served by hash on every lane through the core's
  `XprsServedCollection`, beside `share_dirs`.
- `xprs-server collection <command> <file.zx> ...` (`lib/cli/collection_cli.dart`,
  `runCollection`): create, add (a file or a whole directory), rm, mv, meta,
  maintainers, list, changes, seals, signed as the station (the profile's
  nsec, in the data dir; a `data_dir` elsewhere relaunches with it as `run`
  does). Every command is a call into the core's `XprsCollectionBook`.

## Log size limit (2026-12-05)

`journaldDropIn` + `renderJournaldLimit()` in `lib/autostart/systemd.dart`: the
system install writes a journald drop-in (`SystemMaxUse=1G`) and restarts
journald; uninstall removes it. Reuse the same pattern (own drop-in under
`*.conf.d/`, named `50-` so admins override with a later name, removed on
uninstall) for any other system-wide limit the server needs.

## Renaming an option (2026-12-19)

`formerOptionNames` + `_formerNamesRead()` in `lib/config/server_config.dart`:
an old option name in a config file is read as its new name, and the new name
wins when both are given. Add a line to the map for any future rename instead
of writing a second reader; the CLI keeps the old flag beside the new one with
`hide: true` (`lib/cli/cli.dart`, `public-archiver`). Config files are never
rewritten by an update, so a former name stays in the map
(app `docs/renaming-archive.md`).


### What a person's wapp keeps between logins (lib/wapps/person_kv.dart)

`PersonKv` is the `hal_kv_*` of a wapp in the terminal: one zxdb key-value
store for the station (`wapps-kept/kv.zx`), one entry per callsign and wapp,
at most 24 KB each, written when the wapp changes something. `PersonWapp`
loads it at start and keeps it through the link's `onKv`. A wapp that needs
more, or rows to search, uses its own database (`hal_db_*`), which lives only
as long as the login. Games keeps a character there.

A key that begins with `all/` is one value for every visitor of that wapp
(`PersonKv.shared` / `keepShared`, at most 16 KB): the module asks the server
for it each time (`kv_all`), so the players of a game see each other.


### What filled the memory (tool/memwatch/)

`xprs-memwatch` is a small program beside the server (its unit file is next to
it). It asks the kernel once a second how much program memory the server has,
and above 800 MB writes a report to `/var/lib/xprs-memwatch` (root only): the
largest objects of the Dart heap, the classes that take most, and for a long
text its shape with every letter and digit masked. Never the text: the memory
holds what people wrote and may hold a visitor's nsec. The server stands still
for at most four seconds, not more often than every ten minutes.

`xprs-memwatch --now PID DIRECTORY` writes a report of any Dart program at
once (the bench). The class numbers it knows are those of Dart 3.13 on x86-64;
a new SDK may move them (`CID_` at the top of the source).
