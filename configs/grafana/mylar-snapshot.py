#!/usr/bin/env python3
"""Copy Mylar's download history into a small SQLite file that Grafana reads.

Runs as a sidecar in the Grafana pod. Every INTERVAL_SECONDS it reads the
`snatched` table from mylar.db (read-only, over NFS) in a single short read
transaction, converts Mylar's naive local timestamps into UTC epochs, and
atomically replaces SNAPSHOT_DB. Grafana never touches the live mylar.db, so it
cannot hold locks that block Mylar's writes.

Tables written to the snapshot:
  grabs(ts, day_start, day, status, provider, comic, issue, comic_id, issue_id, size)
      ts         UTC epoch seconds of the event
      day_start  UTC epoch seconds of local midnight for that event's day
      day        local calendar day, YYYY-MM-DD
      status     'Snatched' (grabbed from a provider) or 'Post-Processed' (in library)
  snapshot_meta(taken_at, today, source_rows, skipped_rows)
"""

import datetime
import os
import signal
import sqlite3
import sys
import time
import zoneinfo

SRC = os.environ.get("MYLAR_DB", "/mylar/mylar/mylar.db")
DST = os.environ.get("SNAPSHOT_DB", "/snapshot/mylar-stats.db")
HEARTBEAT = os.environ.get("HEARTBEAT_FILE", "/snapshot/.heartbeat")
TZ_NAME = os.environ.get("MYLAR_TZ", "America/Los_Angeles")
INTERVAL = os.environ.get("INTERVAL_SECONDS", "600")

SOURCE_QUERY = """
    SELECT DateAdded, Status, Provider, ComicName, Issue_Number, ComicID, IssueID, Size
    FROM snatched
"""


def log(message):
    now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    print(f"{now} {message}", flush=True)


def load_settings():
    """Validate configuration once at startup; exit on anything unusable."""
    try:
        tz = zoneinfo.ZoneInfo(TZ_NAME)
    except (zoneinfo.ZoneInfoNotFoundError, ValueError) as err:
        log(f"FATAL: invalid MYLAR_TZ {TZ_NAME!r}: {err}")
        sys.exit(1)

    try:
        interval = int(INTERVAL)
    except ValueError:
        log(f"FATAL: INTERVAL_SECONDS must be an integer, got {INTERVAL!r}")
        sys.exit(1)
    if interval < 60:
        log(f"FATAL: INTERVAL_SECONDS must be at least 60, got {interval}")
        sys.exit(1)

    dst_dir = os.path.dirname(DST)
    if not os.path.isdir(dst_dir):
        log(f"FATAL: snapshot directory {dst_dir} does not exist")
        sys.exit(1)

    return tz, interval


def read_source():
    """Return all snatched rows, or None if mylar.db could not be read."""
    if not os.path.exists(SRC):
        log(f"ERROR: source database {SRC} not found")
        return None

    try:
        conn = sqlite3.connect(f"file:{SRC}?mode=ro", uri=True, timeout=30)
    except sqlite3.Error as err:
        log(f"ERROR: could not open {SRC}: {err}")
        return None

    try:
        return conn.execute(SOURCE_QUERY).fetchall()
    except sqlite3.Error as err:
        log(f"ERROR: could not read snatched table: {err}")
        return None
    finally:
        conn.close()


def convert(rows, tz):
    """Turn raw snatched rows into grabs records with UTC epochs."""
    records = []
    skipped = 0
    for date_added, status, provider, comic, issue, comic_id, issue_id, size in rows:
        try:
            local = datetime.datetime.fromisoformat(date_added)
        except (TypeError, ValueError):
            skipped += 1
            continue
        if local.tzinfo is None:
            local = local.replace(tzinfo=tz)
        else:
            local = local.astimezone(tz)
        midnight = local.replace(hour=0, minute=0, second=0, microsecond=0)
        records.append((
            int(local.timestamp()),
            int(midnight.timestamp()),
            local.date().isoformat(),
            status,
            provider,
            comic,
            issue,
            comic_id,
            issue_id,
            size,
        ))
    return records, skipped


def write_snapshot(records, source_rows, skipped, tz):
    """Build the snapshot in a temp file, then atomically swap it in."""
    tmp = DST + ".tmp"
    try:
        if os.path.exists(tmp):
            os.remove(tmp)
    except OSError as err:
        log(f"ERROR: could not remove stale {tmp}: {err}")
        return False

    try:
        conn = sqlite3.connect(tmp)
    except sqlite3.Error as err:
        log(f"ERROR: could not create {tmp}: {err}")
        return False

    try:
        conn.executescript("""
            CREATE TABLE grabs (
                ts        INTEGER NOT NULL,
                day_start INTEGER NOT NULL,
                day       TEXT    NOT NULL,
                status    TEXT,
                provider  TEXT,
                comic     TEXT,
                issue     TEXT,
                comic_id  TEXT,
                issue_id  TEXT,
                size      INTEGER
            );
            CREATE INDEX grabs_status_ts ON grabs (status, ts);
            CREATE INDEX grabs_status_day ON grabs (status, day);
            CREATE TABLE snapshot_meta (
                taken_at     INTEGER NOT NULL,
                today        TEXT    NOT NULL,
                source_rows  INTEGER NOT NULL,
                skipped_rows INTEGER NOT NULL
            );
        """)
        conn.executemany("INSERT INTO grabs VALUES (?,?,?,?,?,?,?,?,?,?)", records)
        conn.execute(
            "INSERT INTO snapshot_meta VALUES (?,?,?,?)",
            (
                int(time.time()),
                datetime.datetime.now(tz).date().isoformat(),
                source_rows,
                skipped,
            ),
        )
        conn.commit()
    except sqlite3.Error as err:
        log(f"ERROR: could not write snapshot: {err}")
        conn.close()
        return False
    conn.close()

    try:
        os.replace(tmp, DST)
    except OSError as err:
        log(f"ERROR: could not move {tmp} to {DST}: {err}")
        return False
    return True


def touch_heartbeat():
    """Liveness signal: updated every loop, whether or not the snapshot worked."""
    try:
        with open(HEARTBEAT, "w") as handle:
            handle.write(str(int(time.time())))
    except OSError as err:
        log(f"ERROR: could not write heartbeat {HEARTBEAT}: {err}")


def handle_sigterm(signum, frame):
    # As PID 1 in the container, Python ignores SIGTERM unless a handler is set
    log("received SIGTERM, exiting")
    sys.exit(0)


def main():
    signal.signal(signal.SIGTERM, handle_sigterm)
    tz, interval = load_settings()
    log(f"starting: {SRC} -> {DST} every {interval}s (tz {TZ_NAME})")
    while True:
        rows = read_source()
        if rows is not None:
            records, skipped = convert(rows, tz)
            if write_snapshot(records, len(rows), skipped, tz):
                log(f"snapshot written: {len(records)} rows ({skipped} skipped)")
        touch_heartbeat()
        time.sleep(interval)


if __name__ == "__main__":
    main()
