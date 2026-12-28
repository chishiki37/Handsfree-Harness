#!/bin/sh
# Open the app that was built last. The app has no Dock icon and keeps running
# when its window is closed, and `open` only brings a running copy forward: so
# an older build is quit first.
set -eu
cd "$(dirname "$0")/.."
APP="$PWD/app/build/HandsfreeHarness.app"
[ -d "$APP" ] || { echo "error: not built yet. Run make app first." >&2; exit 1; }
RUNNING='HandsfreeHarness\.app/Contents/MacOS/HandsfreeHarness'
if pgrep -qf "$RUNNING"; then
  echo "==> quitting the copy that is running"
  ID="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")"
  # As its own Quit does: it lets go of held keys and stops its engine.
  osascript -l JavaScript -e "ObjC.import('AppKit');
    const all = \$.NSRunningApplication.runningApplicationsWithBundleIdentifier('$ID');
    for (let i = 0; i < all.count; i++) { all.objectAtIndex(i).terminate }" >/dev/null 2>&1 || true
  n=0
  while pgrep -qf "$RUNNING" && [ "$n" -lt 40 ]; do sleep 0.25; n=$((n + 1)); done
  if pgrep -qf "$RUNNING"; then pkill -f "$RUNNING" || true; sleep 1; fi
fi
open "$APP"
