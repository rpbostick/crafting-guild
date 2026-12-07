#!/usr/bin/env python3
"""`ws spend`: what OpenCode's own database says each run cost, read-only.

Four tables, one row per line: spend by day, by kind of work, the most expensive runs, and the context
curve across `ws:` sessions (median input + cache read at call 1, 10, 25, 50, 100 and 200, so growth
or a cap shows at a glance). `--json` prints the same numbers as one object.

Options: `--db <file>` [--prices "<model>=<in>,<out>,<cache read>,<cache write>,<reasoning> ..."]
[--days N] (default 30) [--project <slug>] [--top N] (default 10) [--now <epoch seconds>] [--json]
[--projects-dir <dir>] (the confs that map a session's directory to a project; default is the
workspace's projects/).

A row counts the cost the client stored; only a row stored with cost 0 (or none) is priced from its
token classes at WS_ALLOWANCE_PRICES, and a row neither source can price is counted and named as
unpriced, never as $0. Kinds: `review` is a `ws:<slug>:review:*` session, `bench` a
`ws:<slug>:bench-*` one, `builder` any other `ws:<slug>:<task>`, and `orchestrator` a session with
any other title in a project's directory. A session outside every project reads as `other`.

Deliberate: shares allowance.py's price table and stored-cost-first rule rather than copying them,
so the two commands cannot drift; reads the 2.x `session_message` table, with the legacy `message`
table only when it does not exist, and never writes. Opens `mode=ro`, so it takes no write lock and
adds no hold of its own while a session writes to the database.
"""
import argparse
import json
import os
import re
import sqlite3
import statistics
import sys
import time
from collections import defaultdict

# allowance.py sits beside this script; -I removes the script's directory from sys.path, so add it.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import allowance  # noqa: E402  (the price table and priced() are the allowance meter's own)

KINDS = ("review", "bench", "builder", "orchestrator", "other")
WS_TITLE = re.compile(r"^ws:([^:]+):(.+)$")
SECONDS_PER_DAY = 86400
UNREADABLE = 2


def one_line(value):
    """A title or path that stays on one line: a newline in either would split a row in two."""
    return " ".join(str(value).split())


def project_paths(directory):
    """{realpath of the project's checkout: slug} from the confs, so a session's directory names its project."""
    paths = {}
    if not os.path.isdir(directory):
        return paths
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".conf"):
            continue
        path = os.path.join(directory, name)
        try:
            with open(path, encoding="utf-8") as handle:
                text = handle.read()
        except OSError as error:
            raise allowance.Unreadable(f"cannot read {path}: {error}") from error
        match = re.search(r'^PROJECT_PATH="?([^"\n]*)"?\s*$', text, re.MULTILINE)
        if match and match.group(1):
            paths[os.path.realpath(match.group(1))] = name[: -len(".conf")]
    return paths


def project_of(directory, paths):
    """The project whose checkout holds this directory (a worktree included), longest path first."""
    if not directory:
        return None
    real = os.path.realpath(directory)
    best = None
    for path, slug in paths.items():
        if real == path or real.startswith(path + os.sep):
            if best is None or len(path) > len(best[0]):
                best = (path, slug)
    return best[1] if best else None


def classify(title, directory, paths):
    """(kind, project) for one session's title and directory."""
    match = WS_TITLE.match(title)
    if match:
        slug, tail = match.group(1), match.group(2)
        if tail.startswith("review:"):
            return "review", slug
        if tail.startswith("bench-"):
            return "bench", slug
        return "builder", slug
    slug = project_of(directory, paths)
    return ("orchestrator", slug) if slug else ("other", None)


def table_names(database):
    return {row[0] for row in database.execute("select name from sqlite_master where type = 'table'")}


def read_rows(path, since, until):
    """(session id, title, directory, epoch seconds, provider id, model id, cost, five token classes).

    The 2.x session_message table is read whenever it exists; the legacy message table only when it does not, so a
    database holding both never counts one message twice. Rows carrying no model are not model calls (the client also
    stores other message kinds) and are left out. The title join is a left join: a row whose session is gone is still
    spend, and it reads as `other` rather than disappearing.
    """
    try:
        database = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
        try:
            names = table_names(database)
            sessions = "session_v2" if "session_v2" in names else ("session" if "session" in names else None)
            if sessions is None:
                raise allowance.Unreadable(f"cannot read {path}: no session_v2 or session table for session titles")
            ceiling = int(until * 1000)
            floor = int(since * 1000)
            if "session_message" in names:
                rows = database.execute(
                    "select m.session_id, coalesce(s.title, ''), coalesce(s.directory, ''), m.time_created, "
                    "json_extract(m.data, '$.model.providerID'), json_extract(m.data, '$.model.id'), "
                    "json_extract(m.data, '$.cost'), json_extract(m.data, '$.tokens.input'), "
                    "json_extract(m.data, '$.tokens.output'), json_extract(m.data, '$.tokens.cache.read'), "
                    "json_extract(m.data, '$.tokens.cache.write'), json_extract(m.data, '$.tokens.reasoning') "
                    f"from session_message m left join {sessions} s on s.id = m.session_id "
                    "where m.time_created >= ? and m.time_created <= ? "
                    "and json_extract(m.data, '$.model.id') is not null order by m.time_created",
                    (floor, ceiling)).fetchall()
            elif "message" in names:
                rows = database.execute(
                    "select json_extract(m.data, '$.sessionID'), coalesce(s.title, ''), coalesce(s.directory, ''), "
                    "m.time_created, json_extract(m.data, '$.providerID'), json_extract(m.data, '$.modelID'), "
                    "json_extract(m.data, '$.cost'), json_extract(m.data, '$.tokens.input'), "
                    "json_extract(m.data, '$.tokens.output'), json_extract(m.data, '$.tokens.cache.read'), "
                    "json_extract(m.data, '$.tokens.cache.write'), json_extract(m.data, '$.tokens.reasoning') "
                    f"from message m left join {sessions} s on s.id = json_extract(m.data, '$.sessionID') "
                    "where m.time_created >= ? and m.time_created <= ? "
                    "and json_extract(m.data, '$.modelID') is not null order by m.time_created",
                    (floor, ceiling)).fetchall()
            else:
                raise allowance.Unreadable(f"cannot read {path}: neither a session_message nor a message table "
                                           "(WS_ALLOWANCE_DB)")
        finally:
            database.close()
    except sqlite3.Error as error:
        raise allowance.Unreadable(f"cannot read {path}: {error}") from error
    return rows


def context_of(tokens_input, tokens_cache_read):
    """input + cache read for one call, or None when the row has neither."""
    if tokens_input is None and tokens_cache_read is None:
        return None
    return (tokens_input or 0) + (tokens_cache_read or 0)


def median_context(values):
    return int(round(statistics.median(values))) if values else None


def build(path, prices, days, project, top, projects_dir, now):
    since = now - days * SECONDS_PER_DAY
    paths = project_paths(projects_dir)
    if project and project not in paths.values():
        raise allowance.Unreadable(f"no registered project '{project}' in {projects_dir} (--project)")
    report = {"since": time.strftime("%Y-%m-%d", time.localtime(since)),
              "until": time.strftime("%Y-%m-%d", time.localtime(now)), "days": days}

    by_day = defaultdict(lambda: {"cost": 0.0, "calls": 0, "contexts": [], "output": 0, "output_seen": False,
                                  "priced": 0, "unpriced": 0, "reasons": set()})
    by_kind = {kind: {"sessions": set(), "calls": 0, "cost": 0.0, "unpriced": 0, "priced": 0, "reasons": set()}
               for kind in KINDS}
    runs = {}
    unpriced = defaultdict(lambda: {"rows": 0})
    session_calls = defaultdict(list)
    total = {"cost": 0.0, "calls": 0, "unpriced": 0, "priced": 0, "stored": 0.0, "estimated": 0.0}
    tokens = {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0, "reasoning": 0}
    token_seen = {name: False for name in tokens}

    for (session, title, directory, created, provider, model, cost,
         tokens_in, tokens_out, cache_read, cache_write, reasoning) in read_rows(path, since, now):
        title = one_line(title)
        directory = one_line(directory)
        kind, slug = classify(title, directory, paths)
        if project and slug != project:
            continue
        name = f"{provider}/{model}" if provider else str(model)
        dollars, why = allowance.priced(name, cost, (tokens_in, tokens_out, cache_read, cache_write, reasoning),
                                        prices)
        when = created / 1000
        today = time.strftime("%Y-%m-%d", time.localtime(when))
        context = context_of(tokens_in, cache_read)
        for key, value in (("input", tokens_in), ("output", tokens_out), ("cache_read", cache_read),
                           ("cache_write", cache_write), ("reasoning", reasoning)):
            if value is not None:
                tokens[key] += value
                token_seen[key] = True

        bucket = by_day[today]
        bucket["calls"] += 1
        if dollars is None:
            unpriced[(name, why)]["rows"] += 1
            bucket["unpriced"] += 1
            bucket["reasons"].add(why)
            by_kind[kind]["unpriced"] += 1
            by_kind[kind]["reasons"].add(why)
            total["unpriced"] += 1
        else:
            bucket["cost"] += dollars
            bucket["priced"] += 1
            by_kind[kind]["cost"] += dollars
            by_kind[kind]["priced"] += 1
            total["cost"] += dollars
            total["priced"] += 1
            if cost and cost > 0:
                total["stored"] += dollars
            else:
                total["estimated"] += dollars
        if context is not None:
            bucket["contexts"].append(context)
        if tokens_out is not None:
            bucket["output"] += tokens_out
            bucket["output_seen"] = True

        by_kind[kind]["sessions"].add(session)
        by_kind[kind]["calls"] += 1
        total["calls"] += 1
        if title.startswith("ws:"):
            session_calls[session].append(context)

        run = runs.setdefault((session, title, slug), {"cost": 0.0, "calls": 0, "max_context": None,
                                                      "priced": 0, "unpriced": 0, "reasons": set()})
        run["calls"] += 1
        if dollars is not None:
            run["cost"] += dollars
            run["priced"] += 1
        else:
            run["unpriced"] += 1
            run["reasons"].add(why)
        if context is not None:
            run["max_context"] = context if run["max_context"] is None else max(run["max_context"], context)

    def cost_and_reason(priced, cost, reasons):
        """The priced sum, or None when only unpriced rows fed this bucket, with the reason they carry."""
        if priced or not reasons:
            return cost, ""
        return None, "; ".join(sorted(reasons))

    report["by_day"] = []
    for date, row in sorted(by_day.items(), reverse=True):
        cost, reason = cost_and_reason(row["priced"], row["cost"], row["reasons"])
        report["by_day"].append(
            {"date": date, "cost": cost, "cost_reason": reason, "calls": row["calls"],
             "median_context": median_context(row["contexts"]),
             "output": row["output"] if row["output_seen"] else None,
             "unpriced": row["unpriced"]})
    report["by_kind"] = []
    for kind, row in by_kind.items():
        if kind == "other" and not row["sessions"]:
            continue
        cost, reason = cost_and_reason(row["priced"], row["cost"], row["reasons"])
        report["by_kind"].append(
            {"kind": kind, "sessions": len(row["sessions"]), "calls": row["calls"], "cost": cost,
             "cost_reason": reason,
             "cost_per_session": (cost / len(row["sessions"])) if row["sessions"] and cost is not None else None,
             "unpriced": row["unpriced"]})
    top_rows = []
    for (_, title, slug), run in runs.items():
        cost, reason = cost_and_reason(run["priced"], run["cost"], run["reasons"])
        top_rows.append({"cost": cost, "cost_reason": reason, "calls": run["calls"],
                         "max_context": run["max_context"], "project": slug or "", "title": title or "<untitled>"})
    report["top_runs"] = sorted(top_rows, key=lambda row: (-(row["cost"] if row["cost"] is not None else -1),
                                                          -row["calls"]))[:top]
    report["context_curve"] = [
        {"call": index,
         "median_context": median_context([calls[index - 1] for calls in session_calls.values()
                                           if len(calls) >= index and calls[index - 1] is not None])}
        for index in (1, 10, 25, 50, 100, 200)]
    report["unpriced"] = [{"model": model, "rows": row["rows"], "why": why}
                          for (model, why), row in sorted(unpriced.items())]
    report["cost"] = total["cost"] if total["priced"] else (None if total["unpriced"] else total["cost"])
    report["calls"] = total["calls"]
    report["sessions"] = sum(len(row["sessions"]) for kind, row in by_kind.items())
    report["unpriced_rows"] = total["unpriced"]
    report["priced_rows"] = total["priced"]
    report["stored"] = total["stored"] if report["cost"] is not None else None
    report["estimated"] = total["estimated"] if report["cost"] is not None else None
    report["tokens"] = {name: tokens[name] if token_seen[name] else None for name in tokens}
    return report


def money(value, why="no priced rows"):
    return f"? (unmeasured: {why})" if value is None else f"${value:.2f}"


def count(value, why="no value"):
    return f"? (unmeasured: {why})" if value is None else f"{value:,}"


def render(report):
    """The four tables as text; every number the JSON carries is printed here in the same order."""
    lines = [
        f"Spend from OpenCode's own database (read-only), {report['since']} → {report['until']} "
        f"({report['days']} day{'s' if report['days'] != 1 else ''}). Cost is the stored cost, or priced from token "
        "classes at WS_ALLOWANCE_PRICES where the client stored none:",
    ]
    lines.append(f"Unpriced rows, never counted as $0: {report['unpriced_rows']}")
    for row in report["unpriced"]:
        lines.append(f"  {row['model']}  {row['rows']} rows  {row['why']}")
    lines.append("By day:")
    for row in report["by_day"]:
        unpriced = f"  unpriced {row['unpriced']}" if row["unpriced"] else ""
        lines.append(f"  {row['date']}  {money(row['cost'], row['cost_reason'])}  {row['calls']} calls  "
                     f"median context {count(row['median_context'], 'no context in this day')}  "
                     f"output {count(row['output'], 'no output tokens on this day')}{unpriced}")
    lines.append("By kind:")
    for row in report["by_kind"]:
        per_session = (count(None, "no sessions" if not row["sessions"] else "no priced rows")
                       if row["cost_per_session"] is None else money(row["cost_per_session"]))
        lines.append(f"  {row['kind']}  sessions {row['sessions']}  calls {row['calls']}  "
                     f"cost {money(row['cost'], row['cost_reason'])}  "
                     f"{per_session}/session  unpriced {row['unpriced']}")
    lines.append(f"Top runs ({len(report['top_runs'])}):")
    for row in report["top_runs"]:
        lines.append(f"  {money(row['cost'], row['cost_reason'])}  {row['calls']} calls  "
                     f"max context {count(row['max_context'], 'no context on this run')}  "
                     f"{row['project'] or '-'}  {row['title']}")
    lines.append("Context curve (median input + cache read across ws: sessions):")
    for row in report["context_curve"]:
        lines.append(f"  call {row['call']}  median context "
                     f"{count(row['median_context'], 'no context at this call')}")
    lines.append(f"Total: {money(report['cost'], 'no priced rows')}  {report['calls']} calls  "
                 f"{report['sessions']} sessions  {report['unpriced_rows']} unpriced")
    if report["cost"] is None:
        lines.append("Of the total, ? (unmeasured: no priced rows)")
    else:
        lines.append(f"Of the total, {money(report['stored'])} is the client's stored cost and "
                     f"{money(report['estimated'])} is priced from token classes.")
    tokens = report["tokens"]
    lines.append(f"Tokens: input {count(tokens['input'], 'no input token class')}  "
                 f"cache read {count(tokens['cache_read'], 'no cache-read token class')}  "
                 f"cache write {count(tokens['cache_write'], 'no cache-write token class')}  "
                 f"output {count(tokens['output'], 'no output token class')}  "
                 f"reasoning {count(tokens['reasoning'], 'no reasoning token class')}")
    return "\n".join(lines)


def options(argv):
    parser = argparse.ArgumentParser(prog="spend.py", description="what OpenCode's own database says runs cost")
    parser.add_argument("--db", required=True)
    parser.add_argument("--prices", default="")
    parser.add_argument("--days", type=int, default=30)
    parser.add_argument("--project", default="")
    parser.add_argument("--top", type=int, default=10)
    parser.add_argument("--now", type=float, default=None)
    parser.add_argument("--projects-dir", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                                                               "projects"))
    parser.add_argument("--json", action="store_true")
    found = parser.parse_args(argv)
    if found.days < 1:
        parser.error("--days takes at least 1")
    if found.top < 1:
        parser.error("--top takes at least 1")
    return found


def main(argv):
    found = options(argv)
    try:
        if not os.path.exists(found.db):
            raise allowance.Unreadable(f"no OpenCode database at {found.db} (WS_ALLOWANCE_DB)")
        prices = allowance.parse_prices(found.prices)
        report = build(found.db, prices, found.days, found.project or None, found.top, found.projects_dir,
                       time.time() if found.now is None else found.now)
    except allowance.Unreadable as error:
        print(f"spend report failed: {error}", file=sys.stderr)
        return UNREADABLE
    if found.json:
        print(json.dumps(report, sort_keys=True))
    else:
        print(render(report))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
