"""An LXMF user who is away, and later fetches from a propagation node
(app/docs/lxmf.md 4). Upstream LXMF.

    lxmf-ref tool/lxmf/away_peer.py <rns config dir> hello|fetch

hello:  announce, wait until the server's delivery announce and a propagation
        node's announce are heard, print PEER_LX and PEER_NODE, then leave.
fetch:  come back with the same identity, fetch from that node, print
        PEER_GOT <words> or PEER_FAIL.
"""
import os
import sys
import time

import RNS
import LXMF

cfg, phase = sys.argv[1], sys.argv[2]
RNS.Reticulum(configdir=cfg, loglevel=int(os.environ.get("PEER_LOGLEVEL", RNS.LOG_WARNING)))


def say(*a):
    print(*a, flush=True)


idp = os.path.join(cfg, "me.id")
if os.path.exists(idp):
    ident = RNS.Identity.from_file(idp)
else:
    ident = RNS.Identity()
    ident.to_file(idp)
router = LXMF.LXMRouter(identity=ident, storagepath=os.path.join(cfg, "lx"))
me = router.register_delivery_identity(ident, display_name="Away")
got = []
router.register_delivery_callback(lambda m: got.append(m))
heard = {}


class Seen:
    aspect_filter = None

    def received_announce(self, destination_hash, announced_identity, app_data):
        pass


class Delivery(Seen):
    aspect_filter = "lxmf.delivery"

    def received_announce(self, destination_hash, announced_identity, app_data):
        if destination_hash != me.hash:
            heard.setdefault("server", destination_hash)


class Node(Seen):
    aspect_filter = "lxmf.propagation"

    def received_announce(self, destination_hash, announced_identity, app_data):
        # The upstream node (lxmd), not the XPRS server's own one.
        if LXMF.pn_name_from_app_data(app_data) == "lxtest-node":
            heard["node"] = destination_hash


RNS.Transport.register_announce_handler(Delivery())
RNS.Transport.register_announce_handler(Node())

if phase == "hello":
    say("PEER_LX", "LX" + me.hash[:4].hex().upper())
    end = time.time() + 120
    last = 0
    while not ("server" in heard and "node" in heard) and time.time() < end:
        if time.time() - last > 10:
            router.announce(me.hash)
            last = time.time()
        time.sleep(0.25)
    if "node" not in heard or "server" not in heard:
        say("PEER_FAIL heard", sorted(heard))
        sys.exit(1)
    router.announce(me.hash)
    time.sleep(3)
    # Say hello first, so the server surely knows us (and our key).
    out = RNS.Destination(RNS.Identity.recall(heard["server"]), RNS.Destination.OUT,
                          RNS.Destination.SINGLE, "lxmf", "delivery")
    hi = LXMF.LXMessage(out, me, "hello, back later", "",
                        desired_method=LXMF.LXMessage.DIRECT)
    router.handle_outbound(hi)
    end = time.time() + 90
    while hi.state not in (LXMF.LXMessage.DELIVERED, LXMF.LXMessage.FAILED) \
            and time.time() < end:
        time.sleep(0.25)
    if hi.state != LXMF.LXMessage.DELIVERED:
        say("PEER_FAIL hello not delivered", hi.state)
        sys.exit(1)
    say("PEER_NODE", heard["node"].hex())
    with open(os.path.join(cfg, "node"), "w") as f:
        f.write(heard["node"].hex())
    sys.exit(0)

node = bytes.fromhex(open(os.path.join(cfg, "node")).read().strip())
if not RNS.Transport.has_path(node):
    RNS.Transport.request_path(node)
end = time.time() + 30
while not RNS.Transport.has_path(node) and time.time() < end:
    time.sleep(0.25)
router.set_outbound_propagation_node(node)
end = time.time() + 120
while not got and time.time() < end:
    router.request_messages_from_propagation_node(ident)
    t = time.time() + 15
    while not got and time.time() < t:
        time.sleep(0.25)
if not got:
    say("PEER_FAIL nothing fetched, state", router.propagation_transfer_state)
    sys.exit(1)
say("PEER_GOT", repr(got[0].content_as_string()))
sys.exit(0)
