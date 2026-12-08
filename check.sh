#!/bin/sh
# Read-only diagnostics: cloudd CPU, the RecordCache table, its foreign key,
# whether the index exists, and the LaunchAgent state.

LABEL=local.cloudd-recordcache-index
DB="$HOME/Library/Caches/CloudKit/cloudd_db/db"
RO="file:$DB?mode=ro"

echo "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), user $(whoami)"

PID=$(pgrep -u "$(id -u)" -x cloudd | head -1)
if [ -n "$PID" ]; then
  echo "cloudd pid $PID, CPU $(ps -o %cpu= -p "$PID" | tr -d ' ')%"
else
  echo "cloudd is not running for this user"
fi

if [ ! -f "$DB" ]; then
  echo "No cloudd cache database ($DB). Nothing to fix for this user."
  exit 0
fi

T=$(/usr/bin/sqlite3 -readonly "$RO" "select dbTableName from TOC where logicalTableName='RecordCache' limit 1" 2>/dev/null)
case "$T" in
  ''|*[!0-9]*) echo "RecordCache table not found (schema changed?). The agent does nothing in this case."; exit 0 ;;
esac

ROWS=$(/usr/bin/sqlite3 -readonly "$RO" "select count(*) from '$T'")
FK=$(/usr/bin/sqlite3 -readonly "$RO" "select sql from sqlite_master where name='$T'" | grep -oE "FOREIGN KEY\([a-zA-Z]+\) REFERENCES '[0-9]+'")
IDX=$(/usr/bin/sqlite3 -readonly "$RO" "select count(*) from sqlite_master where type='index' and name='$T.index_containerID_recordID'")

echo "RecordCache = table '$T', $ROWS rows, ${FK:-no foreign key found}"
if [ "$IDX" = 1 ]; then
  echo "Index on (containerID, recordID): present"
else
  echo "Index on (containerID, recordID): MISSING"
fi

if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  echo "LaunchAgent: loaded ($(launchctl print "gui/$(id -u)/$LABEL" | grep -E 'runs =|last exit code' | tr -s ' \t' ' ' | tr '\n' ';'))"
else
  echo "LaunchAgent: not installed"
fi
