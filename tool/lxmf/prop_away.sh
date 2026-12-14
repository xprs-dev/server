#!/bin/bash
# An LXMF user is heard, then goes away; a visitor of a test XPRS server's
# page writes to them; the server leaves the message with an upstream
# propagation node (lxmd); the user comes back, fetches it from that node
# (app/docs/lxmf.md 4). Isolated like chat_interop.sh.
#   tool/lxmf/prop_away.sh [rnsd port]
set -u
PORT=${1:-5572}
HERE=$(cd "$(dirname "$0")/../.." && pwd)
VENV=~/build-scratch/lxmf-ref/venv/bin
free() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
HTTP=$(free); HTTPS=$(free); RNSP=$(free)
T=$(mktemp -d /tmp/lxaway.XXXXXX)
mkdir -p "$T/hub" "$T/peer" "$T/node" "$T/nodecfg" "$T/home/.local/share/xprs"
cat > "$T/hub/config" <<EOF
[reticulum]
  enable_transport = True
  share_instance = No
[logging]
  loglevel = ${RNSD_LOGLEVEL:-3}
[interfaces]
  [[TCPServer]]
    type = TCPServerInterface
    enabled = True
    listen_ip = 127.0.0.1
    listen_port = $PORT
EOF
for d in peer node; do
  sed -e 's/enable_transport = True/enable_transport = False/' \
      -e '/TCPServer/,$d' "$T/hub/config" > "$T/$d/config"
  cat >> "$T/$d/config" <<EOF
  [[Hub]]
    type = TCPClientInterface
    enabled = True
    target_host = 127.0.0.1
    target_port = $PORT
EOF
done
cat > "$T/nodecfg/config" <<EOF
[propagation]
enable_node = yes
node_name = lxtest-node
announce_at_start = yes
announce_interval = 1
[lxmf]
display_name = lxtest-node
[logging]
loglevel = ${LXMD_LOGLEVEL:-4}
EOF
echo "nickname: lxtest" > "$T/config.yaml"
echo '{"rns.stampServices":["lxmf"],"flutter.rns.stampServices":["lxmf"]}' \
  > "$T/home/.local/share/xprs/server_settings.json"

$VENV/rnsd --config "$T/hub" >"$T/rnsd.log" 2>&1 &
RNSD=$!
sleep 3
$VENV/lxmd --config "$T/nodecfg" --rnsconfig "$T/node" -p >"$T/lxmd.log" 2>&1 &
LXMD=$!
( cd "$HERE" && HOME="$T/home" exec "$HOME/flutter/bin/dart" run bin/xprs_server.dart --config "$T/config.yaml" \
    --http-port $HTTP --https-port $HTTPS --rns-port $RNSP --no-upnp --no-lan \
    --hub 127.0.0.1:$PORT --names-keeper "" --auto-update off \
    --log-file "$T/server.log" ) >"$T/server.out" 2>&1 &
SRV=$!
for _ in $(seq 1 120); do
  grep -q "stamping announces of lxmf" "$T/server.log" 2>/dev/null && break
  sleep 1
done
~/bin/lxmf-ref "$HERE/tool/lxmf/away_peer.py" "$T/peer" hello | tee "$T/hello.out"
LX=$(sed -n 's/^PEER_LX //p' "$T/hello.out")
if grep -q PEER_NODE "$T/hello.out"; then
  # The user is gone now. The server must have heard the node (lxmd
  # re-announces every minute).
  for _ in $(seq 1 150); do
    grep -q "propagation node lxtest-node heard" "$T/server.log" && break
    sleep 1
  done
  ( cd "$HERE" && "$HOME/flutter/bin/dart" run tool/lxmf/visitor_send.dart \
      http://127.0.0.1:$HTTP "$LX" "while you were away" ) | tee "$T/visitor.out"
  for _ in $(seq 1 120); do
    grep -qE "lxmf: (left|could not leave) a message for" "$T/server.log" && break
    sleep 1
  done
  ~/bin/lxmf-ref "$HERE/tool/lxmf/away_peer.py" "$T/peer" fetch | tee "$T/fetch.out"
fi
kill "$SRV" "$LXMD" "$RNSD" 2>/dev/null
sleep 1
echo "--- server log, LXMF lines"
grep -E "LXMF|lxmf: (left|could not)|propagation" "$T/server.log" | grep -v "stored message" | tail -12
if grep -qE "PEER_GOT 'X1[0-9A-Z]+: while you were away'" "$T/fetch.out" 2>/dev/null; then
  echo RESULT PASS; rc=0
else
  echo "RESULT FAIL (logs in $T)"; rc=1
fi
[ $rc = 0 ] && rm -rf "$T"
exit $rc
