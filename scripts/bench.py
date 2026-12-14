#!/usr/bin/env python3
"""Tables and measures for `ws bench` (scripts/bench.sh runs the replays; this records and reports them).

  bench.py metrics <run.jsonl>
  bench.py corpus-add <corpus.tsv> <name> <base> <budget> <track> <flags> <first-run.jsonl or "">
  bench.py runs-get <runs.tsv> <task> <arm> <trial>          prints "<run>\t<state>" when the row exists
  bench.py runs-start <runs.tsv> <run> <task> <arm> <trial> <base>
  bench.py runs-finish <runs.tsv> <run> <tests> <result.txt> <review.json or "-"> <run.jsonl> <task.md> [<teeth>]
  bench.py score <runs.tsv> <run> <events.jsonl|-> <manifest|-> <sources|-> <workbook|-> <review-doc.json|->
  bench.py review-todo <runs.tsv> [--arm L] [--limit N] [runs...]   the done rows with no verdict, one per line
  bench.py review-set <runs.tsv> <run> <verdict> [<blocking>] [<teeth>]
  bench.py recorded-add <recorded.tsv> <task> <base> <first-run.jsonl> <first-run result.txt> <review.json or "-"> <task.md>
  bench.py report [--baseline ARM] <slug>=<runs.tsv>...

A review.json of "-" means no review ran: by choice (--review none) in runs-finish, or because a later round of the
task replaced the first run's review in recorded-add.
Writes take an exclusive lock on <file>.lock: parallel replays record into one runs.tsv at once.
"""
import ast, fcntl, json, math, os, re, sys
from contextlib import contextmanager
import run_cost
from transcript import events, run_metrics

CORPUS_COLS = ["name", "base", "budget", "track", "cost", "turns", "peak_context", "flags"]
BASE_RUNS_COLS = ["run", "task", "arm", "trial", "base", "state", "tests", "dw_met", "dw_total", "verdict", "blocking",
                  "turns", "peak_context", "mean_context", "output_tokens", "cache_reads", "cost", "minutes", "denied",
                  "teeth"]
# A research run has no merged tests, so these columns score its report instead: how many claims cite a URL and a
# quote, how many rate claims name their denominator, how many workbook rows the dump reproduces, and the document
# review's verdict. They are appended so every earlier column keeps its meaning; an old row reads them as empty.
RESEARCH_COLS = ["sourced_claims", "claims_total", "rates_with_denominator", "rate_claims",
                 "arith_reproduced", "arith_rows", "arith_mismatches", "doc_verdict", "research_na"]
# Calls is appended after every earlier column, so a row written before it is a prefix of the new header and keeps
# reading; a row without the column reads calls as empty, never as 0.
RUNS_COLS = BASE_RUNS_COLS + RESEARCH_COLS + ["calls"]
# Rows written before teeth existed lack the last base column; they read as empty, not as an error. Rows written
# before the research columns lack all of those, and still read.
LEGACY_RUNS_COLS = BASE_RUNS_COLS[:-1]
# Rows written before calls lack the last run column.
PRE_CALLS_RUNS_COLS = RUNS_COLS[:-1]
# Done-when as check-result graded it. Deliberate: a bench's runs.tsv does not carry these, since a running bench and
# the rows already written must stay readable; the report reads each run's result.txt, and a recorded.tsv, which every
# report rewrites from scratch, keeps them for first runs whose result.txt has another name.
DW_COUNT_KEYS = ["dw_claimed", "dw_confirmed", "dw_inferred"]
# calls follows the done-when counts here, so an older recorded row with no calls stays a prefix of this header.
RECORDED_COLS = BASE_RUNS_COLS + RESEARCH_COLS + DW_COUNT_KEYS + ["calls"]
# A run makes at least one model call, so a zero here is a measure the log did not give (OpenCode rows from before
# step_finish was read), not a real count.
TELEMETRY_KEYS = ("turns", "peak_context", "mean_context")
METRIC_KEYS = ["turns", "peak_context", "mean_context", "output_tokens", "cache_reads", "cost", "minutes", "denied",
               "calls"]
# Why a measure is absent, printed beside its ? marker. A measured 0 is a value, not an absent measure.
METRIC_REASONS = {
    "turns": "no model turns",
    "peak_context": "no context",
    "mean_context": "no context",
    "output_tokens": "no output tokens",
    "cache_reads": "no cache reads",
    "cost": "no cost on this row",
    "minutes": "no duration",
    "denied": "no result event",
    "calls": "no calls recorded",
}
MISSING = "?"
# arms.tsv rows: label, spec, resolved ref, then agent, model, temp, top_p, effort and steps. Rows written before arms
# had an agent hold only the first three and ran Claude on dispatch's default model; rows from before sampling hold
# five; rows from before effort hold seven; rows from before the step cap hold eight.
ARMS_COLS = ["label", "spec", "resolved", "agent", "model", "temp", "top_p", "effort", "steps"]
LEGACY_ARMS_COLS = ["label", "spec", "resolved", "agent", "model"]
SAMPLING_ARMS_COLS = ["label", "spec", "resolved", "agent", "model", "temp", "top_p"]
EFFORT_ARMS_COLS = ["label", "spec", "resolved", "agent", "model", "temp", "top_p", "effort"]
RECORDED = "recorded"
UNREVIEWED = "unreviewed"
# A replay whose saved patch no longer applies could not be judged: recorded so the gap is visible, but not a
# review verdict, so it is left out of the merge-verdict rate rather than scored as a failure.
UNREVIEWABLE = "unreviewable"
# A row in one of these states has no verdict to keep, so it can be reviewed from its patch.
NOT_YET_REVIEWED = ("", "-", UNREVIEWED, "none")
SMALL_N = 30


@contextmanager
def locked(path):
    with open(path + ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def read_tsv(path, cols):
    if not os.path.exists(path):
        return []
    with open(path) as fh:
        lines = fh.read().splitlines()
    if not lines:
        return []
    header = lines[0].split("\t")
    if header != cols:
        if cols == RUNS_COLS and header in (LEGACY_RUNS_COLS, BASE_RUNS_COLS, PRE_CALLS_RUNS_COLS):
            header = list(cols)  # old rows have no teeth, research score or calls; zip fills them empty
        elif cols == RECORDED_COLS and header in (LEGACY_RUNS_COLS + DW_COUNT_KEYS,
                                                  BASE_RUNS_COLS + DW_COUNT_KEYS,
                                                  PRE_CALLS_RUNS_COLS + DW_COUNT_KEYS,
                                                  PRE_CALLS_RUNS_COLS):
            header = list(cols)  # old recorded rows lack teeth, the research score or calls; zip fills them empty
        elif cols == ARMS_COLS and header in (LEGACY_ARMS_COLS, SAMPLING_ARMS_COLS, EFFORT_ARMS_COLS):
            header = list(cols)  # old rows have no sampling, effort or steps; zip fills them empty
        else:
            sys.exit(f"bench: {path} has columns {header}, expected {cols}")
    return [dict(zip(cols, line.split("\t") + [""] * (len(cols) - len(line.split("\t"))))) for line in lines[1:] if line]


def write_tsv(path, cols, rows):
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        fh.write("\t".join(cols) + "\n")
        for row in rows:
            fh.write("\t".join(str(row.get(c, "")).replace("\t", " ").replace("\n", " ") for c in cols) + "\n")
    os.replace(tmp, path)


def metrics_line(path):
    """The run's measures on one line, each absent one marked ? with its reason.

    Cost uses run_cost() like the result line and the report: a positive stored cost prints itself, a stored 0 is
    priced from its token classes with ~, and one no source can price prints ? with its reason."""
    m = run_metrics(path)
    value, estimate, reason = run_cost.run_cost(path)
    if value is None:
        cost = f"? (unmeasured: {reason or METRIC_REASONS['cost']})"
    elif estimate:
        cost = f"~{round(value, 4)}"
    else:
        cost = f"{round(value, 4)}"
    parts = []
    for key in METRIC_KEYS:
        if key == "cost":
            parts.append(f"cost={cost}")
        elif metric_missing(m[key], key):
            parts.append(f"{key}=? (unmeasured: {METRIC_REASONS[key]})")
        else:
            parts.append(f"{key}={m[key]}")
    return " ".join(parts)


def measured_cost(jsonl):
    """A run's stored cost, or its token classes priced at WS_ALLOWANCE_PRICES marked ~, else empty.

    A stored 0 is what a subscription leaves, so it is replaced by the measure rather than recorded as free; a run
    neither source can price stays empty, never $0."""
    if not jsonl or not os.path.exists(jsonl):
        return ""
    value, estimate, _ = run_cost.run_cost(jsonl)
    if value is None:
        return ""
    return f"~{value:.4f}" if estimate else round(value, 4)


def corpus_add(path, name, base, budget, track, flags, jsonl):
    original = run_metrics(jsonl) if jsonl else {}
    row = {"name": name, "base": base, "budget": budget, "track": track, "flags": flags,
           "cost": measured_cost(jsonl), "turns": original.get("turns", ""),
           "peak_context": original.get("peak_context", "")}
    with locked(path):
        rows = [r for r in read_tsv(path, CORPUS_COLS) if r["name"] != name] + [row]
        write_tsv(path, CORPUS_COLS, rows)


def runs_get(path, task, arm, trial):
    for r in read_tsv(path, RUNS_COLS):
        if (r["task"], r["arm"], r["trial"]) == (task, arm, trial):
            print(f"{r['run']}\t{r['state']}")
            return


def review_todo(path, argv):
    """The done rows with no verdict yet, filtered by arm or run name, at most --limit of them.

    Unknown names and arms fail loud: a typo in either would otherwise review nothing and look like a clean pass."""
    arm = limit = None
    names = []
    while argv:
        arg = argv.pop(0)
        if arg == "--arm":
            if not argv:
                sys.exit("bench: --arm needs a label")
            arm = argv.pop(0)
        elif arg == "--limit":
            if not argv:
                sys.exit("bench: --limit needs a whole number")
            try:
                limit = int(argv.pop(0))
            except ValueError:
                sys.exit("bench: --limit takes a whole number")
            if limit < 1:
                sys.exit("bench: --limit is at least 1")
        elif arg.startswith("-"):
            sys.exit(f"bench: unknown flag {arg}")
        else:
            names.append(arg)
    rows = read_tsv(path, RUNS_COLS)
    known_runs = {r["run"] for r in rows}
    known_arms = {r["arm"] for r in rows}
    if arm is not None and arm not in known_arms:
        sys.exit(f"bench: no arm '{arm}' in {path}")
    missing = [n for n in names if n not in known_runs]
    if missing:
        sys.exit(f"bench: no run {', '.join(missing)} in {path}")
    todo = [r for r in rows
            if r["state"] == "done" and r["verdict"] in NOT_YET_REVIEWED
            and (arm is None or r["arm"] == arm)
            and (not names or r["run"] in names)]
    if limit is not None:
        todo = todo[:limit]
    for row in todo:
        print("\t".join(row[c] for c in ("run", "base", "arm", "task")))


def review_set(path, run, verdict, blocking="", teeth=""):
    if not verdict:
        sys.exit("bench: review-set needs a verdict")
    if blocking and not blocking.isdigit():
        sys.exit(f"bench: blocking count '{blocking}' is not a whole number")
    with locked(path):
        rows = read_tsv(path, RUNS_COLS)
        mine = [r for r in rows if r["run"] == run]
        if not mine:
            sys.exit(f"bench: no row for run {run} in {path}")
        for row in mine:
            row["verdict"] = verdict
            row["blocking"] = blocking
            row["teeth"] = teeth
        write_tsv(path, RUNS_COLS, rows)


def runs_start(path, run, task, arm, trial, base):
    with locked(path):
        rows = read_tsv(path, RUNS_COLS)
        if any((r["task"], r["arm"], r["trial"]) == (task, arm, trial) for r in rows):
            sys.exit(f"bench: {task} / {arm} / trial {trial} already has a row in {path}")
        rows.append({"run": run, "task": task, "arm": arm, "trial": trial, "base": base, "state": "started"})
        write_tsv(path, RUNS_COLS, rows)


def done_when_items(task_md):
    """How many items the task's done-when lists (bullets or numbered); a section of prose counts as one."""
    section, on = [], False
    for line in open(task_md, errors="replace"):
        if re.match(r"#+ *done when", line, re.I):
            on = True
            continue
        if on and line.startswith("#"):
            break
        if on:
            section.append(line)
    items = sum(1 for line in section if re.match(r"\s*([-*]|\d+\.)\s", line))
    return items or (1 if any(line.strip() for line in section) else 0)


def done_when_lines(result_txt):
    """(mark, status) of each done-when line check-result wrote. The mark carries its judgement of a "met": ok when the
    cited evidence exists or the item named no file to check, FAIL when a cited file is missing, note when it was only
    inferred."""
    if not os.path.exists(result_txt):
        return []
    matches = (re.match(r"(ok|note|FAIL) +done-when (met|partial|open) ", line) for line in open(result_txt, errors="replace"))
    return [m.groups() for m in matches if m]


def done_when_from_check(result_txt):
    """Met and reported items from check-result's lines: a "met" whose evidence is missing (FAIL) is not met."""
    lines = done_when_lines(result_txt)
    return sum(mark != "FAIL" and status == "met" for mark, status in lines), len(lines)


def result_is_plain(result_txt):
    """Whether the result file is a plain run's: it names itself on its first line ("DONE (plain)", "PARTIAL (plain)"
    or "NO RESULT (plain)"). A limit line is not one of them: no run finished there."""
    if not os.path.exists(result_txt):
        return False
    return open(result_txt, errors="replace").readline().rstrip().endswith("(plain)")


def done_when_counts(result_txt):
    """Items the builder claimed met, those check-result confirmed, and those met on inference alone. Empty when
    check-result graded no item (no result.txt, or one from before the field existed): unknown, not zero."""
    lines = done_when_lines(result_txt)
    if not lines:
        return {}
    marks = [mark for mark, status in lines if status == "met"]
    return {"dw_claimed": len(marks), "dw_confirmed": marks.count("ok"), "dw_inferred": marks.count("note")}


def review_measures(review_json):
    """Verdict and blocking count; "none" is a review that ran and gave no verdict, distinct from no review at all."""
    if review_json == "-":
        return UNREVIEWED, ""
    if not os.path.exists(review_json):
        return "none", ""
    review = json.load(open(review_json))
    return review.get("verdict") or "none", len(review.get("blocking") or [])


def run_model(jsonl):
    """The model a Claude run log's init event names; empty when the log has none (an OpenCode log)."""
    for event in events(jsonl):
        if event.get("type") == "system" and event.get("subtype") == "init":
            return event.get("model") or ""
    return ""


def recorded_add(path, task, base, jsonl, result_txt, review_json, task_md):
    """The corpus task's first run as it was recorded, as one row of the arm "recorded": no replay, no spend.

    Its tests count as passed only when no later round followed (review_json is then that run's review), since the
    merge's test gate then ran on that run's tip; after a later round they are unknown, not failed."""
    met, reported = done_when_from_check(result_txt)
    verdict, blocking = review_measures(review_json)
    if verdict == UNREVIEWED:
        verdict = ""
    exists = os.path.exists(jsonl)
    measures = run_metrics(jsonl) if exists else {k: "" for k in METRIC_KEYS}
    measures["cost"] = measured_cost(jsonl) if exists else ""
    row = {"run": f"{RECORDED}-{task}", "task": task, "arm": RECORDED, "trial": "1", "base": base, "state": "done",
           "tests": "pass" if review_json != "-" else "", "dw_met": met if reported else "",
           "dw_total": max(reported, done_when_items(task_md)) if reported else "",
           "verdict": verdict, "blocking": blocking, **measures, **done_when_counts(result_txt)}
    with locked(path):
        rows = [r for r in read_tsv(path, RECORDED_COLS) if r["task"] != task] + [row]
        write_tsv(path, RECORDED_COLS, rows)
        arms_path = os.path.join(os.path.dirname(path), "recorded-arms.tsv")
        model = run_model(jsonl) if exists else ""
        models = {r["model"] for r in read_tsv(arms_path, ARMS_COLS) if r["model"]} | ({model} if model else set())
        write_tsv(arms_path, ARMS_COLS, [{"label": RECORDED, "spec": "first runs as recorded", "resolved": "",
                                          "agent": "claude", "model": ",".join(sorted(models))}])


def runs_finish(path, run, tests, result_txt, review_json, jsonl, task_md, teeth=""):
    # A run stopped by the usage limit did nothing; recording it would score an empty branch as a passing run.
    if os.path.exists(result_txt) and open(result_txt).read().startswith("LIMIT"):
        sys.exit(f"bench: {run} stopped at the usage limit; not recorded (run the bench again after the reset)")
    met, reported = done_when_from_check(result_txt)
    verdict, blocking = review_measures(review_json)
    measures = run_metrics(jsonl) if os.path.exists(jsonl) else {k: "" for k in METRIC_KEYS}
    measures["cost"] = measured_cost(jsonl)
    with locked(path):
        rows = read_tsv(path, RUNS_COLS)
        mine = [r for r in rows if r["run"] == run]
        if not mine:
            sys.exit(f"bench: no row for run {run} in {path}")
        # Only a plain run answers no result contract, so only its two columns stay empty (the report says n/a). A
        # full-contract result with no graded done-when line (a reply that never matched the schema, or one whose
        # done_when array is empty) keeps 0 of the task's items: it failed the contract, and blanking its columns
        # would read better than it is.
        if result_is_plain(result_txt):
            dw_met = dw_total = ""
        else:
            dw_met, dw_total = met, max(reported, done_when_items(task_md))
        mine[0].update({"state": "done", "tests": tests, "dw_met": dw_met, "dw_total": dw_total,
                        "verdict": verdict, "blocking": blocking, "teeth": teeth, **measures})
        write_tsv(path, RUNS_COLS, rows)


# --- research score -------------------------------------------------------------------------------------------

# The audit manifest is a table the run keeps: one row per claim, with the URL it came from and the sentence the
# source carries. A TSV or a Markdown pipe table is accepted, and the columns may use the names a report writer would.
MANIFEST_ALIASES = {
    "claim": ("claim", "figure", "finding", "statement", "description", "metric"),
    "value": ("value", "number", "percent", "percentage"),
    "url": ("url", "urls", "source_url", "source_urls", "link", "links"),
    "quote": ("quote", "quoted", "quoted_sentence", "sentence", "excerpt", "evidence", "words"),
    "denominator": ("denominator", "denom", "rate_denominator", "over"),
    "rate": ("rate", "is_rate", "rate_claim"),
    "source_ids": ("source_ids", "source_id", "sources", "source", "citations", "citation", "source_refs"),
}
PERCENT = re.compile(r"\d+(?:\.\d+)?\s*%")
RATE_WORD = re.compile(r"\b(rate|share|percent|percentage|proportion)\b", re.I)
# A rate's sentence names its denominator when it says what the rate is over: "of the 62 biographies", "of the 100
# sampled", "among surveyed actors". "of actors" alone does not name a countable denominator.
DENOMINATOR_PHRASE = re.compile(r"\b(?:of|over|among|out of|across)\s+(?:the\s+)?(?:\d[\d,]*|\w+\s+"
                                r"(?:sampled|surveyed|with|who|reporting|declaring))", re.I)
SAFE_NODES = (ast.Expression, ast.BinOp, ast.UnaryOp, ast.Constant, ast.Name, ast.Load,
              ast.Add, ast.Sub, ast.Mult, ast.Div, ast.USub, ast.UAdd)


def header_key(text):
    return re.sub(r"[^a-z0-9]+", "_", str(text).strip().lower()).strip("_")


def safe_name(text):
    return header_key(text)


def cell(row, index):
    return row[index] if index is not None and index < len(row) else ""


def field_index(header, names):
    """The first column whose header is one of names, after normalising spaces, case and punctuation."""
    keys = [header_key(name) for name in header]
    for name in names:
        if name in keys:
            return keys.index(name)
    return None


def read_table(path):
    """Rows of a TSV or a Markdown pipe table. Raises ValueError when the file is neither."""
    lines = open(path, errors="replace").read().splitlines()
    tab_lines = [line for line in lines if "\t" in line]
    pipe_lines = [line for line in lines if line.lstrip().startswith("|")]
    if pipe_lines and (not tab_lines or len(pipe_lines) >= len(tab_lines)):
        rows = []
        for line in pipe_lines:
            cells = [part.strip() for part in line.strip().strip("|").split("|")]
            if all(re.fullmatch(r":?-{1,}:?", part.replace(" ", "")) for part in cells if part):
                continue  # the | --- | separator
            if any(cells):
                rows.append(cells)
    elif tab_lines:
        rows = [line.split("\t") for line in lines if line.strip()]
    else:
        raise ValueError("not a TSV or Markdown table")
    if not rows:
        raise ValueError("the table has no rows")
    return rows


def read_source_urls(path):
    """id -> url from a source index. No index on record returns an empty map; score_manifest refuses the score when
    a claim needs the index. A supplied but unreadable one raises, so a corrupt index is reported rather than
    counting every source-id-only claim unsourced."""
    if not path or path == "-":
        return {}
    rows = read_table(path)
    header = rows[0]
    id_index = field_index(header, ("id", "source_id"))
    url_index = field_index(header, ("url", "source_url", "link"))
    if id_index is None or url_index is None:
        raise ValueError(f"no id and url columns in {path}")
    urls = {}
    for row in rows[1:]:
        key, url = cell(row, id_index).strip(), cell(row, url_index).strip()
        if key and url:
            urls[key] = url
    return urls


def split_refs(text):
    return [part for part in re.split(r"[,;\s]+", text or "") if part]


def claim_url(claim, source_urls):
    """A URL the claim carries itself, else one its source ids resolve to."""
    for key in ("url", "source_ids"):
        for part in split_refs(claim[key]):
            if re.match(r"https?://", part, re.I):
                return part
    for source_id in split_refs(claim["source_ids"]):
        if source_urls.get(source_id):
            return source_urls[source_id]
    return ""


def names_denominator(claim):
    value = claim["denominator"].strip()
    if value and value.lower() not in ("everyone", "all", "total", "n/a", "na", "none", "-", "unstated"):
        return True
    return bool(DENOMINATOR_PHRASE.search(claim["claim"] + " " + claim["quote"]))


def is_rate_claim(claim):
    flag = claim["rate"].strip().lower()
    if flag:
        return flag in ("yes", "true", "1", "y", "rate", "rate claim")
    if claim["denominator"].strip():
        return True
    text = claim["claim"] + " " + claim["value"]
    return bool(PERCENT.search(text) or RATE_WORD.search(text))


def score_manifest(path, sources_path):
    """(counts, "") for the manifest, or (None, why it cannot be scored)."""
    try:
        rows = read_table(path)
    except (OSError, ValueError) as exc:
        return None, f"no readable manifest at {path}: {exc}"
    header = rows[0]
    if field_index(header, MANIFEST_ALIASES["claim"]) is None:
        return None, f"manifest at {path} has no claim column"
    indexes = {key: field_index(header, names) for key, names in MANIFEST_ALIASES.items()}
    claims = []
    for row in rows[1:]:
        claim = {key: cell(row, indexes[key]).strip() for key in MANIFEST_ALIASES}
        if claim["claim"] or claim["value"] or claim["quote"]:
            claims.append(claim)
    if not claims:
        return None, f"manifest at {path} has no claim rows"
    # A source id resolves only through the index. Without one the claim would be counted unsourced for lack of a
    # file, not for lack of provenance, so the share is n/a with the reason. A manifest carrying its own URLs scores.
    if not sources_path or sources_path == "-":
        if any(split_refs(claim["source_ids"]) and not claim_url(claim, {}) for claim in claims):
            return None, f"manifest at {path} cites source ids but no source index was supplied (--sources)"
    try:
        source_urls = read_source_urls(sources_path)
    except (OSError, ValueError) as exc:
        return None, f"no readable source index at {sources_path}: {exc}"
    sourced = sum(bool(claim_url(claim, source_urls)) and bool(claim["quote"]) for claim in claims)
    rates = [claim for claim in claims if is_rate_claim(claim)]
    named = sum(names_denominator(claim) for claim in rates)
    return {"claims": len(claims), "sourced": sourced, "rates": len(rates), "named": named}, ""


def number_of(text):
    """A cell as a number, with a trailing % divided by 100 and grouping commas removed."""
    value = str(text).strip().replace(",", "")
    if not value:
        raise ValueError("empty cell")
    percent = value.endswith("%")
    if percent:
        value = value[:-1]
    if value.startswith("$"):
        value = value[1:]
    try:
        number = float(value)
    except ValueError:
        raise ValueError(f"not a number: {text!r}")
    return number / 100 if percent else number


def eval_expression(expression, values):
    """Arithmetic over the row's other columns by header name. Only + - * / and parentheses are allowed."""
    try:
        tree = ast.parse(expression, mode="eval")
    except SyntaxError as exc:
        raise ValueError(f"unreadable formula {expression!r}: {exc.msg}")
    for node in ast.walk(tree):
        if not isinstance(node, SAFE_NODES):
            raise ValueError(f"unsupported token {type(node).__name__} in {expression!r}")

    def walk(node):
        if isinstance(node, ast.Expression):
            return walk(node.body)
        if isinstance(node, ast.Constant) and isinstance(node.value, (int, float)):
            return float(node.value)
        if isinstance(node, ast.Name):
            name = safe_name(node.id)
            if name not in values:
                raise ValueError(f"unknown column {node.id} in {expression!r}")
            return number_of(values[name])
        if isinstance(node, ast.UnaryOp):
            value = walk(node.operand)
            return -value if isinstance(node.op, ast.USub) else value
        if isinstance(node, ast.BinOp):
            left, right = walk(node.left), walk(node.right)
            if isinstance(node.op, ast.Add):
                return left + right
            if isinstance(node.op, ast.Sub):
                return left - right
            if isinstance(node.op, ast.Mult):
                return left * right
            if isinstance(node.op, ast.Div):
                if right == 0:
                    raise ValueError("division by zero")
                return left / right
        raise ValueError(f"unsupported expression {expression!r}")
    return walk(tree)


def column_letter(index):
    letters = ""
    index += 1
    while index:
        index, remainder = divmod(index - 1, 26)
        letters = chr(65 + remainder) + letters
    return letters


def read_workbook_dump(path):
    if path.lower().endswith(".xlsx"):
        import xlsx_dump
        return xlsx_dump.dump(path)
    return open(path, errors="replace").read()


def parse_dump(text):
    """{sheet: [rows]} from xlsx_dump's text, or one unnamed sheet for a plain TSV dump."""
    sheets, name, rows = {}, "Sheet", []
    for line in text.splitlines():
        if line.startswith("## Sheet: "):
            if rows:
                sheets[name] = rows
            name, rows = line[len("## Sheet: "):].strip() or "Sheet", []
        elif line.startswith("(stopped after "):
            continue
        elif line.strip():
            rows.append(line.split("\t"))
    if rows:
        sheets[name] = rows
    return sheets


def score_workbook(path):
    """(reproduced/rows and every mismatch by cell, "") or (None, why it cannot be scored).

    A checked row has a Formula (or Computation) cell: "Target = expression" over other columns by header name, or
    just the expression when the sheet has a Value, Rate, Result, Computed or Stored column. A cell that does not
    recompute is listed as Sheet!D2 with its stored and computed values, never silently skipped."""
    if not path or path == "-":
        return None, "no workbook on record"
    try:
        text = read_workbook_dump(path)
    except (OSError, ValueError) as exc:
        return None, f"no readable workbook at {path}: {exc}"
    reproduced = checked = 0
    mismatches = []
    for sheet, rows in parse_dump(text).items():
        if not rows:
            continue
        header = rows[0]
        formula_index = field_index(header, ("formula", "computation"))
        if formula_index is None:
            continue
        names = [safe_name(name) for name in header]
        value_index = next((i for i, name in enumerate(names)
                            if name in ("value", "rate", "result", "computed", "stored")), None)
        for number, row in enumerate(rows[1:], start=2):
            text_value = cell(row, formula_index).strip()
            if not text_value:
                continue
            checked += 1
            if text_value.startswith("="):
                text_value = text_value[1:]
            if "=" in text_value:
                target, expression = text_value.split("=", 1)
                target, expression = target.strip(), expression.strip()
            else:
                target, expression = "", text_value
            target_name = safe_name(target) if target else ""
            target_index = names.index(target_name) if target_name in names else value_index
            if target_index is None:
                mismatches.append(f"{sheet}!{column_letter(formula_index)}{number}: no value column")
                continue
            stored_text = cell(row, target_index)
            values = {names[i]: cell(row, i) for i in range(len(header))
                      if i != formula_index and names[i] and cell(row, i).strip()}
            try:
                computed = eval_expression(expression, values)
                stored = number_of(stored_text)
            except ValueError as exc:
                mismatches.append(f"{sheet}!{column_letter(target_index)}{number}: {exc}")
                continue
            if math.isclose(stored, computed, rel_tol=1e-9, abs_tol=1e-9):
                reproduced += 1
            else:
                mismatches.append(f"{sheet}!{column_letter(target_index)}{number}: "
                                  f"stored {stored_text} computed {computed:g}")
    if checked == 0:
        return None, f"workbook at {path} has no rows with a formula"
    return {"rows": checked, "reproduced": reproduced, "mismatches": mismatches}, ""


def read_review(path):
    """(verdict, "") from a ws review-doc record, or ("", why there is none)."""
    if not path or path == "-":
        return "", "no review on record"
    if not os.path.exists(path):
        return "", f"no review at {path}"
    try:
        record = json.load(open(path))
    except (OSError, ValueError) as exc:
        return "", f"review at {path} is not readable JSON: {exc}"
    verdict = str(record.get("verdict") or "").strip()
    if not verdict:
        return "", f"review at {path} has no verdict"
    return verdict, ""


def clear_research(row):
    for key in RESEARCH_COLS:
        row[key] = ""


def score_line(row, claims, arithmetic, verdict, reasons):
    parts = [f"requests={row.get('turns') or 'n/a'}",
             f"wall_minutes={row.get('minutes') or 'n/a'}",
             f"peak_context={row.get('peak_context') or 'n/a'}",
             f"sourced={claims['sourced']}/{claims['claims']}" if claims else "sourced=n/a",
             f"denominators={claims['named']}/{claims['rates']}" if claims and claims["rates"] else "denominators=n/a",
             f"arithmetic={arithmetic['reproduced']}/{arithmetic['rows']}" if arithmetic else "arithmetic=n/a",
             f"review={verdict or 'n/a'}"]
    if arithmetic and arithmetic["mismatches"]:
        parts.insert(-1, "mismatches=" + "; ".join(arithmetic["mismatches"]))
    print("bench: score " + row["run"] + " " + " ".join(parts))
    if reasons:
        print("bench: score n/a: " + "; ".join(reasons))


def score_run(path, run, events_path, manifest, sources, workbook, review):
    reasons = []
    with locked(path):
        rows = read_tsv(path, RUNS_COLS)
        mine = [row for row in rows if row["run"] == run]
        if not mine:
            sys.exit(f"bench: no row for run {run} in {path}")
        row = mine[0]
        clear_research(row)
        if events_path and events_path != "-":
            if os.path.exists(events_path):
                measures = run_metrics(events_path)
                row.update({key: measures[key] for key in METRIC_KEYS if measures[key] != ""})
            else:
                reasons.append(f"events: no log at {events_path}")
        claims, claim_note = (None, "no manifest on record")
        if manifest and manifest != "-":
            claims, claim_note = score_manifest(manifest, sources)
        if claims:
            row.update({"sourced_claims": str(claims["sourced"]), "claims_total": str(claims["claims"]),
                        "rates_with_denominator": str(claims["named"]), "rate_claims": str(claims["rates"])})
            if not claims["rates"]:
                reasons.append("denominator: manifest has no rate claims")
        else:
            reasons.append(f"sourced: {claim_note}")
            reasons.append(f"denominator: {claim_note}")
        arithmetic, arithmetic_note = (None, "no workbook on record")
        if workbook and workbook != "-":
            arithmetic, arithmetic_note = score_workbook(workbook)
        if arithmetic:
            row.update({"arith_reproduced": str(arithmetic["reproduced"]), "arith_rows": str(arithmetic["rows"]),
                        "arith_mismatches": "; ".join(arithmetic["mismatches"])})
        else:
            reasons.append(f"arithmetic: {arithmetic_note}")
        verdict, review_note = read_review(review)
        row["doc_verdict"] = verdict
        if not verdict:
            reasons.append(f"review: {review_note}")
        row["research_na"] = "; ".join(reasons)
        # A research run has no test gate to finish it: scoring its own evidence is what makes the row done, so the
        # report does not leave a scored run out as unfinished.
        row["state"] = "done"
        write_tsv(path, RUNS_COLS, rows)
    score_line(row, claims, arithmetic, verdict, reasons)


# --- report ---------------------------------------------------------------------------------------------------

def number(value):
    text = str(value).strip()
    if text.startswith("~"):
        text = text[1:]  # an estimated cost keeps its marker in the row; its mean is still a number
    try:
        return float(text)
    except (TypeError, ValueError):
        return None


def mean(values):
    values = [v for v in values if v is not None]
    return sum(values) / len(values) if values else None


def metric_missing(value, key):
    """Whether a measure is absent: no number, or a telemetry zero, which a run that always takes at least one model
    call cannot report, so the report reads it as a log without that measure rather than a real count."""
    number_value = number(value)
    return number_value is None or (key in TELEMETRY_KEYS and not number_value)


def measure(row, key):
    return None if metric_missing(row[key], key) else number(row[key])


def claimed(row):
    """Items a row claims met: check-result's count when it graded any, else the row's own dw_met.

    A row with neither is unknown (None), never 0: a plain run answers no done-when, so there is nothing to score."""
    value = number(row.get("dw_claimed"))
    if value is not None:
        return value
    return number(row.get("dw_met"))


def done_when_rate(rows, key):
    """Share of the done-when items of the rows that have this count; a row with no graded lines is left out."""
    known = [r for r in rows if number(r.get(key)) is not None]
    total = sum(number(r["dw_total"]) or 0 for r in known)
    return sum(number(r[key]) for r in known) / total if total else None


def claimed_rate(rows):
    """Share of the done-when items claimed met, over the rows that have a total; a run with none is unknown."""
    known = [r for r in rows if number(r["dw_total"]) is not None]
    total = sum(number(r["dw_total"]) for r in known)
    return sum(claimed(r) or 0 for r in known) / total if total else None


def done_when_text(rows):
    """One task's done-when, claimed beside confirmed; n/a when nothing graded it (a plain run)."""
    rows = [r for r in rows if number(r["dw_total"]) is not None]
    if not rows:
        return "done-when n/a"
    total = sum(int(number(r["dw_total"]) or 0) for r in rows)
    known = [r for r in rows if number(r.get("dw_confirmed")) is not None]
    said = f"done-when claimed {sum(int(claimed(r) or 0) for r in rows)}/{total}"
    if not known:
        return f"{said} confirmed n/a inferred n/a"
    confirmed = sum(int(number(r["dw_confirmed"])) for r in known)
    inferred = sum(int(number(r["dw_inferred"])) for r in known)
    return f"{said} confirmed {confirmed}/{sum(int(number(r['dw_total']) or 0) for r in known)} inferred {inferred}"


def per_run_quality(row):
    """A measure left empty (a recorded run's tests after a later round, a run not reviewed) is unknown, not a zero."""
    met, total = number(row["dw_met"]), number(row["dw_total"])
    return {"tests passed": None if row["tests"] == "" else 1.0 if row["tests"] == "pass" else 0.0,
            "done-when met": met / total if total else None,
            "merge verdicts": None if row["verdict"] in ("", UNREVIEWED, UNREVIEWABLE) else 1.0 if row["verdict"] == "merge" else 0.0}


def arm_rate(rows, rate):
    if rate == "done-when met":
        total = sum(number(r["dw_total"]) or 0 for r in rows)
        return sum(number(r["dw_met"]) or 0 for r in rows) / total if total else None
    return mean(per_run_quality(r)[rate] for r in rows)


def trial_spread(rows, rate):
    """Mean over tasks of the range between one arm's trials of a task: how much a rate moves by chance alone."""
    by_task = {}
    for r in rows:
        value = per_run_quality(r)[rate]
        if value is not None:
            by_task.setdefault(r["task"], []).append(value)
    ranges = [max(v) - min(v) for v in by_task.values() if len(v) > 1]
    return sum(ranges) / len(ranges) if ranges else 0.0


def teeth_counts(rows):
    """ok/toothless/n-a over the rows that have a teeth verdict; "-" when none does (old rows, not reviewed)."""
    values = [r.get("teeth", "") for r in rows if r.get("teeth", "")]
    if not values:
        return "-"
    return f"{values.count('ok')}/{values.count('toothless')}/{sum(v.startswith('n/a') for v in values)}"


def teeth_errors(rows):
    return sum(r.get("teeth", "").startswith("error") for r in rows)


def fmt(value, kind="", missing=MISSING):
    if value is None:
        return missing
    if kind == "%":
        return f"{100 * value:.0f}%"
    if kind == "$":
        return f"{value:.2f}"
    return f"{value:.1f}" if abs(value) < 100 else f"{value:.0f}"


def spread_text(values, missing=MISSING):
    values = [v for v in values if v is not None]
    if not values:
        return missing
    return f"{fmt(mean(values))} [{fmt(min(values))}-{fmt(max(values))}]"


def read_arms(path):
    """label -> (agent, model, temp, top_p, effort, steps) from an arms.tsv. Old rows lack the last fields; an empty
    agent or model is what dispatch chose (WS_AGENT, then WS_MODEL or the corpus flags), shown as "default"."""
    info = {}
    if os.path.exists(path):
        for line in open(path).read().splitlines():
            fields = line.split("\t") + [""] * len(ARMS_COLS)
            if fields[0] and fields[0] != "label":
                info[fields[0]] = (fields[3] or "default", fields[4] or "default", fields[5], fields[6], fields[7],
                                   fields[8])
    return info


def research_scored(row):
    return any(row.get(key, "") for key in RESEARCH_COLS)


def research_reasons(rows):
    reasons = []
    for row in rows:
        reasons += [part.strip() for part in (row.get("research_na") or "").split(";") if part.strip()]
    return reasons


def research_text(rows):
    """One arm's four research numbers, with each missing measure's reason instead of a zero.

    An old row carries none of the research columns: it reads as "-" (not scored), not as n/a. A scored row with a
    missing manifest, workbook or review says why, so the report never turns an absent file into 0/0."""
    scored = [row for row in rows if research_scored(row)]
    if not scored:
        return "-"
    reasons = research_reasons(scored)

    def reason(label, fallback):
        for text in reasons:
            if text.lower().startswith(label + ":"):
                return text.split(":", 1)[1].strip()
        return fallback

    def total(key):
        return sum(int(number(row.get(key)) or 0) for row in scored)

    parts = [f"req {fmt(mean(measure(row, 'turns') for row in scored), '', 'n/a')}",
             f"wall {fmt(mean(number(row.get('minutes')) for row in scored), '', 'n/a')} min",
             f"peak {fmt(mean(measure(row, 'peak_context') for row in scored), '', 'n/a')}"]
    claims, sourced = total("claims_total"), total("sourced_claims")
    if claims:
        parts.append(f"src {sourced}/{claims} ({100 * sourced / claims:.0f}%)")
    else:
        parts.append(f"src n/a ({reason('sourced', 'not scored')})")
    rates, named = total("rate_claims"), total("rates_with_denominator")
    if rates:
        parts.append(f"den {named}/{rates} ({100 * named / rates:.0f}%)")
    else:
        parts.append(f"den n/a ({reason('denominator', 'no rate claims')})")
    rows_checked, reproduced = total("arith_rows"), total("arith_reproduced")
    mismatches = [part.strip() for row in scored for part in (row.get("arith_mismatches") or "").split(";")
                  if part.strip()]
    if rows_checked:
        parts.append(f"arith {reproduced}/{rows_checked}" + (f" ({', '.join(mismatches)})" if mismatches else ""))
    else:
        parts.append(f"arith n/a ({reason('arithmetic', 'not scored')})")
    verdicts = {}
    for row in scored:
        verdict = row.get("doc_verdict", "").strip()
        if verdict:
            verdicts[verdict] = verdicts.get(verdict, 0) + 1
    if verdicts:
        parts.append("rev " + ", ".join(f"{verdict} {count}" for verdict, count in sorted(verdicts.items())))
    else:
        parts.append(f"rev n/a ({reason('review', 'no review on record')})")
    return "; ".join(parts)


def research_mismatches(rows):
    return [part.strip() for row in rows for part in (row.get("arith_mismatches") or "").split(";") if part.strip()]


def report(title, rows, baseline, arm_info):
    done = [r for r in rows if r["state"] == "done"]
    unfinished = len(rows) - len(done)
    arms = list(dict.fromkeys(r["arm"] for r in done))
    print(f"== {title} ({len(done)} runs{f', {unfinished} not finished and left out' if unfinished else ''})")
    if not arms:
        print("no finished runs")
        return
    default_arm = ("default", "default", "", "", "", "")
    agent_of = {a: arm_info.get(a, default_arm)[0] for a in arms}
    model_of = {a: arm_info.get(a, default_arm)[1] for a in arms}
    temp_of = {a: arm_info.get(a, default_arm)[2] for a in arms}
    top_p_of = {a: arm_info.get(a, default_arm)[3] for a in arms}
    effort_of = {a: arm_info.get(a, default_arm)[4] for a in arms}
    steps_of = {a: arm_info.get(a, default_arm)[5] for a in arms}
    tilde = any(str(r.get("cost", "")).startswith("~") for r in done)
    print("cost $ is as each agent reports it"
          + ("; OpenCode's step costs are OpenCode Go's notional per-token prices, not what the subscription charges"
             if "opencode" in agent_of.values() else "")
          + ("; a cost recorded with ~ is priced from token classes at WS_ALLOWANCE_PRICES, a measure for comparison, "
             "not the subscription's bill" if tilde else ""))
    if RECORDED in arms:
        print(f"arm {RECORDED}: the corpus tasks' first runs as recorded, not replayed; their tests and review verdict "
              "are known only where no later round followed")
    for arm in arms:
        if all(r["verdict"] == UNREVIEWED for r in done if r["arm"] == arm):
            print(f"arm {arm}: not reviewed (no judge), so its merge verdicts and blocking columns are empty by choice")
        # A plain run answers no result contract, so its row has no done-when to score; a recorded first run that
        # graded none has none on record. Say so instead of reading 0; a full-contract run always keeps a number.
        if not any(number(r["dw_total"]) is not None for r in done if r["arm"] == arm):
            print(f"arm {arm}: no run answers a done-when (n/a): a plain run answers no result contract, and a "
                  "recorded first run that graded none has none on record")
        unreviewable = sum(r["verdict"] == UNREVIEWABLE for r in done if r["arm"] == arm)
        if unreviewable:
            print(f"arm {arm}: {unreviewable} run(s) unreviewable (they could not be reviewed from their saved "
                  "patch), left out of the merge verdict rate")
    base = baseline or arms[0]
    by_arm = {a: [r for r in done if r["arm"] == a] for a in arms}
    tasks = list(dict.fromkeys(r["task"] for r in done))
    n = min(len(v) for v in by_arm.values())
    trials = max(len([r for r in by_arm[a] if r["task"] == t]) for a in arms for t in tasks)
    print(f"baseline arm: {base}" + ("" if base in by_arm else " (no runs here; nothing to compare)"))
    print(f"n = {n} runs per arm ({len(tasks)} tasks, up to {trials} trials each)"
          + (": n is small, so a gap within the trial spread is noise, and one beyond it is a reason to look, not proof"
             if n < SMALL_N else ""))
    width = max(12, *(len(text) + 2 for a in arms for text in (a, agent_of[a], model_of[a])))
    head = lambda label: print(f"  {label:<22}" + "".join(f"{a:>{width}}" for a in arms))
    line = lambda label, values: print(f"  {label:<22}" + "".join(
        f"{v:>{width}}" if len(str(v)) <= width else f" {v}" for v in values))
    print("quality (done-when confirmed: check-result found the cited evidence, or the item named no file to check; "
          "inferred: met with nothing run)")
    head("")
    line("agent", [agent_of[a] for a in arms])
    line("model", [model_of[a] for a in arms])
    if any(temp_of.values()):
        line("temperature", [temp_of[a] or "-" for a in arms])
    if any(top_p_of.values()):
        line("top_p", [top_p_of[a] or "-" for a in arms])
    if any(effort_of.values()):
        line("effort", [effort_of[a] or "-" for a in arms])
    if any(steps_of.values()):
        line("steps", [steps_of[a] or "-" for a in arms])
    line("tests passed", [fmt(arm_rate(by_arm[a], "tests passed"), "%") for a in arms])
    line("done-when claimed", [fmt(claimed_rate(by_arm[a]), "%", "n/a") for a in arms])
    line("done-when confirmed", [fmt(done_when_rate(by_arm[a], "dw_confirmed"), "%", "n/a") for a in arms])
    line("done-when inferred", [fmt(done_when_rate(by_arm[a], "dw_inferred"), "%", "n/a") for a in arms])
    line("merge verdicts", [fmt(arm_rate(by_arm[a], "merge verdicts"), "%") for a in arms])
    line("blocking/run", [fmt(mean(number(r["blocking"]) for r in by_arm[a])) for a in arms])
    line("teeth ok/toothless/n-a", [teeth_counts(by_arm[a]) for a in arms])
    errors = {a: teeth_errors(by_arm[a]) for a in arms}
    if any(errors.values()):
        line("teeth error", [str(errors[a]) if errors[a] else "-" for a in arms])
    print(f"  {'research score':<22}" + "".join(f" {research_text(by_arm[a]):>{width - 1}}" for a in arms))
    for arm in arms:
        cells = research_mismatches(by_arm[arm])
        if cells:
            print(f"  research arithmetic mismatch ({arm}): {', '.join(cells)}")
    print("cost (mean per run)")
    absent = []
    for key, label, kind in (("turns", "turns", ""), ("peak_context", "peak context", ""), ("mean_context", "mean context", ""),
                             ("output_tokens", "output tokens", ""), ("cache_reads", "cache reads", ""),
                             ("cost", "cost $", "$"), ("minutes", "minutes", ""), ("denied", "denied calls", ""),
                             ("calls", "calls", "")):
        line(label, [fmt(mean(measure(r, key) for r in by_arm[a]), kind) for a in arms])
        if any(any(measure(r, key) is None for r in by_arm[a]) for a in arms):
            absent.append(f"{label} ({METRIC_REASONS[key]})")
    # One decimal: the same measure the 8-field bench reads as calls per merged branch. The denominator is every
    # merged run, not only those carrying a count: a mixed arm must not print its new subset's average as if the old
    # merges had no calls, so any merge without one turns the cell into its own count.
    calls_merge = []
    for arm in arms:
        merged = [r for r in by_arm[arm] if r["verdict"] == "merge"]
        recorded = [measure(r, "calls") for r in merged]
        without = sum(1 for value in recorded if value is None)
        if not merged:
            calls_merge.append("n/a (no merged run)")
        elif without:
            calls_merge.append(f"n/a ({without} merged runs without a count)")
        else:
            calls_merge.append(f"{mean(recorded):.1f}")
    line("calls/merge", calls_merge)
    if any(arm_rate(by_arm[a], "merge verdicts") is None for a in arms):
        absent.append("merge verdicts (no reviewed run)")
    if any(arm_rate(by_arm[a], "tests passed") is None for a in arms):
        absent.append("tests passed (no graded tests)")
    if absent:
        print("  unmeasured (?): " + "; ".join(absent))
    if base in by_arm:
        for arm in arms:
            if arm == base:
                continue
            for rate in ("tests passed", "done-when met", "merge verdicts"):
                ours, theirs = arm_rate(by_arm[arm], rate), arm_rate(by_arm[base], rate)
                if ours is None or theirs is None:
                    continue
                spread = max(trial_spread(by_arm[arm], rate), trial_spread(by_arm[base], rate))
                if theirs - ours > spread + 1e-9:
                    print(f"quality drop: {arm} vs {base}: {rate} {fmt(ours, '%')} against {fmt(theirs, '%')} "
                          f"(lower by {100 * (theirs - ours):.0f} points; trial spread {100 * spread:.0f} points)")
        if trials < 2:
            print("one trial per task: the trial spread is unknown, so any gap is reported")
    print("per task (cost: mean [min-max] over trials)")
    for task in tasks:
        print(f"  {task}")
        for arm in arms:
            mine = [r for r in by_arm[arm] if r["task"] == task]
            if not mine:
                continue
            passed = sum(r["tests"] == "pass" for r in mine)
            tested = sum(r["tests"] != "" for r in mine)
            merges = sum(r["verdict"] == "merge" for r in mine)
            reviewed = sum(r["verdict"] not in ("", UNREVIEWED, UNREVIEWABLE) for r in mine)
            blocking = mean(number(r["blocking"]) for r in mine)
            print(f"    {arm} ({agent_of[arm]} {model_of[arm]}): tests {passed}/{tested}  {done_when_text(mine)}  merge {merges}/{reviewed}  "
                  f"blocking {fmt(blocking)}  cost $ {spread_text([number(r['cost']) for r in mine])}  "
                  f"turns {spread_text([measure(r, 'turns') for r in mine])}  "
                  f"peak context {spread_text([measure(r, 'peak_context') for r in mine])}  "
                  f"minutes {spread_text([number(r['minutes']) for r in mine])}")


def report_all(args):
    baseline = None
    if args[:1] == ["--baseline"]:
        baseline, args = args[1], args[2:]
    if not args:
        sys.exit("usage: bench.py report [--baseline ARM] <slug>=<runs.tsv>...")
    pooled, pooled_arms = [], {}
    for arg in args:
        slug, path = arg.split("=", 1)
        rows = read_tsv(path, RUNS_COLS)
        bench_dir = os.path.dirname(path)
        for row in rows:
            row.update(done_when_counts(os.path.join(os.path.dirname(bench_dir), row["run"] + ".result.txt")))
        arm_info = read_arms(os.path.join(bench_dir, "arms.tsv"))
        # The recorded first runs join the report only as the baseline asked for; bench.sh writes them just before.
        if baseline == RECORDED:
            rows = read_tsv(os.path.join(bench_dir, "recorded.tsv"), RECORDED_COLS) + rows
            arm_info.update(read_arms(os.path.join(bench_dir, "recorded-arms.tsv")))
        report(slug, rows, baseline, arm_info)
        pooled += [dict(r, task=f"{slug}/{r['task']}") for r in rows]
        pooled_arms.update(arm_info)
        print()
    if len(args) > 1:
        report("total", pooled, baseline, pooled_arms)


def main(argv):
    if not argv:
        sys.exit(__doc__)
    command, args = argv[0], argv[1:]
    if command == "metrics" and len(args) == 1:
        print(metrics_line(args[0]))
    elif command == "corpus-add" and len(args) == 7:
        corpus_add(*args)
    elif command == "runs-get" and len(args) == 4:
        runs_get(*args)
    elif command == "runs-start" and len(args) == 6:
        runs_start(*args)
    elif command == "runs-finish" and len(args) in (7, 8):
        runs_finish(*args)
    elif command == "score" and len(args) == 7:
        score_run(*args)
    elif command == "review-todo" and args:
        review_todo(args[0], args[1:])
    elif command == "review-set" and len(args) in (3, 4, 5):
        review_set(*args)
    elif command == "recorded-add" and len(args) == 7:
        recorded_add(*args)
    elif command == "report":
        report_all(args)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
