#!/usr/bin/env python3
"""The measured cost of one run: the client's stored cost when it is positive, else its token classes priced at
WS_ALLOWANCE_PRICES, else unknown with the reason. `check-result.sh` calls this for its result line; bench.py imports
run_cost() for the corpus and replayed rows.

  run_cost.py --jsonl <run.jsonl> [--db <opencode.db>] [--prices "<table>"]

Prints one JSON object: {"value": <number|null>, "estimate": <bool>, "reason": "<why>"}.

The stored cost is 0 on a subscription, and the priced token classes are what the bench compares (a measure, not the
subscription's bill), so this fallback exists: a run no source can price is unknown with its reason, never $0 or the
budget. The store's rows are preferred because they are what `ws spend` reads; the run log is used when they are gone.
"""
import argparse
import json
import os
import sqlite3
import sys

# allowance.py sits beside this script; -I removes the script's directory from sys.path, so add it.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import allowance  # noqa: E402  (the price table and priced() are the allowance meter's own)
from transcript import events  # noqa: E402  (the same run-log reader bench.py uses)


def reason_for(why, model):
    """The short reason a priced row has no number, never the meter's internal wording."""
    if why == allowance.NO_PRICE:
        return f"no price for {model}"
    if why == allowance.NO_TOKENS:
        return "no token classes"
    return why or "no cost"


def session_ids(path):
    """The OpenCode sessions a run's log names, in first-seen order."""
    found = []
    for event in events(path):
        part = event.get("part") or {}
        session = event.get("sessionID") or part.get("sessionID")
        if session and session not in found:
            found.append(session)
    return found


def db_measure(database, sessions, prices):
    """(dollars, estimated, reason) from the run's rows in OpenCode's store, or None when its rows are gone."""
    if not database or not os.path.exists(database) or not sessions:
        return None
    try:
        db = sqlite3.connect(f"file:{database}?mode=ro", uri=True, timeout=5)
        try:
            if not allowance.session_table_present(db):
                return None
            marks = ",".join("?" for _ in sessions)
            rows = db.execute(
                "select json_extract(data, '$.model.providerID'), json_extract(data, '$.model.id'), "
                "json_extract(data, '$.cost'), json_extract(data, '$.tokens.input'), "
                "json_extract(data, '$.tokens.output'), json_extract(data, '$.tokens.cache.read'), "
                "json_extract(data, '$.tokens.cache.write'), json_extract(data, '$.tokens.reasoning') "
                f"from session_message where session_id in ({marks}) "
                "and json_extract(data, '$.model.id') is not null order by time_created",
                sessions).fetchall()
        finally:
            db.close()
    except sqlite3.Error as error:
        # The run log prices the same messages, so a store that moved or broke is not a reason to fail the result
        # line; it is not read as zero either, because the caller then tries the log.
        print(f"run_cost: {database}: {error}", file=sys.stderr)
        return None
    if not rows:
        return None
    total, estimated = 0.0, False
    for provider, model_id, cost, tokens_in, tokens_out, cache_read, cache_write, reasoning in rows:
        model = f"{provider}/{model_id}" if provider else str(model_id)
        dollars, why = allowance.priced(model, cost, (tokens_in, tokens_out, cache_read, cache_write, reasoning),
                                        prices)
        if dollars is None:
            return None, False, reason_for(why, model)
        total += dollars
        if not (cost and cost > 0):
            estimated = True
    return total, estimated, ""


def log_measure(path, prices):
    """(dollars, estimated, reason) from the run's own log when the store has no row for it."""
    result, model = None, ""
    tokens = [None] * len(allowance.PRICE_FIELDS)
    step_cost, step_tokens = 0.0, False
    for event in events(path):
        kind = event.get("type")
        if kind == "step_finish":
            part = event.get("part") or {}
            step = part.get("tokens") or {}
            cache = step.get("cache") or {}
            classes = (step.get("input"), step.get("output"), cache.get("read"), cache.get("write"),
                       step.get("reasoning"))
            if any(value is not None for value in classes):
                step_tokens = True
                tokens = [None if value is None and total is None else (total or 0) + (value or 0)
                          for total, value in zip(tokens, classes)]
            if isinstance(part.get("cost"), (int, float)):
                step_cost += part["cost"]
        elif kind == "result":
            result = event
        elif kind == "system" and event.get("subtype") == "init" and not model:
            model = event.get("model") or ""
    if result is not None:
        model = result.get("model") or model
        stored = result.get("total_cost_usd")
        if isinstance(stored, (int, float)) and stored > 0:
            return stored, False, ""
    elif step_cost > 0:
        return step_cost, False, ""
    if not step_tokens:
        if step_cost > 0:
            return step_cost, False, ""
        return None, False, "no token classes"
    if not model or model not in prices:
        return None, False, f"no price for {model or '<unknown model>'}"
    dollars, why = allowance.priced(model, 0, tuple(tokens), prices)
    if dollars is None:
        return None, False, reason_for(why, model)
    return dollars, True, ""


def run_cost(jsonl, database=None, prices_text=None):
    """(dollars, estimated, reason): the stored cost when positive, else the token classes priced at
    WS_ALLOWANCE_PRICES, else (None, False, why)."""
    prices = allowance.parse_prices(
        os.environ.get("WS_ALLOWANCE_PRICES", "") if prices_text is None else prices_text)
    database = os.environ.get("WS_ALLOWANCE_DB", "") if database is None else database
    if not jsonl or not os.path.exists(jsonl):
        return None, False, "no run log"
    found = db_measure(database, session_ids(jsonl), prices)
    if found is not None:
        return found
    return log_measure(jsonl, prices)


def main(argv):
    parser = argparse.ArgumentParser(prog="run_cost.py", description="the measured cost of one run")
    parser.add_argument("--jsonl", required=True)
    parser.add_argument("--db", default=None)
    parser.add_argument("--prices", default=None)
    found = parser.parse_args(argv)
    try:
        value, estimate, reason = run_cost(found.jsonl, found.db, found.prices)
    except allowance.Unreadable as error:
        value, estimate, reason = None, False, str(error)
    print(json.dumps({"value": value, "estimate": estimate, "reason": reason}, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
