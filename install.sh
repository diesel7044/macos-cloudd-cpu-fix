#!/bin/sh
# Installs the per-user LaunchAgent that keeps the missing index on
# CloudKit's RecordCache table. Run it as every user who is signed in to iCloud.
# No sudo needed.
set -eu

LABEL=local.cloudd-recordcache-index
HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/$LABEL.plist"
DST="$HOME/Library/LaunchAgents/$LABEL.plist"

if [ "$(id -u)" -eq 0 ]; then
  echo "Run this as a normal user, not root: the cache is per user." >&2
  exit 1
fi

plutil -lint "$SRC" >/dev/null
mkdir -p "$HOME/Library/LaunchAgents"
cp "$SRC" "$DST"
chmod 644 "$DST"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$DST"
launchctl kickstart "gui/$(id -u)/$LABEL"
sleep 2

echo "Installed $DST"
"$HERE/check.sh" || true
