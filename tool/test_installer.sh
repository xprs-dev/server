#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TEST_DIR=/tmp/opencode/xprs-installer-test
MARKER=$TEST_DIR/owned-by-test
DATA=$HOME/.local/share/xprs-server
CONF=$HOME/.config/xprs-server
BIN=$HOME/.local/bin/xprs-server
UNIT=$HOME/.config/systemd/user/xprs-server.service
NPUB=npub1py6rgw9ldpd97a8xmua456nj2ehnfxfdxg3xfq8d555pzfkuuvmserx254
MODEL=v0.0.0-test
NO_INPUT=0
MODE=run

usage() {
  cat <<'USAGE'
Run the XPRS installer end to end with a locally built binary.

Usage:
  tool/test_installer.sh [--no-input] [--cleanup]

  --no-input   do not prompt; use installer defaults
  --cleanup    stop and remove the test install and its files
  -h, --help   show this help

Default: interactive install as a user service on port 8080, then a
noninteractive re-run that checks identity preservation and admin/quota
overrides. The service is left running for inspection.
Maps are disabled during the test so the map timer cannot start a download.
USAGE
}

say() {
  printf '%s\n' "$*"
}

err() {
  printf 'test_installer: %s\n' "$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --no-input) NO_INPUT=1 ;;
    --cleanup) MODE=cleanup ;;
    -h|--help) usage; exit 0 ;;
    *) err "unknown option: $1 (see --help)" ;;
  esac
  shift
done

cleanup() {
  say "removing the test install"
  if [ -x "$BIN" ]; then
    "$BIN" uninstall-service --user || true
  fi
  systemctl --user disable --now xprs-server.service \
    xprs-server-update.timer maps-monthly.timer >/dev/null 2>&1 || true
  systemctl --user daemon-reload || true
  rm -f "$HOME/.config/systemd/user/xprs-server.service" \
    "$HOME/.config/systemd/user/xprs-server-update.service" \
    "$HOME/.config/systemd/user/xprs-server-update.timer" \
    "$HOME/.config/systemd/user/maps-monthly.service" \
    "$HOME/.config/systemd/user/maps-monthly.timer"
  rm -rf "$DATA" "$CONF" "$BIN" "$TEST_DIR"
  systemctl --user reset-failed xprs-server.service >/dev/null 2>&1 || true
  systemctl --user daemon-reload || true
  say "removed. port 8080 is free again."
}

if [ "$MODE" = cleanup ]; then
  [ -f "$MARKER" ] ||
    err "no test-install marker at $MARKER; refusing to delete files"
  cleanup
  exit 0
fi

for cmd in dart curl systemctl; do
  command -v "$cmd" >/dev/null 2>&1 || err "$cmd is required"
done
if ! command -v sha256sum >/dev/null 2>&1 &&
   ! command -v shasum >/dev/null 2>&1; then
  err "sha256sum or shasum is required"
fi

if [ -e "$BIN" ] || [ -e "$CONF" ] || [ -e "$DATA" ] || [ -e "$UNIT" ]; then
  err "an xprs-server user install already exists; use --cleanup only for a test install"
fi
if systemctl --user list-unit-files 'xprs-server*' 'maps-monthly*' \
    --no-legend 2>/dev/null | grep -q .; then
  err "xprs-server units already exist; remove them first"
fi
if [ -f "$MARKER" ]; then
  err "a previous test install is still recorded; run --cleanup first"
fi
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/release"

if command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null |
    awk '{print $4}' | grep -Eq '[:.]8080$'; then
  err "port 8080 is already in use"
fi

say "building the server"
cd "$ROOT"
dart compile exe bin/xprs_server.dart \
  -o "$TEST_DIR/release/xprs-server-linux-x64" >/dev/null
( cd "$TEST_DIR/release" &&
  { command -v sha256sum >/dev/null 2>&1 &&
    sha256sum xprs-server-linux-x64 > xprs-server-linux-x64.sha256 ||
    shasum -a 256 xprs-server-linux-x64 > xprs-server-linux-x64.sha256; } )

# The real script, with the program it would download given directly.
cp docs/install.sh "$TEST_DIR/install-local.sh"
chmod +x "$TEST_DIR/install-local.sh"
export XPRS_INSTALL_BIN="$TEST_DIR/release/xprs-server-linux-x64"
: > "$MARKER"

wait_active() {
  i=0
  while [ "$i" -lt 20 ]; do
    systemctl --user is-active --quiet xprs-server && return 0
    sleep 1
    i=$((i + 1))
  done
  return 1
}

settings_file=$DATA/.local/share/xprs/server_settings.json
profile_file=$DATA/.local/share/xprs/profiles.json

callsign() {
  grep -o '"callsign"[[:space:]]*:[[:space:]]*"[^"]*"' "$profile_file" |
    head -n 1 | cut -d '"' -f 4
}

say ""
say "=== first install ==="
if [ "$NO_INPUT" -eq 1 ]; then
  sh "$TEST_DIR/install-local.sh" --user --version "$MODEL" \
    --no-input --no-maps
else
  sh "$TEST_DIR/install-local.sh" --user --version "$MODEL" --no-maps
fi

wait_active || err "service did not become active after first install"
first_call=$(callsign)
[ -n "$first_call" ] || err "no station callsign after first install"
case "$first_call" in
  X3*) ;;
  *) err "station callsign is not X3: $first_call" ;;
esac

api=$(curl -fsS --max-time 5 http://127.0.0.1:8080/api/services)
api_call=$(printf '%s\n' "$api" |
  sed -n 's/.*"station":"\([^"]*\)".*/\1/p')
[ "$api_call" = "$first_call" ] ||
  err "API station $api_call does not match $first_call"

say ""
say "=== re-run: keep identity, set owner and quota ==="
sh "$TEST_DIR/install-local.sh" --user --version "$MODEL" \
  --no-input --no-maps --owner "$NPUB" --quota-gb 4

wait_active || err "service did not become active after re-run"
second_call=$(callsign)
[ "$second_call" = "$first_call" ] ||
  err "identity changed on re-run: $first_call -> $second_call"
grep -Eq '"archive.quotaGb"[[:space:]]*:[[:space:]]*4([^0-9]|$)' \
  "$settings_file" || err "quota was not set to 4"
grep -q 'X1PY6R' "$settings_file" ||
  err "web chat administrator X1PY6R was not written"
grep -q 'X1PY6R' "$DATA/.local/share/xprs/station/admin.json" ||
  err "owner X1PY6R was not written to station/admin.json"

say ""
say "TEST PASSED"
say "  station:       $first_call"
say "  owner:         X1PY6R"
say "  quota:         4 GB"
say "  web:           http://127.0.0.1:8080/api/services"
say "  service:       systemctl --user status xprs-server"
say ""
say "Inspect it now, then remove it with:"
say "  tool/test_installer.sh --cleanup"
