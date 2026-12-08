# cloudd at 100% CPU on macOS: a missing SQLite index in the CloudKit cache

**English** | [Русский](README.ru.md)

`cloudd`, the CloudKit daemon behind iCloud Drive, Messages in iCloud, Photos and other services, can sit at about 100% CPU for hours while the network stays idle. iCloud Drive sync between Macs then slows from seconds to about an hour.

This repository explains the cause and contains a small per-user LaunchAgent that fixes it. It needs no root, installs no binaries, and uses only the built-in `/usr/bin/sqlite3`.

## Symptoms

- `cloudd` runs at about 100% CPU (Activity Monitor or `top`) for hours, while network traffic is close to zero.
- A file saved to iCloud Drive takes tens of minutes, or longer, to appear on your other Mac.
- `sample <cloudd pid>` shows a busy thread like this:

  ```
  sqlite3_step
    sqlite3VdbeExec
      sqlite3BtreeNext
        moveToChild → getAndInitPage → readDbPage → unixRead → pread
  ```

  Other threads wait in `_CKSQLDBSerializerLock` (the queues `PCSSQLCache`, `CKSQLiteDatabaseManager activityQueue` and `com.apple.cloudkit.global.*`).

Check yourself in one command: `./check.sh`. It is read-only.

## Root cause

`cloudd` keeps a per-user SQLite cache at `~/Library/Caches/CloudKit/cloudd_db/db`. Its tables have numeric names, and the `TOC` table maps them to logical names. The table whose logical name is `RecordCache` is declared like this:

```sql
CREATE TABLE '27' (containerID INTEGER, ..., recordData BLOB, recordID STRING, ...,
                   FOREIGN KEY(containerID) REFERENCES '24'(containerIDKey));
CREATE INDEX '27.index_recordID'       ON '27' (recordID);
CREATE INDEX '27.index_expirationDate' ON '27' (expirationDate);
```

The table has a foreign key on `containerID`, but **no index on that column**. When a row in the parent (container) table is deleted or replaced, SQLite has to find the child rows that reference it. Without an index, it does that by **scanning the whole RecordCache table**. The SQLite documentation describes this in [Foreign Key Support, §3 "Required and Suggested Database Indexes"](https://www.sqlite.org/foreignkeys.html#fk_indexes): the child key columns should be indexed, otherwise every such parent update is a full table scan.

RecordCache stores record payloads inline (`recordData BLOB`), so it easily grows to tens of MB. `cloudd` rewrites container rows all the time, which means a full read of that table over and over. That is the `sqlite3BtreeNext → pread` loop in the stack above, and while it runs it holds the database lock that every other CloudKit operation is waiting for.

On top of that, **`cloudd` drops and recreates the RecordCache table at every start after boot**, and the table number changes each time (for example `27`, `9`, `12` or `105` on different accounts). So a one-time `CREATE INDEX` helps only until the next reboot.

### Measured effect (one affected account)

| | Before | After adding the index |
|---|---|---|
| `cloudd` CPU | ~99% for hours | 0–24% within 20 seconds |
| iCloud Drive file, Mac → Mac | ~1 hour | 65 seconds |
| RecordCache | 14,000 rows, 57 MB | same data, now indexed |

The effect grows with the size of iCloud Drive: the more records the cache holds, the more each full scan costs. Accounts with only a few records see no difference, and installing the agent there costs nothing.

## The fix

`local.cloudd-recordcache-index.plist` is a per-user LaunchAgent. It runs at login and then every 120 seconds, and does the following:

1. Looks up the current RecordCache table number in `TOC`.
2. If the index `<table>.index_containerID_recordID` already exists, exits. That costs two tiny read-only queries.
3. Otherwise runs:

   ```sql
   CREATE INDEX IF NOT EXISTS '<table>.index_containerID_recordID' ON '<table>' (containerID, recordID);
   ```

If the database or the table isn't found (for example because Apple changed the schema), it does nothing. The whole logic is a `/bin/sh -c` one-liner inside the plist, so you can read exactly what it does. It runs at background priority (`Nice 10`, `LowPriorityIO`).

### Install

Run it as **every user who is signed in to iCloud** on the Mac. No sudo.

```sh
git clone https://github.com/diesel7044/macos-cloudd-cpu-fix.git
cd macos-cloudd-cpu-fix
./install.sh
```

### Verify

```sh
./check.sh
```

Example output:

```
macOS 26.7.3 (25G342), user alice
cloudd pid 643, CPU 4.0%
RecordCache = table '27', 14827 rows, FOREIGN KEY(containerID) REFERENCES '24'
Index on (containerID, recordID): present
LaunchAgent: loaded ( runs = 3; last exit code = 0;)
```

### One-off, without the agent

The following command creates the index once. It is lost at the next reboot.

```sh
db="$HOME/Library/Caches/CloudKit/cloudd_db/db"
t=$(sqlite3 -readonly "file:$db?mode=ro" "select dbTableName from TOC where logicalTableName='RecordCache'")
sqlite3 -cmd ".timeout 15000" "$db" "CREATE INDEX IF NOT EXISTS '$t.index_containerID_recordID' ON '$t' (containerID, recordID);"
```

### Uninstall

```sh
./uninstall.sh
```

The index stays until `cloudd` recreates the table at the next reboot.

## Is it safe?

- It only touches a **cache** (`~/Library/Caches/...`) that `cloudd` rebuilds from the server anyway.
- Adding an index is additive. It changes no data, and SQLite maintains it automatically. `cloudd` doesn't care about an extra index, and it drops the whole table at its next start.
- It doesn't stop, restart or slow down `cloudd`, and it doesn't touch your iCloud data.
- The write uses SQLite's normal locking, with a 15-second busy timeout.

It is still a **workaround for a bug in Apple's code**. The real fix is for Apple to declare the index in the schema. If you are affected, please file a report at [feedbackassistant.apple.com](https://feedbackassistant.apple.com) and mention the missing index on the `RecordCache.containerID` foreign key.

## Tested on

- macOS 26.7.3 Tahoe (25G342), cloudd 2360.120.4
- macOS 27.0.1

## License

MIT
