"""A Sideband-like LXMF user writing to an XPRS server (app/docs/lxmf.md 4).

    lxmf-ref tool/lxmf/chat_peer.py <rns config dir>

Waits for the server's lxmf.delivery announce (it must be stamped: Python
RNS 1.6.2 drops unstamped ones), sends it a message and prints:

    PEER_LX <LX name>         how XPRS will name this peer
    PEER_SAW <address hex>    the server's delivery address, from its announce
    PEER_DELIVERED            the server proved delivery
    PEER_GOT <words> stamp <value>  a visitor's message, stamped for us
    PEER_FAIL <why>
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
# Stamps enforced: a message without the stamp our announce asks for is dropped.
router = LXMF.LXMRouter(identity=ident, storagepath=os.path.join(cfg, "lx"),
                        enforce_stamps=True)
me = router.register_delivery_identity(ident, display_name="Sid", stamp_cost=8)
got = []
router.register_delivery_callback(lambda m: got.append(m))
found = {}


class Seen:
    aspect_filter = "lxmf.delivery"

    def received_announce(self, destination_hash, announced_identity, app_data):
        if destination_hash != me.hash and "d" not in found:
            found["d"] = destination_hash
            # What Sideband and NomadNet would show for the server.
            try:
                found["name"] = LXMF.display_name_from_app_data(app_data)
            except Exception:
                found["name"] = None


RNS.Transport.register_announce_handler(Seen())
say("PEER_LX", "LX" + me.hash[:4].hex().upper())
end = time.time() + 90
last = 0
while "d" not in found and time.time() < end:
    if time.time() - last > 10:
        router.announce(me.hash)
        last = time.time()
    time.sleep(0.25)
if "d" not in found:
    say("PEER_FAIL never heard the server's delivery announce")
    sys.exit(1)
say("PEER_SAW", found["d"].hex())
say("PEER_NAME", repr(found.get("name")))
router.announce(me.hash)
time.sleep(2)

out = RNS.Destination(RNS.Identity.recall(found["d"]), RNS.Destination.OUT,
                      RNS.Destination.SINGLE, "lxmf", "delivery")
msg = LXMF.LXMessage(out, me, "hello from sideband\nsecond line", "",
                     desired_method=LXMF.LXMessage.DIRECT)
router.handle_outbound(msg)
end = time.time() + 90
while msg.state not in (LXMF.LXMessage.DELIVERED, LXMF.LXMessage.FAILED) \
        and time.time() < end:
    time.sleep(0.25)
if msg.state != LXMF.LXMessage.DELIVERED:
    say("PEER_FAIL message state", msg.state)
    sys.exit(1)
say("PEER_DELIVERED")


def send(content, fields):
    m = LXMF.LXMessage(out, me, content, "", fields=fields,
                       desired_method=LXMF.LXMessage.DIRECT)
    router.handle_outbound(m)
    end = time.time() + 60
    while m.state not in (LXMF.LXMessage.DELIVERED, LXMF.LXMessage.FAILED) \
            and time.time() < end:
        time.sleep(0.25)
    return m.state == LXMF.LXMessage.DELIVERED


# A reply to the first message, and a reaction to it (LXMF.py field ids).
if send("a reply to that", {LXMF.FIELD_REPLY_TO: msg.hash}):
    say("PEER_REPLY_DELIVERED")
if send("", {LXMF.FIELD_REACTION: {0x00: msg.hash, 0x01: "\U0001F44D".encode()}}):
    say("PEER_REACTION_DELIVERED")

# Now a visitor of the server's page writes to us (chat_interop.sh sends it).
open(os.path.join(cfg, "ready"), "w").close()
end = time.time() + 120
while not got and time.time() < end:
    time.sleep(0.25)
if not got:
    say("PEER_FAIL nothing came from the server")
    sys.exit(1)
m = got[0]
say("PEER_GOT", repr(m.content_as_string()), "stamp", m.stamp_value)
sys.exit(0)
