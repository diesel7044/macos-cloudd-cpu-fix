#!/bin/sh
# Removes the LaunchAgent. The index it created stays until cloudd recreates
# the table (at the next reboot). It is harmless either way.
set -eu

LABEL=local.cloudd-recordcache-index
DST="$HOME/Library/LaunchAgents/$LABEL.plist"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$DST"
echo "Removed $LABEL for $(whoami)."
