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
# Options:
#
#     --user            install a user service on port 8080, no root
#     --beta            install the newest release, including pre-releases
#     --version TAG     install a specific release, for example v0.4.0
#     --dry-run         show what would happen, change nothing
#     --uninstall       remove the service, keeping config and data
#     -h, --help        show this help
set -eu

REPO=${XPRS_REPO:-xprs-dev/server}
API=${XPRS_API:-https://api.github.com}
SCOPE=system
CHANNEL=stable
TAG=
DRY_RUN=0
UNINSTALL=0

usage() {
  cat <<'EOF'
Install the XPRS server on Linux.

Usage:
  install.sh [--user] [--beta] [--version TAG] [--dry-run] [--uninstall]

  --user            install a user service on port 8080, no root
  --beta            install the newest release, including pre-releases
  --version TAG     install a specific release, for example v0.4.0
  --dry-run         show what would happen, change nothing
  --uninstall       remove the service, keeping config and data
  -h, --help        show this help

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
elif command -v wget >/dev/null 2>&1; then
  http_get() {
    wget -qO- "$1"
  }
  download() {
    wget -O "$2" "$1"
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
    --version)
      shift
      [ $# -gt 0 ] || err "--version needs a tag, for example v0.4.0"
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

if [ "$UNINSTALL" -eq 1 ]; then
  if [ "$SCOPE" = system ]; then
    BIN=/opt/xprs-server/xprs-server
  else
    BIN=${XDG_BIN_HOME:-$HOME/.local/bin}/xprs-server
  fi
  if [ ! -x "$BIN" ]; then
    BIN=$(command -v xprs-server 2>/dev/null || true)
  fi
  [ -n "$BIN" ] && [ -x "$BIN" ] || err "no installed xprs-server found"
  if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$SCOPE" = system ]; then
      say "[dry run] would run $BIN uninstall-service"
    else
      say "[dry run] would run $BIN uninstall-service --user"
    fi
    exit 0
  fi
  if [ "$SCOPE" = system ]; then
    "$BIN" uninstall-service
  else
    "$BIN" uninstall-service --user
  fi
  say "removed. Your config file and data were kept."
  exit 0
fi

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

say "XPRS server installer"
say "  channel: $CHANNEL"
say "  release: $TAG"
say "  asset:   $ASSET"
say "  scope:   $SCOPE"

if [ "$DRY_RUN" -eq 1 ]; then
  say "[dry run] would download $BASE/$ASSET"
  say "[dry run] would check it against $BASE/$ASSET.sha256"
  if [ "$SCOPE" = system ]; then
    say "[dry run] would run install-service (system, port 80)"
  else
    say "[dry run] would install to ${XDG_BIN_HOME:-$HOME/.local/bin} and run install-service --user (port 8080)"
  fi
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

if [ "$SCOPE" = system ]; then
  say "installing the system service (port 80)"
  "$TMP/$ASSET" install-service
  say ""
  say "installed. Check it with:"
  say "  systemctl status xprs-server"
  say "  journalctl -u xprs-server -f"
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
  "$BIN" install-service --user
  say ""
  say "installed. Check it with:"
  say "  systemctl --user status xprs-server"
  say "  journalctl --user -u xprs-server -f"
fi

say ""
say "Open http://<this-machine-address>/ once the service is up."
say "Full guide, including router ports and a name under xprs.dev:"
say "  https://xprs.dev/server"
