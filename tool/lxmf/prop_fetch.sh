#!/bin/bash
# An LXMF user leaves a message for a test XPRS server on an upstream
# propagation node (lxmd) while the server is down; started again, the server
# hears the node and fetches it, and holds it until the sender, back online,
# announces its key (app/docs/lxmf.md 4). Isolated like
# chat_interop.sh.
#   tool/lxmf/prop_fetch.sh [rnsd port]
set -u
PORT=${1:-5573}
HERE=$(cd "$(dirname "$0")/../.." && pwd)
VENV=~/build-scratch/lxmf-ref/venv/bin
free() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
HTTP=$(free); HTTPS=$(free); RNSP=$(free)
T=$(mktemp -d /tmp/lxfetch.XXXXXX)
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

server() {
  ( cd "$HERE" && HOME="$T/home" exec "$HOME/flutter/bin/dart" run bin/xprs_server.dart --config "$T/config.yaml" \
      --http-port $HTTP --https-port $HTTPS --rns-port $RNSP --no-upnp --no-lan \
      --hub 127.0.0.1:$PORT --names-keeper "" --auto-update off \
      --log-file "$T/server$1.log" ) >"$T/server$1.out" 2>&1 &
  SRV=$!
  for _ in $(seq 1 120); do
    grep -q "stamping announces of lxmf" "$T/server$1.log" 2>/dev/null && break
    sleep 1
  done
}

$VENV/rnsd --config "$T/hub" >"$T/rnsd.log" 2>&1 &
RNSD=$!
sleep 3
$VENV/lxmd --config "$T/nodecfg" --rnsconfig "$T/node" -p >"$T/lxmd.log" 2>&1 &
LXMD=$!
server 1
~/bin/lxmf-ref "$HERE/tool/lxmf/prop_sender.py" "$T/peer" > "$T/peer.out" 2>&1 &
PEER=$!
for _ in $(seq 1 180); do
  grep -q PEER_SAW "$T/peer.out" && break
  kill -0 $PEER 2>/dev/null || break
  sleep 1
done
kill $SRV 2>/dev/null; wait $SRV 2>/dev/null
touch "$T/peer/go"
for _ in $(seq 1 150); do
  grep -qE "PEER_SENT|PEER_FAIL" "$T/peer.out" && break
  sleep 1
done
LX=$(sed -n 's/^PEER_LX //p' "$T/peer.out")
if grep -q PEER_SENT "$T/peer.out"; then
  server 2
  # The sender is offline: its message is fetched and held until its key is
  # heard; then it comes back and announces.
  # (When a transport node still knows its key, the path request answers
  # and nothing is held.)
  for _ in $(seq 1 150); do
    grep -qE "held until its key is heard|LXMF: from $LX" "$T/server2.log" && break
    sleep 1
  done
  touch "$T/peer/back"
  for _ in $(seq 1 90); do
    grep -q "LXMF: from $LX" "$T/server2.log" && break
    sleep 1
  done
  kill $SRV 2>/dev/null
fi
wait $PEER
cat "$T/peer.out"
kill "$LXMD" "$RNSD" 2>/dev/null
sleep 1
echo "--- server log (second start), LXMF lines"
grep -E "LXMF|lxmf-node" "$T/server2.log" 2>/dev/null | tail -10
if grep -q "LXMF: fetched 1 message(s) from node lxtest-node" "$T/server2.log" 2>/dev/null \
   && grep -q "LXMF: from $LX .*translated" "$T/server2.log"; then
  echo RESULT PASS; rc=0
else
  echo "RESULT FAIL (logs in $T)"; rc=1
fi
[ $rc = 0 ] && rm -rf "$T"
exit $rc
