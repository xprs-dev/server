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
# This script only fetches the program: the release for this machine from
# GitHub, checked against its sha256. Then the program itself takes over
# (`xprs-server setup`): it asks the questions, installs the service and
# shows how the station is doing. Running it again shows the station and
# keeps everything unless you choose to change something.
#
# Script options:
#
#     --user             a service for your own user on port 8080, no root
#     --beta             the newest release, pre-releases included
#     --version TAG      a specific release, for example v1.1.0
#     --uninstall        remove the service (keeps the config and data)
#     -h, --help         this help, and the program's setup options
#
# Every other option goes to `xprs-server setup`, for example:
#
#     --no-input         ask nothing (an existing station is kept)
#     --owner NPUB       the owner (repeatable, up to 4)
#     --quota-gb N       archive quota in GB; 0 turns it off
#     --maps | --no-maps host the world maps or not
#     --nsec-file FILE   use this station key
#     --dry-run          show what would happen, change nothing
set -eu

REPO=${XPRS_REPO:-xprs-dev/server}
API=${XPRS_API:-https://api.github.com}
SCOPE=system
CHANNEL=stable
TAG=
UNINSTALL=0
DRY_RUN=0
HELP=0
# The local program to run instead of a download (tests).
LOCAL_BIN=${XPRS_INSTALL_BIN:-}

say() { printf '%s\n' "$*"; }
err() { printf 'xprs-server install: %s\n' "$*" >&2; exit 1; }

if command -v curl >/dev/null 2>&1; then
  http_get() { curl -fsSL --retry 3 "$1"; }
  download() { curl -fsSL --retry 3 -o "$2" "$1"; }
elif command -v wget >/dev/null 2>&1; then
  http_get() { wget -qO- "$1"; }
  download() { wget -qO "$2" "$1"; }
else
  err "curl or wget is required"
fi

# Our options are taken out; the rest is kept, in order, for setup.
n=$#
while [ "$n" -gt 0 ]; do
  a=$1
  shift
  n=$((n - 1))
  case "$a" in
    --user) SCOPE=user; set -- "$@" --user ;;
    --beta) CHANNEL=beta ;;
    --uninstall) UNINSTALL=1 ;;
    --version)
      [ "$n" -gt 0 ] || err "--version needs a tag, for example v1.1.0"
      TAG=$1
      shift
      n=$((n - 1))
      ;;
    --version=*) TAG=${a#--version=} ;;
    --dry-run) DRY_RUN=1; set -- "$@" "$a" ;;
    -h|--help) HELP=1 ;;
    *) set -- "$@" "$a" ;;
  esac
done

[ "$(uname -s)" = Linux ] ||
  err "this installer is for Linux; build from source: https://github.com/$REPO#build-from-source"
case "$(uname -m)" in
  aarch64|arm64) ARCH=arm64 ;;
  x86_64|amd64) ARCH=x64 ;;
  *) err "no release for $(uname -m); build from source: https://github.com/$REPO#build-from-source" ;;
esac

if [ "$HELP" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ "$SCOPE" = system ] &&
   [ "$(id -u)" -ne 0 ]; then
  err "the system service needs root: curl -fsSL https://xprs.dev/server/install.sh | sudo sh   (or: | sh -s -- --user)"
fi

if [ "$UNINSTALL" -eq 1 ]; then
  if [ "$SCOPE" = system ]; then
    BIN=/opt/xprs-server/xprs-server
  else
    BIN=${XDG_BIN_HOME:-$HOME/.local/bin}/xprs-server
  fi
  [ -x "$BIN" ] || BIN=$(command -v xprs-server 2>/dev/null || true)
  [ -n "$BIN" ] && [ -x "$BIN" ] || err "no installed xprs-server found"
  if [ "$SCOPE" = system ]; then
    "$BIN" uninstall-service --system
    rm -f /opt/xprs-server/xprs-server /opt/xprs-server/xprs-server.prev
    rmdir /opt/xprs-server 2>/dev/null || true
  else
    "$BIN" uninstall-service --user
    rm -f "$BIN"
  fi
  say "Removed the service and the program. The config and data were kept."
  exit 0
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/xprs-server.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
PROG=$TMP/xprs-server

if [ -n "$LOCAL_BIN" ]; then
  cp "$LOCAL_BIN" "$PROG"
else
  if [ -z "$TAG" ]; then
    if [ "$CHANNEL" = beta ]; then
      JSON=$(http_get "$API/repos/$REPO/releases?per_page=20") || err "cannot reach $API"
    else
      JSON=$(http_get "$API/repos/$REPO/releases/latest") || err "cannot reach $API"
    fi
    TAG=$(printf '%s\n' "$JSON" |
      sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
      head -n 1)
    [ -n "$TAG" ] || err "no release found on the $CHANNEL channel"
  fi
  ASSET=xprs-server-linux-$ARCH
  BASE=https://github.com/$REPO/releases/download/$TAG
  say "Fetching XPRS server $TAG for $ARCH ..."
  download "$BASE/$ASSET" "$PROG" ||
    err "release $TAG has no $ASSET; try a newer release or build from source"
  download "$BASE/$ASSET.sha256" "$TMP/sum" ||
    err "release $TAG has no $ASSET.sha256; refusing to install unverified"
  want=$(awk '{print $1; exit}' "$TMP/sum")
  if command -v sha256sum >/dev/null 2>&1; then
    got=$(sha256sum "$PROG" | awk '{print $1}')
  elif command -v shasum >/dev/null 2>&1; then
    got=$(shasum -a 256 "$PROG" | awk '{print $1}')
  else
    err "sha256sum or shasum is required to check the download"
  fi
  [ "$got" = "$want" ] || err "the download does not match its sha256; nothing was installed"
  say "Checked: sha256 matches."
fi
chmod 755 "$PROG"

# A release before 1.1.0 has no `setup`: it installs the way it always did
# (its own first-run questions). Goes once 1.1.0 is the oldest one offered.
if ! "$PROG" --help 2>/dev/null | grep -q '^  setup '; then
  say "Release $TAG has the older setup; installing it the way it installs."
  if [ "$SCOPE" = user ]; then
    BIN_DIR=${XDG_BIN_HOME:-$HOME/.local/bin}
    mkdir -p "$BIN_DIR"
    cp "$PROG" "$BIN_DIR/xprs-server.new" && mv "$BIN_DIR/xprs-server.new" "$BIN_DIR/xprs-server"
    PROG=$BIN_DIR/xprs-server
    set -- install-service --user --setup
  else
    set -- install-service --setup
  fi
  if (exec </dev/tty) 2>/dev/null; then
    "$PROG" "$@" < /dev/tty
  else
    "$PROG" "$@" --no-input
  fi
  exit $?
fi

if [ "$HELP" -eq 1 ]; then
  sed -n '2,35p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//' || true
  say ""
  "$PROG" --help
  exit 0
fi

# Questions go to the terminal even when this script came through a pipe.
if (exec </dev/tty) 2>/dev/null; then
  "$PROG" setup "$@" < /dev/tty
else
  "$PROG" setup "$@"
fi
