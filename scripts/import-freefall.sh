#!/bin/sh
# Copies Freefall's config file and what it learned to Handsfree, once.
# Only copies: Freefall's own files are never changed, and nothing Handsfree
# already has is replaced. Speech models are reused when you download one in
# Settings > Models (src/handsfree/audio/local_speech.py). API keys stay in
# Freefall's Keychain entries: add them again in Settings > Models.
set -eu
OLD_CONFIG="$HOME/.config/freefall/config.toml"
NEW_CONFIG="$HOME/.config/handsfree/config.toml"
if [ -f "$OLD_CONFIG" ] && [ ! -e "$NEW_CONFIG" ]; then
  mkdir -p "$HOME/.config/handsfree"
  # The wake word is the app's name: "freefall" becomes "handsfree".
  sed -e '/^[[:space:]]*live_wake_word/s/[Ff]reefall/handsfree/' "$OLD_CONFIG" > "$NEW_CONFIG"
  chmod 600 "$NEW_CONFIG"
  echo "    copied Freefall's config to $NEW_CONFIG"
fi
OLD_DATA="$HOME/.freefall/learned"
NEW_DATA="$HOME/.handsfree/learned"
if [ -d "$OLD_DATA" ] && [ ! -e "$NEW_DATA" ]; then
  mkdir -p "$NEW_DATA"
  chmod 700 "$HOME/.handsfree" "$NEW_DATA"
  # Not the training screenshots (screens/): they can be large and private.
  for f in notebook.json menus.json tuned.json; do
    if [ -f "$OLD_DATA/$f" ]; then cp -p "$OLD_DATA/$f" "$NEW_DATA/$f"; fi
  done
  echo "    copied what Freefall learned about your apps to $NEW_DATA"
fi
