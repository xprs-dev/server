#!/bin/sh
# XPRS server installer for Linux.
#
# One line (system service, web chat on port 80):
#
#     curl -fsSL https://xprs.dev/server/install.sh | sudo sh
#
# Review the script first:
#
#     curl -fsSL https://xprs.dev/server/install.sh -o install.sh
#     less install.sh
#     sudo sh install.sh
#
# It downloads the release for this machine from GitHub, checks its sha256,
# and runs `xprs-server install-service`. No other package is needed.
# A first install asks for the station identity, the web chat administrator,
# an archive quota and whether to share the existing map files. An interactive
# re-run asks again and replaces the identity by default; pass --keep-setup to
# keep the identity, administrator, quota and map choice. Without a terminal,
# a re-run keeps the existing station.
#
# Options:
#
#     --user             install a user service on port 8080, no root
#     --beta             install the newest release, including pre-releases
#     --version TAG      install a specific release, for example v1.0.0
#     --no-input         never ask; use defaults (keeps an existing station)
#     --nsec-file FILE   import an existing station nsec from FILE
#     --callsign-length N  callsign characters to show, 2-5 (default 4)
#     --admin-npub NPUB  web chat administrator
#     --admin-callsign C exact administrator callsign (default X1 + first 4)
#     --quota-gb N       archive quota in GB; 0 turns it off
#     --maps             install and share the existing map helper files
#     --no-maps          do not install maps
#     --maps-dir DIR     where the map files live
#     --force-setup      replace the identity and ask all setup questions (default)
#     --keep-setup       keep an existing station's identity and settings
#     --dry-run          show what would happen, change nothing
#     --uninstall        remove the service, keeping config and data
#     -h, --help         show this help
set -eu

REPO=${XPRS_REPO:-xprs-dev/server}
API=${XPRS_API:-https://api.github.com}
SCOPE=system
CHANNEL=stable
TAG=
DRY_RUN=0
UNINSTALL=0
NO_INPUT=0
NSEC_FILE=
CALLSIGN_LENGTH=
ADMIN_NPUB=
ADMIN_CALLSIGN=
QUOTA_GB=
MAPS=
MAPS_DIR=
FORCE_SETUP=1
FORCE_SETUP_EXPLICIT=0

usage() {
  cat <<'EOF'
Install the XPRS server on Linux.

Usage:
  install.sh [--user] [--beta] [--version TAG] [--no-input] [--dry-run]
             [--nsec-file FILE] [--callsign-length N] [--admin-npub NPUB]
             [--admin-callsign C] [--quota-gb N] [--maps|--no-maps]
             [--maps-dir DIR] [--keep-setup|--force-setup] [--uninstall]

  --user             install a user service on port 8080, no root
  --beta             install the newest release, including pre-releases
  --version TAG      install a specific release, for example v1.0.0
  --no-input         never ask; use defaults (keeps an existing station)
  --nsec-file FILE   import an existing station nsec from FILE
  --callsign-length N  callsign characters to show, 2-5 (default 4)
  --admin-npub NPUB  web chat administrator
  --admin-callsign C exact administrator callsign (default X1 + first 4)
  --quota-gb N       archive quota in GB; 0 turns it off
  --maps             install and share the existing map helper files
  --no-maps          do not install maps
  --maps-dir DIR     where the map files live
  --force-setup      replace the identity and ask all setup questions (default)
  --keep-setup       keep an existing station's identity and settings
  --dry-run          show what would happen, change nothing
  --uninstall        remove the service, keeping config and data
  -h, --help         show this help

Default: a system service on port 80, started at boot.
EOF
}

say() {
  printf '%s\n' "$*"
}

err() {
  printf 'xprs-server install: %s\n' "$*" >&2
  exit 1
}

if command -v curl >/dev/null 2>&1; then
  http_get() {
    curl -fsSL --retry 3 "$1"
  }
  download() {
    curl -fL --retry 3 --progress-bar -o "$2" "$1"
  }
  fetch() {
    curl -fsSL --retry 3 -o "$2" "$1"
  }
elif command -v wget >/dev/null 2>&1; then
  http_get() {
    wget -qO- "$1"
  }
  download() {
    wget -O "$2" "$1"
  }
  fetch() {
    wget -qO "$2" "$1"
  }
else
  err "curl or wget is required"
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --user) SCOPE=user ;;
    --beta) CHANNEL=beta ;;
    --dry-run) DRY_RUN=1 ;;
    --uninstall) UNINSTALL=1 ;;
    --no-input) NO_INPUT=1 ;;
    --nsec-file)
      shift
      [ $# -gt 0 ] || err "--nsec-file needs a path"
      NSEC_FILE=$1
      ;;
    --nsec-file=*) NSEC_FILE=${1#--nsec-file=} ;;
    --callsign-length)
      shift
      [ $# -gt 0 ] || err "--callsign-length needs a number 2-5"
      CALLSIGN_LENGTH=$1
      ;;
    --callsign-length=*) CALLSIGN_LENGTH=${1#--callsign-length=} ;;
    --admin-npub)
      shift
      [ $# -gt 0 ] || err "--admin-npub needs an npub"
      ADMIN_NPUB=$1
      ;;
    --admin-npub=*) ADMIN_NPUB=${1#--admin-npub=} ;;
    --admin-callsign)
      shift
      [ $# -gt 0 ] || err "--admin-callsign needs a callsign"
      ADMIN_CALLSIGN=$1
      ;;
    --admin-callsign=*) ADMIN_CALLSIGN=${1#--admin-callsign=} ;;
    --quota-gb)
      shift
      [ $# -gt 0 ] || err "--quota-gb needs a number"
      QUOTA_GB=$1
      ;;
    --quota-gb=*) QUOTA_GB=${1#--quota-gb=} ;;
    --maps) MAPS=1 ;;
    --no-maps) MAPS=0 ;;
    --maps-dir)
      shift
      [ $# -gt 0 ] || err "--maps-dir needs a path"
      MAPS_DIR=$1
      ;;
    --maps-dir=*) MAPS_DIR=${1#--maps-dir=} ;;
    --force-setup) FORCE_SETUP=1; FORCE_SETUP_EXPLICIT=1 ;;
    --keep-setup) FORCE_SETUP=0; FORCE_SETUP_EXPLICIT=1 ;;
    --version)
      shift
      [ $# -gt 0 ] || err "--version needs a tag, for example v1.0.0"
      TAG=$1
      ;;
    --version=*) TAG=${1#--version=} ;;
    -h|--help) usage; exit 0 ;;
    *) err "unknown option: $1 (see --help)" ;;
  esac
  shift
done

[ "$(uname -s)" = Linux ] || err "the server edition installs on Linux only; build from source: https://github.com/$REPO#build-from-source"

case "$(uname -m)" in
  aarch64|arm64) ARCH=arm64 ;;
  x86_64|amd64) ARCH=x64 ;;
  *) err "unsupported architecture: $(uname -m); build from source: https://github.com/$REPO#build-from-source" ;;
esac

if [ "$SCOPE" = system ] && [ ! -d /run/systemd/system ]; then
  err "systemd not found; use --user, or run the server from your init system"
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$SCOPE" = system ] && [ "$(id -u)" -ne 0 ]; then
  err "the system service needs root: curl -fsSL https://xprs.dev/server/install.sh | sudo sh"
fi

if [ "$SCOPE" = system ]; then
  DATA_DIR=/var/lib/xprs-server
  CONFIG=/etc/xprs-server/config.yaml
  BIN=/opt/xprs-server/xprs-server
  [ -n "$MAPS_DIR" ] || MAPS_DIR=/srv/maps
else
  DATA_DIR=$HOME/.local/share/xprs-server
  CONFIG=${XDG_CONFIG_HOME:-$HOME/.config}/xprs-server/config.yaml
  BIN=${XDG_BIN_HOME:-$HOME/.local/bin}/xprs-server
  [ -n "$MAPS_DIR" ] || MAPS_DIR=$DATA_DIR/maps
fi

if [ "$UNINSTALL" -eq 1 ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$SCOPE" = system ]; then
      say "[dry run] would run $BIN uninstall-service"
    else
      say "[dry run] would run $BIN uninstall-service --user"
    fi
    exit 0
  fi
  local_bin=$BIN
  if [ ! -x "$BIN" ]; then
    BIN=$(command -v xprs-server 2>/dev/null || true)
  fi
  [ -n "$BIN" ] && [ -x "$BIN" ] || err "no installed xprs-server found"
  if [ "$SCOPE" = system ]; then
    "$BIN" uninstall-service
  else
    "$BIN" uninstall-service --user
  fi
  if [ -f "$local_bin" ]; then
    rm -f "$local_bin"
    if [ "$SCOPE" = system ]; then
      rmdir "$(dirname "$local_bin")" 2>/dev/null || true
    fi
  fi
  say "removed the service and the installed program. Your config file and data were kept."
  exit 0
fi

cat <<'BANNER'
   _  __ ____  ____  _____
  | |/ // __ \/ __ \/ ___/
  |   // /_/ / /_/ /\__ \
 /   |/ ____/ _, _/___/ /
/_/|_/_/   /_/ |_|/____/
BANNER
say ""
say "A headless XPRS station: Reticulum node, LAN bridge, public archiver and web chat."
if [ "$SCOPE" = system ]; then
  say "This installs a system service on port 80 and starts it at boot."
else
  say "This installs a user service on port 8080 and starts it at boot."
fi
say "On a first install you choose the station's own X3 callsign, then optional map sharing, archive quota and web chat administrator."
say ""

if [ -z "$TAG" ]; then
  if [ "$CHANNEL" = beta ]; then
    JSON=$(http_get "$API/repos/$REPO/releases?per_page=20") ||
      err "cannot reach $API"
  else
    JSON=$(http_get "$API/repos/$REPO/releases/latest") ||
      err "cannot reach $API"
  fi
  TAG=$(printf '%s\n' "$JSON" |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
    head -n 1)
  [ -n "$TAG" ] || err "no release found on the $CHANNEL channel"
fi

ASSET="xprs-server-linux-$ARCH"
BASE="https://github.com/$REPO/releases/download/$TAG"
RAW="https://raw.githubusercontent.com/$REPO/$TAG/tool"

case "$NSEC_FILE" in
  "") ;;
  /*) ;;
  *) NSEC_FILE=$(pwd)/$NSEC_FILE ;;
esac
case "$MAPS_DIR" in
  /*) ;;
  *) err "--maps-dir must be an absolute path" ;;
esac

if [ -n "$CALLSIGN_LENGTH" ]; then
  case "$CALLSIGN_LENGTH" in
    [2-5]) ;;
    *) err "--callsign-length must be 2, 3, 4 or 5" ;;
  esac
fi
if [ -n "$QUOTA_GB" ]; then
  case "$QUOTA_GB" in
    ''|*[!0-9]*) err "--quota-gb must be a whole number" ;;
  esac
fi

if [ "$DRY_RUN" -eq 1 ]; then
  NO_INPUT=1
fi

if [ "$NO_INPUT" -eq 0 ] && { [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; }; then
  say "No terminal: using noninteractive defaults."
  NO_INPUT=1
fi
if [ "$NO_INPUT" -eq 1 ] && [ "$FORCE_SETUP_EXPLICIT" -eq 0 ]; then
  FORCE_SETUP=0
fi

FRESH=0
[ -f "$DATA_DIR/.local/share/xprs/profiles.json" ] || FRESH=1

SETUP=0
[ "$FRESH" -eq 1 ] && SETUP=1
[ -n "$NSEC_FILE" ] && SETUP=1
[ -n "$NSEC_FILE" ] && FORCE_SETUP=1
[ -n "$CALLSIGN_LENGTH" ] && SETUP=1
[ -n "$ADMIN_NPUB" ] && SETUP=1
[ -n "$ADMIN_CALLSIGN" ] && SETUP=1
[ -n "$QUOTA_GB" ] && SETUP=1
[ "$FORCE_SETUP" -eq 1 ] && SETUP=1

if [ "$NO_INPUT" -eq 0 ] && [ "$FRESH" -eq 0 ] && [ "$SETUP" -eq 0 ]; then
  say "Existing station found: keeping identity, administrator, quota and maps."
  say "Run without --keep-setup to choose a new identity and settings."
fi

ask() {
  printf '%s' "$1" >/dev/tty
  IFS= read -r answer < /dev/tty || answer=
  printf '%s\n' "$answer"
}

quota_default() {
  base=$1
  while [ ! -e "$base" ]; do
    parent=$(dirname "$base")
    [ "$parent" = "$base" ] && break
    base=$parent
  done
  free_kb=$(df -Pk "$base" 2>/dev/null | awk 'NR==2 {print $4}')
  case "$free_kb" in
    ''|*[!0-9]*) free_kb=0 ;;
  esac
  if [ "$MAPS" = 1 ]; then
    reserve_kb=$((150 * 1024 * 1024))
    if [ "$free_kb" -le "$reserve_kb" ]; then
      free_kb=0
    else
      free_kb=$((free_kb - reserve_kb))
    fi
  fi
  printf '%s\n' $((free_kb * 60 / 100 / 1024 / 1024))
}

if [ "$DRY_RUN" -eq 1 ]; then
  say "[dry run] would download $BASE/$ASSET"
  say "[dry run] would check it against $BASE/$ASSET.sha256"
  if [ "$SCOPE" = system ]; then
    say "[dry run] would run install-service (system, port 80)"
  else
    say "[dry run] would install to ${XDG_BIN_HOME:-$HOME/.local/bin} and run install-service --user (port 8080)"
  fi
  [ "$SETUP" -eq 1 ] && say "[dry run] would seed identity, administrator and quota"
  [ "${MAPS:-0}" -eq 1 ] && say "[dry run] would install the existing map files from $RAW"
  exit 0
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/xprs-server.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

say "downloading $TAG for $ARCH"
download "$BASE/$ASSET" "$TMP/$ASSET" ||
  err "no $ASSET in release $TAG; try a newer release or build from source: https://github.com/$REPO#build-from-source"
download "$BASE/$ASSET.sha256" "$TMP/$ASSET.sha256" ||
  err "release $TAG has no $ASSET.sha256; refusing to install unverified"

if command -v sha256sum >/dev/null 2>&1; then
  ( cd "$TMP" && sha256sum -c "$ASSET.sha256" )
elif command -v shasum >/dev/null 2>&1; then
  ( cd "$TMP" && shasum -a 256 -c "$ASSET.sha256" )
else
  err "sha256sum or shasum is required to verify the download"
fi

chmod 755 "$TMP/$ASSET"

IDENTITY_READY=0
NEEDS_IDENTITY=0
[ "$FRESH" -eq 1 ] && NEEDS_IDENTITY=1
[ "$FORCE_SETUP" -eq 1 ] && NEEDS_IDENTITY=1
[ -n "$NSEC_FILE" ] && NEEDS_IDENTITY=1

if [ "$NEEDS_IDENTITY" -eq 1 ]; then
  say ""
  say "Choose the station identity"
  mkdir -p "$DATA_DIR"
  set -- first-run
  if [ -n "$CALLSIGN_LENGTH" ]; then
    set -- "$@" --callsign-length "$CALLSIGN_LENGTH"
  fi
  if [ -n "$NSEC_FILE" ]; then
    set -- "$@" --nsec-file "$NSEC_FILE"
  fi
  if [ "$FORCE_SETUP" -eq 1 ]; then
    set -- "$@" --force-setup
  fi
  if [ "$NO_INPUT" -eq 1 ]; then
    set -- "$@" --no-input
    HOME="$DATA_DIR" "$TMP/$ASSET" "$@"
  else
    HOME="$DATA_DIR" "$TMP/$ASSET" "$@" < /dev/tty
  fi
  IDENTITY_READY=1
fi

if [ "$SETUP" -eq 1 ] && [ "$NO_INPUT" -eq 0 ]; then
  if [ "$FRESH" -eq 1 ] || [ "$FORCE_SETUP" -eq 1 ]; then
    if [ -z "$MAPS" ]; then
      ans=$(ask "Host and share the existing map files? [y/N]: ")
      case "$ans" in
        y|Y|yes|YES) MAPS=1 ;;
        *) MAPS=0 ;;
      esac
    fi

    if [ "$MAPS" -eq 1 ]; then
      say "Maps: reserve 150 GB for the Protomaps planet and cuts."
    fi
    if [ -z "$QUOTA_GB" ]; then
      default_quota=$(quota_default "$DATA_DIR")
      ans=$(ask "Archive quota in GB (0 = off) [$default_quota]: ")
      [ -n "$ans" ] && QUOTA_GB=$ans
      [ -n "$QUOTA_GB" ] || QUOTA_GB=$default_quota
    fi

    if [ -z "$ADMIN_NPUB" ]; then
      ans=$(ask "Web chat administrator npub (blank: claim later): ")
      [ -n "$ans" ] && ADMIN_NPUB=$ans
    fi
  fi
fi

if [ -z "$MAPS" ]; then
  MAPS=0
fi
if [ -z "$QUOTA_GB" ] && [ "$SETUP" -eq 1 ] &&
   { [ "$FRESH" -eq 1 ] || [ "$FORCE_SETUP" -eq 1 ]; }; then
  QUOTA_GB=$(quota_default "$DATA_DIR")
fi
if [ -n "$QUOTA_GB" ]; then
  case "$QUOTA_GB" in
    ''|*[!0-9]*) err "--quota-gb must be a whole number" ;;
  esac
fi
if [ -n "$NSEC_FILE" ] && [ ! -r "$NSEC_FILE" ]; then
  err "cannot read --nsec-file $NSEC_FILE"
fi

if [ "$MAPS" -eq 1 ]; then
  for cmd in bash curl python3 flock md5sum nice ionice; do
    command -v "$cmd" >/dev/null 2>&1 ||
      err "maps need $cmd; install it or use --no-maps"
  done
  mkdir -p "$TMP/maps"
  say "fetching the existing map helper files"
  for f in maps_monthly.sh pmtiles_zoom_cut.py maps-monthly.service maps-monthly.timer; do
    fetch "$RAW/$f" "$TMP/maps/$f" || err "release $TAG has no tool/$f"
  done
fi

set -- install-service
if [ "$SCOPE" = user ]; then
  set -- "$@" --user
fi
if [ "$SETUP" -eq 1 ]; then
  set -- "$@" --setup
fi
if [ -n "$ADMIN_NPUB" ]; then
  set -- "$@" --admin-npub "$ADMIN_NPUB"
fi
if [ -n "$ADMIN_CALLSIGN" ]; then
  set -- "$@" --admin-callsign "$ADMIN_CALLSIGN"
fi
if [ -n "$QUOTA_GB" ]; then
  set -- "$@" --archive-quota-gb "$QUOTA_GB"
fi
if [ "$MAPS" -eq 1 ]; then
  set -- "$@" --maps --maps-source "$TMP/maps" --maps-dir "$MAPS_DIR"
fi
if [ "$NO_INPUT" -eq 1 ]; then
  set -- "$@" --no-input
fi

if [ "$SCOPE" = system ]; then
  say "installing the system service (port 80)"
  "$TMP/$ASSET" "$@"
else
  BIN_DIR=${XDG_BIN_HOME:-$HOME/.local/bin}
  BIN="$BIN_DIR/xprs-server"
  mkdir -p "$BIN_DIR"
  if command -v install >/dev/null 2>&1; then
    install -m 755 "$TMP/$ASSET" "$BIN"
  else
    cp "$TMP/$ASSET" "$BIN"
    chmod 755 "$BIN"
  fi
  say "installing the user service (port 8080)"
  "$BIN" "$@"
fi

PORT=80
[ "$SCOPE" = user ] && PORT=8080
if [ -x "$BIN" ] && [ -f "$CONFIG" ]; then
  resolved=$("$BIN" print-config --config "$CONFIG" 2>/dev/null |
    awk '$1 == "http_port" {print $2; exit}')
  case "$resolved" in
    ''|*[!0-9]*) ;;
    *) PORT=$resolved ;;
  esac
fi

if [ "$SCOPE" = system ]; then
  i=0
  while [ "$i" -lt 10 ] && ! systemctl is-active --quiet xprs-server; do
    sleep 1
    i=$((i + 1))
  done
else
  i=0
  while [ "$i" -lt 10 ] && ! systemctl --user is-active --quiet xprs-server; do
    sleep 1
    i=$((i + 1))
  done
fi

IP=$(ip route get 1.1.1.1 2>/dev/null |
  awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')
if [ -z "$IP" ]; then
  IP=$(hostname -I 2>/dev/null | awk '{print $1}')
fi
if [ -n "$IP" ]; then
  if [ "$PORT" = 80 ]; then
    URL="http://$IP"
  else
    URL="http://$IP:$PORT"
  fi
else
  URL="http://<this-machine-address>/"
fi

say ""
say "installed. Check it with:"
if [ "$SCOPE" = system ]; then
  say "  systemctl status xprs-server"
  say "  journalctl -u xprs-server -f"
else
  say "  systemctl --user status xprs-server"
  say "  journalctl --user -u xprs-server -f"
fi
say ""
say "Open $URL once the service is up."
say "Full guide, including router ports and a name under xprs.dev:"
say "  https://xprs.dev/server"
say ""
say "To remove it later:"
if [ "$SCOPE" = system ]; then
  say "  curl -fsSL https://xprs.dev/server/uninstall.sh | sudo sh"
else
  say "  curl -fsSL https://xprs.dev/server/uninstall.sh | sh -s -- --user"
fi
