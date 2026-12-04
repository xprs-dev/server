#!/bin/sh
set -eu

# Online uninstaller for an XPRS server installed with install.sh.
#
#   curl -fsSL https://xprs.dev/server/uninstall.sh | sudo sh
#   curl -fsSL https://xprs.dev/server/uninstall.sh | sh -s -- --user
#
# It delegates to install.sh --uninstall so there is one implementation of
# service removal. Config and station data are kept.

URL=${XPRS_INSTALL_URL:-https://xprs.dev/server/install.sh}

if [ "$(id -u)" -ne 0 ]; then
  case " $* " in
    *" --user "*) ;;
    *)
      echo "uninstall: the system service needs root: curl -fsSL https://xprs.dev/server/uninstall.sh | sudo sh" >&2
      exit 1
      ;;
  esac
fi

if command -v curl >/dev/null 2>&1; then
  fetch() { curl -fsSL "$URL" -o "$1"; }
elif command -v wget >/dev/null 2>&1; then
  fetch() { wget -qO "$1" "$URL"; }
else
  echo "uninstall: curl or wget is required" >&2
  exit 1
fi

TMP=$(mktemp "${TMPDIR:-/tmp}/xprs-uninstall.XXXXXX")
trap 'rm -f "$TMP"' EXIT HUP INT TERM
fetch "$TMP" || {
  echo "uninstall: cannot fetch $URL" >&2
  exit 1
}
sh "$TMP" --uninstall "$@"
