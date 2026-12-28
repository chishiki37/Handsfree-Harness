#!/bin/sh
# Installs Cua Driver (https://github.com/trycua/cua, MIT), which Handsfree
# Harness can switch to when its own clicks do not reach an app, and opens
# the two permissions it needs. Safe to run again.
#
#   scripts/setup-cua.sh             install if missing, then permissions
#   scripts/setup-cua.sh --update    install the newest release over it
#
# Runs the project's own installer. It is told not to connect itself to other
# agents (Claude Code, Codex, Cursor), and its usage statistics are turned off.
# Remove it with: /bin/bash -c "$(curl -fsSL https://cua.ai/driver/uninstall.sh)"
set -eu
export CUA_DRIVER_RS_TELEMETRY_ENABLED=0 CUA_TELEMETRY_ENABLED=0
export CUA_DRIVER_NO_CONNECT=1 CUA_DRIVER_NO_TEST=1 CUA_DRIVER_NO_MODIFY_PATH=1

[ "$(uname -s)" = Darwin ] || { echo "error: this is for macOS" >&2; exit 1; }

find_cua() {
  for p in "$(command -v cua-driver || true)" "$HOME/.local/bin/cua-driver" \
    /Applications/CuaDriver.app/Contents/MacOS/cua-driver \
    "$HOME/Applications/CuaDriver.app/Contents/MacOS/cua-driver"; do
    if [ -n "$p" ] && [ -x "$p" ]; then echo "$p"; return 0; fi
  done
  return 1
}

# The first release that can read Microsoft Teams' buttons.
WANTED=0.84.1
version() { "$1" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1; }
older() { [ "$1" != "$WANTED" ] && [ "$(printf '%s\n%s\n' "$1" "$WANTED" | sort -V | head -1)" = "$1" ]; }

UPDATE="${1:-}"
if CUA="$(find_cua)" && older "$(version "$CUA")"; then
  echo "    Cua $(version "$CUA") is too old for Microsoft Teams: updating"
  UPDATE=--update
fi
if [ "$UPDATE" = --update ] || ! CUA="$(find_cua)"; then
  echo "==> Installing Cua Driver"
  SCRIPT="$(curl -fsSL https://cua.ai/driver/install.sh)" || { echo "error: could not download the installer" >&2; exit 1; }
  /bin/bash -c "$SCRIPT"
  CUA="$(find_cua)" || { echo "error: the installer ran, but cua-driver is not there" >&2; exit 1; }
fi
echo "    $("$CUA" --version) at $CUA"
older "$(version "$CUA")" && echo "    note: Teams needs Cua $WANTED or later. Run this again in a few days: make cua"
"$CUA" telemetry disable >/dev/null 2>&1 || true

echo "==> Permissions for Cua: turn on CuaDriver in the windows that open"
"$CUA" permissions grant || echo "    not finished. Run it again any time: $CUA permissions grant"
