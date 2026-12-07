#!/usr/bin/env python3
"""The sessions another orchestrator can see in OpenCode's database, opened read-only.

list --db <file> --within-min <minutes> [--exclude <session-id>...]
     one tab-separated row per session updated inside the window, newest first:
     id, time_updated (epoch milliseconds), directory, title.

Reads the 2.x `session_v2` table whenever it exists and the legacy `session` table only when it does not, so a
database holding both does not list one session twice. Deliberate: a missing database, a database with neither
table, or one that cannot be read prints nothing and exits 0. Cold start prints the rows as a status line, so a
store it cannot open must neither fail the session nor turn into a false claim that nobody else is live. Titles
are data from another session: they are printed, never interpreted.
"""
import argparse
import sqlite3
import sys
import time

# The columns cold start needs. A table without one of them is treated like an unreadable store.
NEEDED = ("id", "time_updated", "directory", "title")


def table_columns(database, table):
    return {row[1] for row in database.execute(f"pragma table_info({table})")}


def session_table(database):
    """The current table first, the legacy one only when the current one is absent."""
    for table in ("session_v2", "session"):
        if set(NEEDED) <= table_columns(database, table):
            return table
    return None


def sessions(path, since_ms, exclude):
    """Rows (id, time_updated, directory, title) updated at or after since_ms, newest first."""
    try:
        database = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=2)
        try:
            table = session_table(database)
            if table is None:
                return []
            rows = database.execute(
                f"select id, time_updated, coalesce(directory, ''), coalesce(title, '') from {table} "
                "where time_updated >= ? order by time_updated desc", (since_ms,)).fetchall()
        finally:
            database.close()
    except sqlite3.Error:
        return []
    return [row for row in rows if row[0] not in exclude]


def one_line(value):
    """A field that stays on one tab-separated row: a title may hold a tab, a newline or a carriage return."""
    return str(value).replace("\t", " ").replace("\r", " ").replace("\n", " ")


def main(argv):
    parser = argparse.ArgumentParser(prog="sessions.py", description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    listing = commands.add_parser("list", help="sessions updated inside the window")
    listing.add_argument("--db", required=True)
    listing.add_argument("--within-min", type=int, required=True)
    listing.add_argument("--exclude", action="append", default=[])
    args = parser.parse_args(argv)
    since_ms = int(time.time() * 1000) - args.within_min * 60_000
    excluded = set(args.exclude)
    for session_id, updated, directory, title in sessions(args.db, since_ms, excluded):
        print("\t".join((one_line(session_id), str(int(updated)), one_line(directory), one_line(title))))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
