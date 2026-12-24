#!/bin/sh
# Copies the original Handsfree's settings and what it learned to Handsfree
# Harness, once. Only copies: the original's files are never changed, and
# nothing the harness already has is replaced. API keys stay in the original's
# Keychain entries: add them again in Settings > Providers. Speech models are
# shared by both apps, so they are not downloaded twice.
set -eu
OLD_CONFIG="$HOME/.config/handsfree/config.toml"
NEW_CONFIG="$HOME/.config/handsfree-harness/config.toml"
if [ -f "$OLD_CONFIG" ] && [ ! -e "$NEW_CONFIG" ]; then
  mkdir -p "$HOME/.config/handsfree-harness"
  cp "$OLD_CONFIG" "$NEW_CONFIG"
  chmod 600 "$NEW_CONFIG"
  echo "    copied Handsfree's config to $NEW_CONFIG"
fi

OLD="$HOME/.handsfree"
NEW="$HOME/.handsfree-harness"
mkdir -p "$NEW"
chmod 700 "$NEW"
if [ -d "$OLD/learned" ] && [ ! -e "$NEW/learned" ]; then
  mkdir -p "$NEW/learned"
  chmod 700 "$NEW/learned"
  # Not the training screenshots (screens/): they can be large and private.
  # notebook.json becomes lessons the first time the harness starts.
  for f in notebook.json menus.json tuned.json; do
    if [ -f "$OLD/learned/$f" ]; then cp -p "$OLD/learned/$f" "$NEW/learned/$f"; fi
  done
  echo "    copied what Handsfree learned about your apps to $NEW/learned"
fi
for f in app-notes.json memory.json; do
  if [ -f "$OLD/$f" ] && [ ! -e "$NEW/$f" ]; then
    cp -p "$OLD/$f" "$NEW/$f"
    chmod 600 "$NEW/$f"
    echo "    copied $f"
  fi
done

# The app's own settings (models, servers, shortcuts, look). Not the engine
# address, which belongs to the original, and not Drive mode: that is a
# permission you give each app yourself.
if command -v defaults >/dev/null 2>&1 \
  && defaults read ai.handsfree.app >/dev/null 2>&1 \
  && ! defaults read ai.handsfree.harness >/dev/null 2>&1; then
  if defaults export ai.handsfree.app - | defaults import ai.handsfree.harness -; then
    defaults delete ai.handsfree.harness brainURL >/dev/null 2>&1 || true
    defaults delete ai.handsfree.harness driveConsent >/dev/null 2>&1 || true
    echo "    copied Handsfree's app settings"
  fi
fi
