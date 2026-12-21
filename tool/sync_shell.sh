#!/bin/sh
# The app from xprs.dev/in, served by this server at the root of a name of
# its own (portal_host: xprs.chat). Refreshes web/shell/ from the sibling
# site repository and rebuilds lib/web/portal_shell.dart, which the compiled
# program carries: nothing the server needs at run time lives beside it.
#
# The app is developed in ONE place (xprs-dev/xprs-dev.github.io, in/, and
# the portal it loads in xprs-dev/portal); never edit web/shell/ by hand.
#
# The only difference between the two copies is where the app's own files
# are: '/in/' on xprs.dev, '/' here. The looking page says so in one line
# (window.XPRS_IN_BASE) and everything else reads it from there.
set -e
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SITE="$HERE/../site"
[ -f "$SITE/in/shell.js" ] || { echo "the site is not checked out next to this repo as ../site" >&2; exit 1; }

OUT="$HERE/web/shell"
mkdir -p "$OUT/icons"

# The looking page, with the base rewritten. It is the site's 404.html, which
# the site also publishes as in/index.html.
BASE_LINE="<script>window.XPRS_IN_BASE='/in/';</script>"
grep -qF "$BASE_LINE" "$SITE/404.html" ||
  { echo "404.html no longer carries the base line: $BASE_LINE" >&2; exit 1; }
sed "s|$BASE_LINE|<script>window.XPRS_IN_BASE='/';</script>|" \
  "$SITE/404.html" > "$OUT/index.html"

# The app's own code and the files it reads. Not copied: portal.html and
# lib/*, which the binary already carries (web/chat_page.html, web/lib/) and
# portal_site.dart serves from there.
for f in shell.js sw.js xprs_packet.js rns.js logo-font.css gateways.json; do
  cp "$SITE/in/$f" "$OUT/$f"
done
cp "$SITE/favicon.svg" "$OUT/favicon.svg"
cp "$SITE"/in/icons/*.png "$OUT/icons/"

# The manifest names the app's own root, which is '/' here.
sed -e 's|"/in/"|"/"|g' -e 's|"/in/|"/|g' \
  "$SITE/in/manifest.webmanifest" > "$OUT/manifest.webmanifest"
grep -q '"/in/' "$OUT/manifest.webmanifest" &&
  { echo "the manifest still names /in/" >&2; exit 1; }

# dart may be off PATH (build queues, services): fall back to the Flutter SDK's.
DART="$(command -v dart || echo "$HOME/flutter/bin/dart")"
[ -x "$DART" ] || { echo "dart not found (put it on PATH)" >&2; exit 1; }
(cd "$HERE" && "$DART" run tool/embed_shell.dart)
