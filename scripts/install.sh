#!/bin/sh
# From a fresh clone to a working Handsfree.app in one command.
#
#   scripts/install.sh            Python brain in .venv + Handsfree.app (release build)
#   scripts/install.sh --debug    faster debug build of the app
#   scripts/install.sh --brain    only the Python brain (no Swift build)
#   scripts/install.sh --open     open Handsfree.app when done
#   HANDSFREE_SIGNING=adhoc scripts/install.sh
#                                 ad-hoc signature (make app-adhoc)
#
# The app is signed with a stable identity by default, so macOS keeps its
# permissions when you rebuild (public #831; see app/scripts/bundle.sh for
# which identity, and the build output for how to undo it).
#
# Needs macOS 14+, the Command Line Tools (Swift 6) and Python 3.11+ (or uv,
# which fetches Python for you). Installs pinned dependencies only, into
# .venv inside this folder. Writes one small file that tells the app where
# its brain lives: ~/Library/Application Support/HandsfreeHarness/brain.json.
# Nothing is installed system-wide and no key is asked for here.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_BUILD=1
OPEN=0
for arg in "$@"; do
  case "$arg" in
    --debug) HANDSFREE_CONFIG=debug; export HANDSFREE_CONFIG ;;
    --brain) APP_BUILD=0 ;;
    --open) OPEN=1 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg (see --help)"; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$1"; }
fail() { printf '\nerror: %s\n' "$1" >&2; exit 1; }
START=$(date +%s)

[ "$(uname -s)" = Darwin ] || fail "Handsfree runs on macOS only."
MACOS_MAJOR=$(sw_vers -productVersion | cut -d. -f1)
[ "$MACOS_MAJOR" -ge 14 ] || fail "Handsfree needs macOS 14 or newer (this Mac has $(sw_vers -productVersion))."

# ---------------------------------------------------------------- Python brain
step "Python brain (.venv)"
VENV="$ROOT/.venv"
UV="$(command -v uv || true)"
pick_python() {
  for name in python3.13 python3.12 python3.11 python3; do
    p="$(command -v "$name" || true)"
    [ -n "$p" ] || continue
    if "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
      echo "$p"; return 0
    fi
  done
  return 1
}
# A copy of this folder from another Mac, or one that was moved: what was built
# there names the old place.
if [ -f "$VENV/bin/activate" ] && ! grep -qF "$VENV" "$VENV/bin/activate"; then
  echo "    this folder was somewhere else before: building everything again"
  rm -rf "$VENV" "$ROOT/app/.build" "$ROOT/app/build"
fi
for made in "$ROOT/app/.build/release.yaml" "$ROOT/app/.build/debug.yaml"; do
  if [ -f "$made" ] && ! grep -qF "$ROOT" "$made"; then rm -rf "$ROOT/app/.build"; fi
done
if [ ! -x "$VENV/bin/python" ] || ! "$VENV/bin/python" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
  rm -rf "$VENV"
  if [ -n "$UV" ]; then
    # On-device speech has no wheels for 3.14 yet: prefer 3.12 or 3.13 if one is here.
    "$UV" venv --quiet --no-python-downloads --python ">=3.12,<3.14" "$VENV" 2>/dev/null \
      || "$UV" venv --quiet --python ">=3.11" "$VENV"
  else
    PY="$(pick_python)" || fail "Python 3.11 or newer is missing. Install uv (https://docs.astral.sh/uv/) or Python from python.org or Homebrew (brew install python)."
    "$PY" -m venv "$VENV"
  fi
fi
echo "    $("$VENV/bin/python" --version) at $VENV"
# On-device speech (the local-stt extra, pinned in pyproject.toml) is installed
# here when this Python has its wheels (3.12 or 3.13). Nothing installs Python
# packages later: Settings > Voice only downloads the model files.
TARGET="$ROOT"
if "$VENV/bin/python" -c 'import sys; sys.exit(0 if (3, 12) <= sys.version_info[:2] < (3, 14) else 1)' 2>/dev/null; then
  TARGET="$ROOT[local-stt]"
fi
if [ -n "$UV" ]; then
  "$UV" pip install --quiet --python "$VENV/bin/python" -e "$TARGET"
else
  "$VENV/bin/python" -m pip install --quiet --disable-pip-version-check -e "$TARGET"
fi
"$VENV/bin/python" -m handsfree.cli --version >/dev/null || fail "the brain did not import; see the pip output above"
echo "    brain installed (pinned dependencies)"

# Tell the app where its brain is. Paths only, never keys.
SUPPORT="$HOME/Library/Application Support/HandsfreeHarness"
mkdir -p "$SUPPORT"
"$VENV/bin/python" -c 'import json, sys; json.dump({"python": sys.argv[1], "root": sys.argv[2]}, open(sys.argv[3], "w"), indent=2)' \
  "$VENV/bin/python" "$ROOT" "$SUPPORT/brain.json"
echo "    recorded in $SUPPORT/brain.json"

# Data packed on another Mac (make pack), when there is none here yet.
if [ -f "$ROOT/move/handsfree-harness-data.tar.gz" ] && [ ! -e "$HOME/.handsfree-harness/AGENTS.md" ]; then
  "$VENV/bin/python" -m handsfree.cli harness unpack || echo "    the packed data was not used; see above"
fi

# Handsfree on this Mac: bring over its settings and what it learned, once.
"$ROOT/scripts/import-handsfree.sh"

# ---------------------------------------------------------------- Swift app
if [ "$APP_BUILD" = 1 ]; then
  step "HandsfreeHarness.app (Swift)"
  command -v swift >/dev/null 2>&1 || fail "Swift is missing. Install the Command Line Tools: xcode-select --install"
  SWIFT_VERSION=$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9]*\)\..*/\1/p' | head -1)
  [ "${SWIFT_VERSION:-0}" -ge 6 ] || fail "Swift 6 or newer is needed (found: $(swift --version 2>&1 | head -1)). Update the Command Line Tools."
  # A source build keeps its permissions across rebuilds unless told otherwise.
  HANDSFREE_SIGNING="${HANDSFREE_SIGNING:-stable}" "$ROOT/app/scripts/bundle.sh"
fi

# ---------------------------------------------------------------- done
END=$(date +%s)
step "Ready in $((END - START)) s"
if [ "$APP_BUILD" = 1 ]; then
  echo "    open app/build/HandsfreeHarness.app     the app starts its brain by itself"
fi
echo "    make doctor                     check permissions and keys, with fixes in plain words"
echo "    make brain                      run the brain by hand (for the CLI or another client)"
if [ "$OPEN" = 1 ] && [ "$APP_BUILD" = 1 ]; then
  open "$ROOT/app/build/HandsfreeHarness.app"
fi
