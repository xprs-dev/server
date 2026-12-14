"""An LXMF user who leaves a message for an XPRS server on a propagation node
(app/docs/lxmf.md 4). Upstream LXMF.

    lxmf-ref tool/lxmf/prop_sender.py <rns config dir>

Prints PEER_LX, then PEER_SAW once the server's delivery announce and the
node (lxtest-node) are heard; waits for <dir>/go (the server is down), sends
PROPAGATED and prints PEER_SENT once the node took it, or PEER_FAIL; announces again (PEER_BACK) once <dir>/back
appears.
"""
import os
import sys
import time

import RNS
import LXMF

cfg = sys.argv[1]
RNS.Reticulum(configdir=cfg, loglevel=int(os.environ.get("PEER_LOGLEVEL", RNS.LOG_WARNING)))


def say(*a):
    print(*a, flush=True)


ident = RNS.Identity()
router = LXMF.LXMRouter(identity=ident, storagepath=os.path.join(cfg, "lx"))
me = router.register_delivery_identity(ident, display_name="Leaver")
heard = {}


class Delivery:
    aspect_filter = "lxmf.delivery"

    def received_announce(self, destination_hash, announced_identity, app_data):
        if destination_hash != me.hash:
            heard.setdefault("server", destination_hash)


class Node:
    aspect_filter = "lxmf.propagation"

    def received_announce(self, destination_hash, announced_identity, app_data):
        if LXMF.pn_name_from_app_data(app_data) == "lxtest-node":
            heard["node"] = destination_hash


RNS.Transport.register_announce_handler(Delivery())
RNS.Transport.register_announce_handler(Node())
say("PEER_LX", "LX" + me.hash[:4].hex().upper())
end = time.time() + 150
last = 0
while not ("server" in heard and "node" in heard) and time.time() < end:
    if time.time() - last > 10:
        router.announce(me.hash)
        last = time.time()
    time.sleep(0.25)
if "server" not in heard or "node" not in heard:
    say("PEER_FAIL heard", sorted(heard))
    sys.exit(1)
say("PEER_SAW", heard["server"].hex())
go = os.path.join(cfg, "go")
end = time.time() + 120
while not os.path.exists(go) and time.time() < end:
    time.sleep(0.25)
router.set_outbound_propagation_node(heard["node"])
out = RNS.Destination(RNS.Identity.recall(heard["server"]), RNS.Destination.OUT,
                      RNS.Destination.SINGLE, "lxmf", "delivery")
m = LXMF.LXMessage(out, me, "left on the node for you", "",
                   desired_method=LXMF.LXMessage.PROPAGATED)
router.handle_outbound(m)
end = time.time() + 120
while m.state not in (LXMF.LXMessage.SENT, LXMF.LXMessage.DELIVERED, LXMF.LXMessage.FAILED) \
        and time.time() < end:
    time.sleep(0.25)
if m.state not in (LXMF.LXMessage.SENT, LXMF.LXMessage.DELIVERED):
    say("PEER_FAIL state", m.state)
    sys.exit(1)
say("PEER_SENT")
# Later the user is online again and announces (chat_fetch waits for <dir>/back).
back = os.path.join(cfg, "back")
end = time.time() + 300
while not os.path.exists(back) and time.time() < end:
    time.sleep(0.25)
router.announce(me.hash)
say("PEER_BACK")
time.sleep(20)
sys.exit(0)
