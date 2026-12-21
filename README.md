# server

The XPRS server edition: a headless XPRS station for Linux, in plain Dart.
One binary, no Flutter, no screen. It runs the same core as the
[app](https://github.com/xprs-dev/app) ([core](https://github.com/xprs-dev/core)),
so its rules for delivery, archiving and bridging are the phone's rules.

What it does:

| | |
|---|---|
| **Reticulum transport node** | accepts Reticulum clients (Sideband, NomadNet, XPRS apps, ESP32 stations) on TCP 4242, keeps uplinks to the public hubs and forwards for everything it can reach. The same port speaks XPRS as text (XPRS.md 24.4) |
| **Bridge for local devices** | the XPRS LAN bearer (UDP 4242) and Reticulum LAN discovery, bridged onto the internet path through the core's one receive door |
| **Public archive** | keeps public history for others (XPRS.md 12.9.4) |
| **Web chat** | serves the page from [portal](https://github.com/xprs-dev/portal) on HTTP (port 80 by default) with the core's `WebChatApi`: a browser that reaches the server chats with no install. The browser holds the key and signs; the server never sees it |

It has its own identity, an `X3` (fixed station) callsign made on first run,
never the operator's phone profile. No wapps, no BLE yet (`../xprs/docs/plan-server.md`
has the phases).

## Install

The whole setup, with the home router and the name under xprs.dev, step by
step: **https://xprs.dev/server**.

The one-line install, for a 64-bit ARM (Raspberry Pi OS) or x86-64 Linux
machine with systemd:

```sh
curl -fsSL https://xprs.dev/server/install.sh | sudo sh
```

The script only fetches the program for this machine from the newest release
and checks its sha256; the program then sets itself up (`xprs-server setup`,
`lib/setup/wizard.dart`): a system service, web chat on port 80. It asks for
the station identity (a random X3 callsign; `r` for another, `i` to import an
nsec), an optional station name (none by default: the callsign alone), the
owner's npub (web chat administrator and owner in the phone's
Devices app; up to four), whether to host the world maps (about 150 GB,
downloaded right after setup), and the archive quota from a menu (95%, 90% or
75% of what is left after the maps and a 10 GB margin, an amount, or off). It
shows the plan, applies it, and ends with the station's callsign, address,
owner, quota and maps status. A re-run shows the station and keeps everything
unless you choose to change something; replacing the identity needs the
callsign typed back. Without a terminal (`--no-input`) nothing is asked: an
existing station is kept, a new one gets a random identity, 90% of the room
and no maps unless `--maps`.
For a service of your own user on port 8080, without root:

```sh
curl -fsSL https://xprs.dev/server/install.sh | sh -s -- --user
```

To review the script before running it, or to install by hand:

```sh
curl -fsSL https://xprs.dev/server/install.sh -o install.sh
less install.sh
sudo sh install.sh
```

```sh
# arm64 on a Raspberry Pi, x64 on a PC
ARCH=arm64
wget https://github.com/xprs-dev/server/releases/latest/download/xprs-server-linux-$ARCH
wget https://github.com/xprs-dev/server/releases/latest/download/xprs-server-linux-$ARCH.sha256
sha256sum -c xprs-server-linux-$ARCH.sha256
chmod +x xprs-server-linux-$ARCH
sudo ./xprs-server-linux-$ARCH setup
```

The script takes `--user`, `--beta`, `--version TAG` and `--uninstall`, and
passes every other option to `setup`: `--no-input`, `--owner NPUB`
(repeatable), `--nickname NAME`, `--quota-gb N`, `--maps`/`--no-maps`, `--maps-dir DIR`,
`--nsec-file FILE`, `--callsign-length N`, `--replace-identity` (with
`--no-input`) and `--dry-run`. That is the whole install: the program carries
its web page, the map helper and its database engine (zx, pure Dart) inside
itself, so there is nothing else to download and no library to install.

The maps are `tool/maps_monthly.sh` and `tool/pmtiles_zoom_cut.py` with their
systemd timer, embedded in the program (`tool/embed_maps.dart` regenerates
`lib/maps/maps_files.dart` after an edit). Setup writes them to
`<maps dir>/bin`, shares the folder as an XPRS folder and starts the first
download at once. `xprs-server maps` says how far it is.

**Update:** it happens by itself. The installer adds a timer that runs
`xprs-server update` every six hours: when a newer release is on GitHub,
the binary for this machine is downloaded, its `.sha256` checked, installed
in place and the service restarted; if the new program does not stay up,
the old one comes back and the failed binary is kept as `xprs-server.failed`.
`auto_update` in the config picks `stable` (releases marked latest, the
default), `beta` (every release) or `off`, and the administrator can switch
automatic updates off from the page (Administration, Updates). By hand at
any time:

```sh
xprs-server --version
sudo xprs-server update --dry-run     # what is on GitHub, change nothing
sudo xprs-server update               # install it now (--force: even when switched off in Administration)
```

Downloading a release and running `sudo ./xprs-server install-service`
again still works and keeps your config file, data, station identity,
administrator, quota and map choice unless a setup flag says otherwise.

To just try it without installing:

```sh
./xprs-server --data-dir ~/xprs-data --http-port 8080
```

## Uninstall

The online uninstaller stops and removes the service, its units, and the
installed program, but keeps the config file and station data:

```sh
curl -fsSL https://xprs.dev/server/uninstall.sh | sudo sh
```

For a service of your own user on port 8080:

```sh
curl -fsSL https://xprs.dev/server/uninstall.sh | sh -s -- --user
```

Both accept `--dry-run`. To delete the identity and archive too, remove
`/etc/xprs-server` and `/var/lib/xprs-server` (system) or
`~/.config/xprs-server` and `~/.local/share/xprs-server` (user) by hand.
The online script removes the installed program too.
`xprs-server uninstall-service [--user]` removes only the service and keeps
the program.

## A name of its own: `<callsign>.xprs.dev`

Every station can have a name that does not change with its address. The
station asks the names keeper (`names_keeper`, default
`https://names.xprs.dev`) with a signed claim; its callsign is derived from
its key, so the claim alone proves the right to the label and nobody
registers anything (XPRS.md 13.0.3). The name is tested from outside, gets
its certificate and becomes the station's published link. A label stays
with its first key for six months after that key's last claim.

More names can point at the same server, a hub's own name for instance:
`also_names` (or `--also-name`) lists them, and each is tested from outside
and added to the certificate after the station's own name, which stays its
published address. Their DNS records are the operator's.

## A name that is the portal: `portal_host`

[xprs.dev/in](https://xprs.dev/in) is the app a browser opens to reach ANY
station over Reticulum: it finds the station, opens a link to it, checks its
proof and then shows that station's portal page. It is all static, so a
server can serve it itself. Name one of its names in `portal_host` (or
`--portal-host`) and that one name becomes the app:

| | |
|---|---|
| `xprs.chat/X3N5K5` | that station's portal |
| `xprs.chat/g/<name>` | that group's |
| `xprs.chat/` | the visitor's own, on an archive that keeps their mail |

The address is then as short as the name, the app installs under it, and the
gateway it opens its Reticulum link through is this same server on the same
origin. Every other name of the server is unchanged and still serves this
station's own web chat page, and `/api/...`, `/rns` and `/lib/...` stay the
station's doors on this name too.

The name needs a certificate like any other: put it in `also_names`, and
point its DNS at this server.

```yaml
portal_host: xprs.chat
also_names: [xprs.chat, www.xprs.chat]
```

The app is inside the binary, like the page: `tool/sync_shell.sh` refreshes
`web/shell/` and `lib/web/portal_shell.dart` from the site repository
(`xprs-dev/xprs-dev.github.io`, `in/`), and `test/portal_site_test.dart`
fails when they are out of date.

One server keeps the zone for everybody: `names_zone` and `names_token`
(a deSEC token) in its config make it the keeper, reachable at
`names.<zone>`. Records live in a zxdb store under its data directory. An
operator frees a label whose key was lost with:

```sh
sudo xprs-server names-release X3ABCD
```

## A Reticulum node

Every server is a Reticulum transport node on TCP 4242 (`rns_port`), IPv4 and
IPv6 on one socket, and the same port speaks XPRS as text (XPRS.md 13.4). The
server asks the router for 4242 with its web ports; the names keeper pings it
from outside with each claim, and once the ping comes back the server
announces itself as `dial:<callsign>.xprs.dev` so other stations and phones
can connect to it. A stock Reticulum client uses it as a `TCPClientInterface`
with `target_host = x3abcd.xprs.dev` and `target_port = 4242`.

## Bots

A server runs bots (XPRS.md 3.3): an `X2` callsign whose key is made on this
machine, and a script written in C over `apps/sdk/bot.h`, the same script and
the same archive (`bots/bot_<CALL>.zx`) the Bots wapp uses on a phone. The
core holds the key and decides who may talk to it; the script runs in
`lib/bots/bot_host.dart` on the WebAssembly runtime (`lib/libwasm_run_dart.so`
beside the binary, attached to every release and installed by `update`).

With the service stopped:

```sh
xprs-server bot create Karma          # prints the new X2 callsign
xprs-server bot module X2ABCD karma.wasm
xprs-server bot about X2ABCD "Karma, the official XPRS network bot"
xprs-server bot kv X2ABCD telegram_token /path/to/token   # a value from a file
xprs-server bot on X2ABCD
xprs-server bot list
```

## Build from source

Checked out beside `core` and `reticulum-dart`, with `zx` at
`../../x1watt/zx` as the pubspec expects:

```sh
dart pub get
dart compile exe bin/xprs_server.dart -o build/xprs-server
```

To rebuild the web chat page, `portal` must also be checked out next to this
repo. The page is built into the program from `lib/web/embedded_page.dart`
(committed). After the page changes in `portal`, run `tool/sync_web_chat.sh`
to rebuild `web/chat_page.html` and that file.

## Run

The core keeps its tree under `$HOME/.local/share/xprs`, so the server needs
its own HOME. `--data-dir` (or `data_dir` in the config file) makes the server
restart itself with that HOME; the service does the same through its unit. The
same machine's desktop app then keeps its own profile. The log goes to stdout,
and also to `log_file` if set.

Port 80 without root: use the system service (it has `AmbientCapabilities`),
or `sudo setcap cap_net_bind_service=+ep xprs-server`.

## Options and the config file

Every option can be a flag or a line in a YAML file. Precedence: **flag >
config file > built-in default**.

| Config key | Flag | Default | |
|---|---|---|---|
| `http_port` | `--http-port` | 80 | web chat port |
| `http_address` | `--http-address` | 0.0.0.0 | `127.0.0.1` for this machine only |
| `rns_port` | `--rns-port` | 4242 | Reticulum TCP port |
| `hubs` | `--hub host[:port]` (repeat) | the core's list | uplinks |
| `nickname` | `--nickname` | Archive | name given to a new identity; a station still named "XPRS server" (the former default) is renamed |
| `public_archiver` | `--[no-]public-archiver` | on | keep public history for others |
| `public_moderators` | `--[no-]public-moderators` | on | honour removals in the Regional and Global rooms by the keys listed at xprs.dev/moderators.json |
| `also_names` | `--also-name <host>` (repeat) | none | more names that point here, put on the certificate |
| `portal_host` | `--portal-host` | none | one of this server's names serves the portal app (above) instead of this station's page |
| `data_dir` | `--data-dir` | HOME as it is | identity, archive, settings |
| `log_file` | `--log-file` | stdout only | also append the log here |

The file is found in this order: `--config PATH`, `$XPRS_SERVER_CONFIG`,
`$XDG_CONFIG_HOME` or `~/.config/xprs-server/config.yaml`,
`/etc/xprs-server/config.yaml`. No file is fine. An unknown key or a bad value
stops the server with a clear message (exit 2).

```sh
xprs-server init-config        # write a commented starting file
xprs-server print-config       # every option in effect, and where it came from
```

## Start at boot

```sh
sudo ./xprs-server setup                    # system: ask, install, start on port 80
./xprs-server setup --user                  # this user only: port 8080, no root
xprs-server setup --dry-run                 # show what would change, do nothing
xprs-server maps                            # the world maps: downloading, ready, failed
sudo xprs-server install-service            # only rewrite the units and restart, ask nothing
xprs-server service-status [--user]
xprs-server uninstall-service [--user]      # keeps your config and data
xprs-server update [--dry-run]              # install a newer release now
```

| System | Status |
|---|---|
| Linux with systemd | done. `--system`: unit in `/etc/systemd/system`, binary in `/opt/xprs-server`, config `/etc/xprs-server/config.yaml`, data `/var/lib/xprs-server`. `--user`: unit in `~/.config/systemd/user`, runs the binary in place; run `loginctl enable-linger $USER` to start at boot without logging in |
| Linux without systemd | prints how to run it from your init system |
| macOS (launchd), Windows | not yet; the same `install-service` command will do it. Prints the manual steps meanwhile |

Installing again updates the binary and restarts the service; your config file
is never overwritten, and the station identity, administrator, quota and map
choice are kept. Newer releases install themselves (see Update above). After editing the config: `systemctl restart xprs-server`
(`systemctl --user restart ...` for a user service).

On a public address, put TLS in front (Caddy, nginx); the server trusts
`X-Forwarded-For` only from loopback.

## Check it

```sh
curl http://127.0.0.1/api/services
dart run tool/smoke_send.dart http://127.0.0.1:80   # sign, post, read back
dart test
```

## License

BSD-3-Clause, copyright Max Brito and XPRS contributors. See [LICENSE](LICENSE).
