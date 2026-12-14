#!/bin/bash
# An LXMF user (upstream LXMF, tool/lxmf/chat_peer.py) writes to a test XPRS
# server over a local rnsd; the server must translate it into a t:message
# from LX… (app/docs/lxmf.md 4); then a visitor of the server's page writes
# back to it, stamped as the user's announce asks. Isolated: own HOME, own ports, no LAN, no
# UPnP, no public hubs, no names keeper, no auto-update.
#   tool/lxmf/chat_interop.sh [rnsd port]
set -u
PORT=${1:-5571}
# The server's own ports, free ones (another program may hold the usual).
free() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
HTTP=$(free); HTTPS=$(free); RNSP=$(free)
HERE=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d /tmp/lxchat.XXXXXX)
mkdir -p "$T/hub" "$T/peer" "$T/home/.local/share/xprs"
cat > "$T/hub/config" <<EOF
[reticulum]
  enable_transport = True
  share_instance = No
[logging]
  loglevel = 3
[interfaces]
  [[TCPServer]]
    type = TCPServerInterface
    enabled = True
    listen_ip = 127.0.0.1
    listen_port = $PORT
EOF
sed -e 's/enable_transport = True/enable_transport = False/' \
    -e '/TCPServer/,$d' "$T/hub/config" > "$T/peer/config"
cat >> "$T/peer/config" <<EOF
  [[Hub]]
    type = TCPClientInterface
    enabled = True
    target_host = 127.0.0.1
    target_port = $PORT
EOF
echo "nickname: lxtest" > "$T/config.yaml"
# The opt-in this test is about: our LXMF delivery announce stamped.
echo '{"rns.stampServices":["lxmf"],"flutter.rns.stampServices":["lxmf"]}' \
  > "$T/home/.local/share/xprs/server_settings.json"

~/build-scratch/lxmf-ref/venv/bin/rnsd --config "$T/hub" >"$T/rnsd.log" 2>&1 &
RNSD=$!
sleep 3
( cd "$HERE" && HOME="$T/home" exec "$HOME/flutter/bin/dart" run bin/xprs_server.dart --config "$T/config.yaml" \
    --http-port $HTTP --https-port $HTTPS --rns-port $RNSP --no-upnp --no-lan \
    --hub 127.0.0.1:$PORT --names-keeper "" --auto-update off \
    --log-file "$T/server.log" ) >"$T/server.out" 2>&1 &
SRV=$!
# Wait for the server to come up (its log says the node started).
for _ in $(seq 1 120); do
  grep -q "stamping announces of lxmf" "$T/server.log" 2>/dev/null && break
  sleep 1
done
~/bin/lxmf-ref "$HERE/tool/lxmf/chat_peer.py" "$T/peer" > "$T/peer.out" 2>&1 &
PEER=$!
for _ in $(seq 1 240); do
  [ -e "$T/peer/ready" ] && break
  kill -0 $PEER 2>/dev/null || break
  sleep 1
done
LX=$(sed -n 's/^PEER_LX //p' "$T/peer.out")
if [ -e "$T/peer/ready" ]; then
  ( cd "$HERE" && "$HOME/flutter/bin/dart" run tool/lxmf/visitor_send.dart \
      http://127.0.0.1:$HTTP "$LX" "hello from the page" ) | tee "$T/visitor.out"
fi
wait $PEER
cat "$T/peer.out"
sleep 3
kill "$SRV" "$RNSD" 2>/dev/null
sleep 1
echo "--- server log, lines naming $LX"
grep -F "$LX" "$T/server.log" | head -20
echo "--- server log, LXMF lines"
grep -E "LXMF|stamping" "$T/server.log" | grep -v "RNS/lxmf: stored" | tail -15
if grep -q PEER_DELIVERED "$T/peer.out" && grep -q "LXMF: from $LX .*), translated$" "$T/server.log" \
   && grep -q "LXMF: from $LX .*translated, a reply" "$T/server.log" \
   && grep -q "LXMF: from $LX .*translated, a reaction" "$T/server.log" \
   && grep -qE "PEER_GOT 'X1[0-9A-Z]+: hello from the page' stamp [0-9]" "$T/peer.out"; then
  echo RESULT PASS; rc=0
else
  echo "RESULT FAIL (logs in $T)"; rc=1
fi
[ $rc = 0 ] && rm -rf "$T"
exit $rc
