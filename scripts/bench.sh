#!/usr/bin/env bash
# Replay A/B of builder instructions: merged tasks run again from their base commit under one or more arms (where
# builder.md and the builder lessons come from, and which agent and model build), several trials each, each run
# graded on its tests, its done-when (a plain run answers none, so its row keeps no done-when count) and a blind
# review (or none, --review none), with its cost beside them.
# Usage: bench.sh [--project slug] add <name>...
#        bench.sh run <slug> --arm <label>=<git-ref|dir>[,agent=A][,model=M][,temp=T][,top_p=P][,effort=E][,steps=N] --arm ... [--review none|claude|opencode]
#                     [--plain] [--trials N] [--parallel P] [--dry-run] [tasks...]
#        bench.sh score <slug> <run> [--events FILE] [--manifest FILE] [--sources FILE] [--workbook FILE] [--review FILE]
#                     [--task NAME] [--arm LABEL] [--trial N] [--base REF]
#        bench.sh report [--baseline <label>|recorded] [--runs DIR] <slug>...
# A research run has no merged tests; bench score reads its events, audit manifest (TSV or Markdown table), sources
# index and workbook dump (xlsx or xlsx_dump text) and writes the four research columns on its row, with n/a and the
# reason for a file it does not have. Its review is a ws review-doc record when one is on file.
# --plain replays every run through dispatch --plain: no result schema, no checked claims and (unless --review says
# otherwise) no review, so an arm measures the model with the harness's result contract and gate removed. The grants,
# deny list, budget, wall-clock timeout, memory cap and evidence runner stay what every other arm gets.
# --review names the judge: none, claude or opencode, passed to review.sh as --agent. It is identical for every arm of
# a bench, and each run's log line and evidence/<run>/judge.txt name it.
# --baseline recorded compares with the corpus tasks' first runs as recorded at the time, without replaying them.
# --runs reads the bench from another runs/ directory (a linked worktree has none of its own).
# Corpus: plans/<slug>/bench/<name>.md (the task as first dispatched) and corpus.tsv. Runs: runs/<slug>/bench/
# runs.tsv (opaque run name -> task, arm, trial, and the run's measures), arms.tsv, arms/, logs/, evidence/<run>/,
# and recorded.tsv with recorded-arms.tsv (rewritten by each report --baseline recorded).
# A git-ref arm is resolved to its commit at the first run and kept in arms.tsv, so a resumed bench replays the
# same instructions after the workspace has moved on.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
# bench.py prices a cost-0 row from its token classes, so it reads the same table and store ws spend is given.
export WS_ALLOWANCE_PRICES WS_ALLOWANCE_DB
PY="$WS/scripts/bench.py"
# The repo whose history holds the task files as dispatched: this workspace (the selftest points it at a scratch repo).
HIST="${WS_TASK_HISTORY:-$WS}"
# The repo an arm's git ref and its builder sheets are read from: this workspace (the selftest points it at a scratch
# repo holding a commit with no sheet, the shape a bad ref leaves).
ARM_REPO="${WS_BENCH_ARM_REPO:-$WS}"
proj=""; [ "${1:-}" = --project ] && { proj="$2"; shift 2; }
sub="${1:-}"; shift || true

# A run's start time as written by dispatch (now_local: "2026-10-16 20:28 MDT"). GNU date reads the US zone names;
# for others the zone is dropped and the time read as local, which is how it was written.
start_epoch() {
  date -d "$1" +%s 2>/dev/null && return
  if [ -n "${WS_TZ:-}" ]; then TZ="$WS_TZ" date -d "${1% *}" +%s 2>/dev/null; else date -d "${1% *}" +%s 2>/dev/null; fi
}

# The first dispatch's record of <name>: a later dispatch (a fix round, a resume) moves it aside as <name>.<stamp>.task.txt.
first_record() {
  local f b first=""
  for f in "$RUNS/$1".*.task.txt; do
    b=$(basename "$f")
    [[ "$b" =~ ^(.+)\.[0-9]{8}T[0-9]{6}Z\.task\.txt$ ]] && [ "${BASH_REMATCH[1]}" = "$1" ] || continue
    if [ -z "$first" ] || [[ "$f" < "$first" ]]; then first="$f"; fi
  done
  echo "${first:-$RUNS/$1.task.txt}"
}

# The dispatch flags a queue gave <name> (gate dropped), shell-quoted on one line.
queue_flags() {
  local q line x flags=""; local -a qf
  # The archive first, so a live queue still wins a step name that appears in both.
  for q in "$WS/plans/$SLUG"/archive/*.queue "$WS/plans/$SLUG"/*.queue; do
    [ -f "$q" ] || continue
    line=$(awk -v n="$1" '$1==n' "$q" | tail -1); [ -n "$line" ] || continue
    set -f; eval "qf=( $line )"; set +f; flags=""
    for x in "${qf[@]:2}"; do [ "$x" = gate ] || flags+="$(printf '%q ' "$x")"; done
  done
  echo "${flags% }"
}

bench_add() {
  [ $# -gt 0 ] || die "usage: ws bench add <name>..."
  load_project "$proj"
  local name merge base rec task started budget rel ep rev track out jl
  mkdir -p "$WS/plans/$SLUG/bench"
  for name in "$@"; do
    # The newest merge of agent/<name> ("Merge agent/<name>: <title> ..."); awk reads to the end, so git gets no SIGPIPE.
    merge=$(git -C "$PROJECT_PATH" log "$PROJECT_BRANCH" --merges --format='%H %s' | awk -v b="agent/$name" '!f && $2=="Merge" && ($3==b || $3==b":") {print $1; f=1}')
    [ -n "$merge" ] || die "no merge of agent/$name on $PROJECT_BRANCH in $PROJECT_PATH"
    # The branch's base is where it started: main at merge time can hold commits gained after the branch started,
    # and a replay from there would rebuild the branch on top of changes it never saw.
    base=$(git -C "$PROJECT_PATH" merge-base "$(git -C "$PROJECT_PATH" rev-parse "$merge^1")" "$(git -C "$PROJECT_PATH" rev-parse "$merge^2")") \
      || die "no merge base for $merge in $PROJECT_PATH"
    rec=$(first_record "$name"); [ -f "$rec" ] || die "no dispatch record for $name (runs/$SLUG/$name.task.txt)"
    task=$(sed -n 's/^task=//p' "$rec"); started=$(sed -n 's/^started=//p' "$rec"); budget=$(sed -n 's/^budget=//p' "$rec")
    [ -n "$task" ] && [ -n "$started" ] && [ -n "$budget" ] || die "$rec lacks task=, started= or budget="
    case "$task" in "$HIST"/*) rel="${task#"$HIST"/}" ;; */plans/*) rel="plans/${task##*/plans/}" ;; *) die "task $task is not a workspace plan" ;; esac
    ep=$(start_epoch "$started") || die "cannot read the start time '$started' in $rec"
    # The task file as it stood when the run started: its last commit up to the end of that minute.
    rev=$(git -C "$HIST" log -1 --format=%H --before="$(date -d "@$((ep + 59))" --iso-8601=seconds)" -- "$rel")
    if [ -z "$rev" ]; then
      rev=$(git -C "$HIST" log --diff-filter=A --format=%H -- "$rel" | tail -1)
      [ -n "$rev" ] || die "$rel was never committed; its text at dispatch is unknown"
      note "$rel was first committed after $name started; taking its first committed version"
    fi
    out="$WS/plans/$SLUG/bench/$name.md"
    git -C "$HIST" show "$rev:$rel" > "$out" || die "cannot read $rel at $rev"
    track=full; grep -qi 'track: *light' "$out" && track=light
    jl="${rec%.task.txt}.jsonl"
    [ -f "$jl" ] || { note "no transcript $jl; the original's cost, turns and context are left empty"; jl=""; }
    python3 "$PY" corpus-add "$WS/plans/$SLUG/bench/corpus.tsv" "$name" "$base" "$budget" "$track" "$(queue_flags "$name")" "$jl" || die "corpus write failed"
    echo "added $name: base $(short "$base"), budget \$$budget, $track track, task from $(git -C "$HIST" rev-parse --short "$rev"):$rel"
  done
}

# Wait while any project's merge holds its lock (merge.sh keeps the lock file afterwards, so the lock is tested, not
# the file): a replay's builder and tests would slow that merge's test gate. WS_BENCH_LOCKS (a glob) lets the selftest
# point the wait at scratch locks, since it runs inside a merge's test gate while that merge holds its own lock.
wait_for_merges() {
  local f held said="" locks="${WS_BENCH_LOCKS:-$WS/runs/*/merge.lock}"
  while :; do
    held=""
    while IFS= read -r f; do [ -f "$f" ] || continue; flock -n "$f" true 2>/dev/null || { held="$f"; break; }; done < <(compgen -G "$locks" || true)
    [ -z "$held" ] && return 0
    [ "$said" = "$held" ] || { echo "bench: waiting for a merge to finish (${held#"$WS"/} is held)"; said="$held"; }
    sleep "${WS_BENCH_POLL:-30}"
  done
}

corpus_field() { awk -F'\t' -v n="$1" -v c="$2" 'NR==1{for(i=1;i<=NF;i++) col[$i]=i; next} $1==n{print $col[c]}' "$CORPUS"; }
# The verdict ws teeth recorded for a run, or empty when it recorded none (not run, or an old run).
teeth_of() { # <run>
  local line
  [ -f "$RUNS/$1.teeth.txt" ] || return 0
  line=$(head -1 "$RUNS/$1.teeth.txt")
  case "$line" in
    "teeth: ok") echo ok ;;
    "teeth: toothless"*) echo toothless ;;
    "teeth: n/a"*) echo "n/a" ;;
    "teeth: error"*) echo error ;;
  esac
}
timeout_for() { # <task> -> minutes: the corpus flags' --timeout, else the track's default (as dispatch decides)
  local tmo; local -a fl
  set -f; eval "fl=( $(corpus_field "$1" flags) )"; set +f
  tmo=""; for ((k = 0; k < ${#fl[@]}; k++)); do [ "${fl[$k]}" = --timeout ] && tmo="${fl[$((k + 1))]:-}"; done
  [ -n "$tmo" ] || { [ "$(corpus_field "$1" track)" = light ] && tmo="$WS_LIGHT_TIMEOUT" || tmo="$WS_DEFAULT_TIMEOUT"; }
  echo "${tmo%m}"
}

# WS_BENCH_HOURS="22-07": inside those hours (WS_TZ, else local time) replays run back to back; outside them, during
# regular development work, the bench waits as long as the last replay took before starting the next, so it runs about
# half as many and leaves the rest of the usage limit to that work. Empty = back to back at any hour.
# WS_BENCH_OUTSIDE=wait: outside the hours no replay starts at all; the bench waits for the window (night only).
in_bench_hours() { # <hour> -> 0 inside the window
  local h=$((10#$1)) from to
  [ -n "${WS_BENCH_HOURS:-}" ] || return 0
  from=$((10#${WS_BENCH_HOURS%-*})); to=$((10#${WS_BENCH_HOURS#*-}))
  if [ "$from" -le "$to" ]; then [ "$h" -ge "$from" ] && [ "$h" -lt "$to" ]; else [ "$h" -ge "$from" ] || [ "$h" -lt "$to" ]; fi
}
# An empty TZ means UTC to date(1), so the local clock is used unless WS_TZ names a zone.
bench_hour() { if [ -n "${WS_TZ:-}" ]; then TZ="$WS_TZ" date +%H; else date +%H; fi; }
bench_last_start=""
wait_for_hours() {
  local now wake; now=$(date +%s)
  if [ "${WS_BENCH_OUTSIDE:-half}" = wait ] && ! in_bench_hours "$(bench_hour)"; then
    echo "bench: outside the bench hours ($WS_BENCH_HOURS): waiting for them"
    until in_bench_hours "$(bench_hour)"; do sleep "${WS_BENCH_POLL:-60}"; done
  elif [ -n "$bench_last_start" ] && ! in_bench_hours "$(bench_hour)"; then
    wake=$((now + now - bench_last_start))
    echo "bench: outside the bench hours ($WS_BENCH_HOURS): half pace, next replay at $(wake_time "$wake")"
    while [ "$(date +%s)" -lt "$wake" ] && ! in_bench_hours "$(bench_hour)"; do sleep "${WS_BENCH_POLL:-60}"; done
  fi
  bench_last_start=$(date +%s)
}

# The Go model a replay's flags would spend, empty for a Claude run. The last of a repeated flag wins, as in dispatch.
replay_model() { # <dispatch flags...>
  local agent="$WS_AGENT" model=""
  while [ $# -gt 0 ]; do
    case "$1" in --agent) agent="${2:-}"; shift ;; --model) model="${2:-}"; shift ;; esac
    shift
  done
  [ "$agent" != opencode ] || echo "${model:-$WS_OPENCODE_MODEL}"
}
# Past the allowance hold no replay starts: the bench waits for the spend to age out, so the allowance stays for
# builders and orchestrators. A meter that fails stops the bench, since nothing then says when to go on.
wait_for_allowance() { # <provider/model, or empty>
  local rc said=""
  [ -n "$1" ] || return 0
  while :; do
    rc=0; allowance_check "$1" || rc=$?
    case "$rc" in
      0) [ -z "$said" ] || echo "bench: $1 is under the allowance hold again"; return 0 ;;
      1) [ -n "$said" ] || echo "bench: waiting: $ALLOWANCE_REASON"; said=1 ;;
      *) echo "bench: stopped: $ALLOWANCE_REASON"; return 1 ;;
    esac
    sleep "${WS_BENCH_POLL:-60}"
  done
}

# run_one's flags for its current task and arm, in fl (the array run_one declares). An arm that names its agent or
# model replaces the first run's --model: a Claude model ID means nothing to OpenCode. Sampling and effort are
# appended, so the arm's setting wins over one the corpus recorded.
run_flags() {
  local -a kept=(); local k
  # ARM_STEPS is passed to dispatch as WS_MAX_STEPS in start_run, not as a flag: the environment is the cap's surface.
  set -f; eval "fl=( $(corpus_field "$task" flags) )"; set +f
  if [ -n "${ARM_AGENT[$arm]}${ARM_MODEL[$arm]}" ]; then
    for ((k = 0; k < ${#fl[@]}; k++)); do if [ "${fl[$k]}" = --model ]; then k=$((k + 1)); else kept+=("${fl[$k]}"); fi; done
    fl=("${kept[@]}")
    [ -n "${ARM_AGENT[$arm]}" ] && fl+=(--agent "${ARM_AGENT[$arm]}")
    [ -n "${ARM_MODEL[$arm]}" ] && fl+=(--model "${ARM_MODEL[$arm]}")
  fi
  [ -n "${ARM_TEMP[$arm]:-}" ] && fl+=(--temperature "${ARM_TEMP[$arm]}")
  [ -n "${ARM_TOP_P[$arm]:-}" ] && fl+=(--top-p "${ARM_TOP_P[$arm]}")
  [ -n "${ARM_EFFORT[$arm]:-}" ] && fl+=(--effort "${ARM_EFFORT[$arm]}")
}

# The brief one run dispatches. A directory arm may carry its own copy of the corpus task at
# plans/<slug>/bench/<task>.md; when it carries the bench directory but not that file, the arm is half-copied and the
# bench refuses rather than measuring the workspace's brief in its place. A git-ref arm writes only agents/ and
# lessons/, so it has no plans tree and gets the workspace's brief. Args: <arm directory, empty for a git-ref arm> <task>.
# Its callers print the path with the workspace prefix stripped: a bench log can be committed by a test tree, and a
# home path in one fails the release audit.
bench_task_path() { # <dir> <task> -> prints the task file
  local dir="$1" task="$2" own="$1/plans/$SLUG/bench/$2.md"
  if [ -n "$dir" ] && [ -f "$own" ]; then printf '%s\n' "$own"; return 0; fi
  if [ -n "$dir" ] && [ -d "$dir/plans/$SLUG/bench" ]; then
    die "arm brief missing: ${own#"$WS"/} (the arm carries plans/$SLUG/bench/ but not $task.md); refusing to measure the workspace's brief in its place"
  fi
  printf '%s\n' "$WS/plans/$SLUG/bench/$task.md"
}

# Dispatch run_one's $run from the base commit, discarding any earlier attempt's worktree, branch and result.
start_run() {
  local -a stepenv=()
  local task_path
  [ -d "$wt" ] && git -C "$PROJECT_PATH" worktree remove --force "$wt"
  git -C "$PROJECT_PATH" branch -q -D "$(branch_of "$run")" 2>/dev/null
  rm -f "$RUNS/$run.result.txt"
  wait_for_hours
  wait_for_merges
  run_flags
  wait_for_allowance "$(replay_model "${fl[@]}")" || return 1
  [ -n "${ARM_STEPS[$arm]:-}" ] && stepenv=(env "WS_MAX_STEPS=${ARM_STEPS[$arm]}")
  task_path=$(bench_task_path "$dir" "$task") || return 1
  # The corpus holds each task as first dispatched, so an entry that was ungranted then must not drop the arm now:
  # replaying it is the deliberate exception dispatch's --allow-refused records.
  ${stepenv[@]+"${stepenv[@]}"} "$WS/scripts/dispatch.sh" --project "$SLUG" "${fl[@]}" ${plain_flag:+"$plain_flag"} --budget "$budget" --base "$base" --instructions "$dir" --allow-refused "a replay of the task as first dispatched" "$run" "$task_path" >> "$log" 2>&1 \
    || { echo "bench: dispatch of $run failed; see runs/$SLUG/bench/logs/$run.log"; return 1; }
}

# A saved LIMIT result older than this boot (or an hour) may describe a limit that has since ended: replay the run
# from its base. Returns 0 when it replayed, 1 when the result is fresh, 2 when the replay could not start.
replay_if_limit_stale() { # <run>
  limit_result_stale "$RUNS/$1.result.txt" || return 1
  echo "bench: $1's saved usage limit was written before this boot or over an hour ago; replaying it from the base"
  start_run || return 2
}

# A resumed run whose worktree and result exist. A stale usage-limit result is replayed from the base; otherwise the
# run finished before the bench stopped and is graded.
resume_run() { # <run>
  local rc=0
  replay_if_limit_stale "$1" || rc=$?
  case "$rc" in
    0) ;;
    1) echo "bench: $1 finished before the bench stopped; grading it" ;;
    *) return 1 ;;
  esac
}

# run_one's $run: move its worktree's evidence to the bench's, and remove its worktree and branch.
keep_evidence() {
  if [ -d "$wt/.ws-evidence" ]; then rm -rf "$BENCH/evidence/$run"; mkdir -p "$BENCH/evidence"; mv "$wt/.ws-evidence" "$BENCH/evidence/$run"; fi
  mkdir -p "$BENCH/evidence/$run"
}
drop_replay() {
  git -C "$PROJECT_PATH" worktree remove --force "$wt" 2>/dev/null
  git -C "$PROJECT_PATH" branch -q -D "$(branch_of "$run")" 2>/dev/null
}

# One replay: dispatch under the opaque name, wait, fail it if it committed nothing, review (blind: the reviewer sees
# the run name only), test the tip in the worktree, record, then remove the worktree and branch and keep the evidence.
run_one() { # <task> <arm> <trial>
  local task="$1" arm="$2" trial="$3" got run state wt log base budget mins dir task_path tests rc ep wake review teeth="" limits=0 agent model stale_rc; local -a fl review_args=()
  base=$(corpus_field "$task" base); budget=$(corpus_field "$task" budget); dir="$BENCH/arms/$arm"
  task_path=$(bench_task_path "$dir" "$task") || return 1
  got=$(python3 "$PY" runs-get "$TSV" "$task" "$arm" "$trial"); run="${got%%$'\t'*}"; state="${got#*$'\t'}"
  [ "$state" = "done" ] && return 0
  if [ -z "$got" ]; then
    run="bench-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    python3 "$PY" runs-start "$TSV" "$run" "$task" "$arm" "$trial" "$base" || return 1
  fi
  wt="$(worktree_dir "$run")"; log="$BENCH/logs/$run.log"; mkdir -p "$BENCH/logs"
  echo "bench: $run is $task, brief ${task_path#"$WS"/}, arm $arm, trial $trial (log runs/$SLUG/bench/logs/$run.log)"
  if pid_file_alive "$RUNS/$run.pid"; then echo "bench: $run is still running; waiting for it"
  elif [ -d "$wt" ] && [ -f "$RUNS/$run.result.txt" ]; then resume_run "$run"
  else
    # An interrupted start: begin again from the base commit.
    start_run || return 1
  fi
  mins=$(( $(timeout_for "$task") + 15 ))
  while :; do
    "$WS/bin/ws" --project "$SLUG" wait "$run" "$mins" >> "$log" 2>&1; rc=$?
    grep -q '^LIMIT' "$RUNS/$run.result.txt" 2>/dev/null || break
    # A stale result describes a limit that may already be gone: replay it from the base instead of waiting.
    stale_rc=0; replay_if_limit_stale "$run" || stale_rc=$?
    case "$stale_rc" in 0) continue ;; 1) ;; *) return 1 ;; esac
    # A run stopped by the usage limit measures nothing: wait for the reset, then replay it from the base commit.
    ep=$(sed -n 's/^reset_epoch=//p' "$RUNS/$run.result.txt")
    case "$ep" in ''|*[!0-9]*) echo "bench: $run hit the usage limit, reset time unknown; run the bench again after the reset"; return 1 ;; esac
    limits=$((limits + 1)); [ "$limits" -le 3 ] || { echo "bench: $run hit the usage limit 3 times; run the bench again later"; return 1; }
    wake=$((ep + 120)); echo "bench: $run hit the usage limit; replaying it from the base at $(wake_time "$wake")"
    run_flags; read -r agent model <<< "$(dispatch_agent_model "${fl[@]}")"
    wait_for_limit_reset "$ep" "$agent" "$model" "$log"
    start_run || return 1
  done
  [ "$rc" -eq 3 ] && { echo "bench: $run still running after $mins minutes; run the bench again to resume"; return 1; }
  # A replay with no committed change has nothing to grade. It fails here, before tests or a review are spent on it;
  # its row stays unfinished, so the next pass replays it from the base.
  git -C "$wt" diff --quiet "$base" HEAD 2>/dev/null; rc=$?
  if [ "$rc" -ne 1 ]; then
    local reason="it committed nothing, so its saved patch would be empty"
    [ "$rc" -eq 0 ] || reason="git diff from $(short "$base") failed in its worktree (exit $rc), so it has no patch to save"
    echo "bench: $run FAILED: $reason; see runs/$SLUG/$run.result.txt" >&2
    keep_evidence; printf '%s\n' "$reason" > "$BENCH/evidence/$run/empty-patch.txt"
    drop_replay
    return 1
  fi
  review="$RUNS/$run.review.json"
  if [ "$REVIEW" = none ]; then review="-"
  else
    # Teeth first: its verdict goes into the run's review record, and the review reads it when it is for this SHA.
    "$WS/bin/ws" --project "$SLUG" teeth "$run" >> "$log" 2>&1 || true
    teeth=$(teeth_of "$run")
    review_args=(); [ -n "$REVIEW" ] && review_args=(--agent "$REVIEW")
    "$WS/scripts/review.sh" --project "$SLUG" ${review_args[@]+"${review_args[@]}"} "$run" >> "$log" 2>&1
  fi
  if "$WS/scripts/merge.sh" --project "$SLUG" --test-only "$run" >> "$log" 2>&1; then tests=pass; else tests=fail; fi
  python3 "$PY" runs-finish "$TSV" "$run" "$tests" "$RUNS/$run.result.txt" "$review" "$RUNS/$run.jsonl" "$task_path" "$teeth" || return 1
  keep_evidence
  # A research run leaves its audit manifest (and often a workbook dump) in .ws-evidence, which is now beside the
  # row; score it there. A code run has neither, so its research columns stay empty rather than reading as zeros.
  if [ -f "$BENCH/evidence/$run/claims.tsv" ] || [ -f "$BENCH/evidence/$run/audit-manifest.tsv" ]; then
    bench_score "$SLUG" "$run" >> "$log" 2>&1 || true
  fi
  # Which judge graded the run, kept with its evidence so the judge can be named after the fact: the --review value,
  # the reason a run went unreviewed, and the agent review.sh actually used (it prints that line into the log). A plain
  # run with no --review was left unreviewed by --plain, not by --review none.
  nosay="--review none"
  if [ "$REVIEW" = none ] && [ -n "$plain_flag" ] && ! $review_flag; then nosay="--plain with no judge"; fi
  { echo "judge: ${REVIEW:-default}"; [ "$REVIEW" = none ] && echo "review: none, by $nosay"; grep -m1 '^ws: review agent:' "$log" 2>/dev/null || true; } > "$BENCH/evidence/$run/judge.txt"
  # The replay's committed change, kept so it can be graded later (e.g. against the original builder's test files).
  git -C "$wt" diff --binary "$base" HEAD > "$BENCH/evidence/$run/replay.patch" 2>/dev/null
  drop_replay
  if [ "$review" = - ]; then echo "bench: $run done: tests $tests, not reviewed ($nosay), judge none"
  else echo "bench: $run done: tests $tests, review $(jq -r '.verdict // "none"' "$review" 2>/dev/null || echo none) (judge ${REVIEW:-default})"; fi
}

# An arm's instructions under arms/ as dispatch --instructions reads them: written into a temporary directory beside
# the arm's own and moved into place only once every file is there, so a failed copy never leaves a directory that a
# later run mistakes for a complete arm. Args: <label> <source directory, empty for a git ref> <commit of a git ref>.
copy_arm() {
  local label="$1" src="$2" sha="$3" tmp="$BENCH/arms/$1.tmp.$$" f
  mkdir -p "$BENCH/arms" || die "arm $label: cannot create $BENCH/arms"
  rm -rf "$tmp"
  if [ -n "$src" ]; then
    cp -r "$src" "$tmp" || { rm -rf "$tmp"; die "arm $label: cannot copy $src"; }
  else
    mkdir -p "$tmp/agents" "$tmp/lessons" || { rm -rf "$tmp"; die "arm $label: cannot create $tmp"; }
    git -C "$ARM_REPO" show "$sha:agents/builder.md" > "$tmp/agents/builder.md" \
      || { rm -rf "$tmp"; die "arm $label: no agents/builder.md at $sha"; }
    while IFS= read -r f; do
      case "$(basename "$f")" in
        builder*.md) git -C "$ARM_REPO" show "$sha:$f" > "$tmp/$f" || { rm -rf "$tmp"; die "arm $label: cannot read $f at $sha"; } ;;
      esac
    done < <(git -C "$ARM_REPO" ls-tree --name-only "$sha" lessons/)
    [ -f "$tmp/lessons/builder.md" ] || { rm -rf "$tmp"; die "arm $label: no lessons/builder.md at $sha"; }
  fi
  rm -rf "$BENCH/arms/$label"
  mv "$tmp" "$BENCH/arms/$label" || { rm -rf "$tmp"; die "arm $label: cannot move $tmp to $BENCH/arms/$label"; }
}

# Whether a kept arm copy holds the sheets dispatch --instructions reads. A directory arm is accepted with either
# sheet and copy_arm copies such a directory whole, so its copy is complete with either one; copy_arm writes both for
# a git ref, so a ref copy missing either is half-written.
arm_copy_complete() { # <copy> <dir|ref>
  local copy="$1" kind="$2"
  if [ "$kind" = dir ]; then
    [ -f "$copy/agents/builder.md" ] || [ -f "$copy/lessons/builder.md" ]
  else
    [ -f "$copy/agents/builder.md" ] && [ -f "$copy/lessons/builder.md" ]
  fi
}

# An arm's instructions as a directory dispatch --instructions reads. A git ref is written out from the arm repo at
# the commit arms.tsv holds for it; a directory is used as it is, looked up in the caller's directory first and then in
# the workspace (a bench started by `ws bg run` runs from runs/<slug>). Trailing ,agent=<claude|opencode>,
# ,model=<id>, ,temp=<T>, ,top_p=<P>, ,effort=<E> and ,steps=<N> choose the builder, its sampling, its model variant
# and its step cap; without them the arm runs as dispatch decides (Claude unless WS_AGENT says otherwise). arms.tsv:
# label, spec, resolved ref, agent, model, temp, top_p, effort, steps; a row from before arms had an agent has three
# fields and is read as agent claude with the default model and no sampling, one from before effort as having none, and
# one from before steps as uncapped. The spec is kept as it was given, so a resumed bench compares like with like.
resolve_arm() { # <label=spec[,agent=A][,model=M][,temp=T][,top_p=P][,effort=E][,steps=N]> <dry> -> sets ARM_DIR, ARM_AGENT, ARM_MODEL, ARM_TEMP, ARM_TOP_P, ARM_EFFORT, ARM_STEPS [label], prints a description
  local label="${1%%=*}" spec="${1#*=}" dry="$2" kept sha f agent="" model="" temperature="" top_p="" effort="" steps="" key was want kept_temp kept_top kept_effort kept_steps specdir="" relative="" repoword=workspace arm_kind=ref
  [ "$label" != "$1" ] && [ -n "$label" ] && [ -n "$spec" ] || die "an arm is <label>=<git-ref|dir>[,agent=A][,model=M][,temp=T][,top_p=P][,effort=E][,steps=N], not '$1'"
  case "$label" in *[!A-Za-z0-9._-]*) die "bad arm label '$label'" ;; recorded) die "the arm label 'recorded' is the recorded baseline (report --baseline recorded); use another" ;; esac
  while [[ "$spec" =~ ^(.+),(agent|model|temp|top_p|effort|steps)=([^,]*)$ ]]; do
    spec="${BASH_REMATCH[1]}"; key="${BASH_REMATCH[2]}"
    [ -n "${BASH_REMATCH[3]}" ] || die "arm $label: $key= is empty"
    case "$key" in
      agent) [ -z "$agent" ] || die "arm $label: agent= given twice"; agent="${BASH_REMATCH[3]}" ;;
      model) [ -z "$model" ] || die "arm $label: model= given twice"; model="${BASH_REMATCH[3]}" ;;
      temp) [ -z "$temperature" ] || die "arm $label: temp= given twice"; temperature="${BASH_REMATCH[3]}" ;;
      top_p) [ -z "$top_p" ] || die "arm $label: top_p= given twice"; top_p="${BASH_REMATCH[3]}" ;;
      effort) [ -z "$effort" ] || die "arm $label: effort= given twice"; effort="${BASH_REMATCH[3]}" ;;
      steps) [ -z "$steps" ] || die "arm $label: steps= given twice"; steps="${BASH_REMATCH[3]}" ;;
    esac
  done
  [ -z "$temperature" ] || sampling_temperature "arm $label: temp=" "$temperature"
  [ -z "$top_p" ] || sampling_top_p "arm $label: top_p=" "$top_p"
  if [ -n "$steps" ]; then
    case "$steps" in *[!0-9]*) die "arm $label: steps= takes a whole number, not '$steps'" ;; esac
    [ "$steps" -gt 0 ] || die "arm $label: steps= must be positive; leave it off for an uncapped arm"
  fi
  case "${agent:-claude}" in claude|opencode) ;; *) die "arm $label: unknown agent '$agent' (claude or opencode)" ;; esac
  ARM_AGENT[$label]="$agent"; ARM_MODEL[$label]="$model"; ARM_TEMP[$label]="$temperature"; ARM_TOP_P[$label]="$top_p"; ARM_EFFORT[$label]="$effort"; ARM_STEPS[$label]="$steps"
  kept=$(awk -F'\t' -v l="$label" '$1==l' "$BENCH/arms.tsv" 2>/dev/null)
  if [ -n "$kept" ]; then
    was="$(cut -f2 <<< "$kept") agent=$(cut -f4 -s <<< "$kept") model=$(cut -f5 -s <<< "$kept")"
    want="$spec agent=$agent model=$model"
    kept_temp=$(cut -f6 -s <<< "$kept"); kept_top=$(cut -f7 -s <<< "$kept"); kept_effort=$(cut -f8 -s <<< "$kept"); kept_steps=$(cut -f9 -s <<< "$kept")
    # Sampling, effort and steps join the comparison only when either side sets them, so a row from before they
    # existed still reads the same arm.
    if [ -n "$temperature$top_p$kept_temp$kept_top" ]; then
      was+=" temp=$kept_temp top_p=$kept_top"
      want+=" temp=$temperature top_p=$top_p"
    fi
    if [ -n "$effort$kept_effort" ]; then
      was+=" effort=$kept_effort"
      want+=" effort=$effort"
    fi
    if [ -n "$steps$kept_steps" ]; then
      was+=" steps=$kept_steps"
      want+=" steps=$steps"
    fi
    [ "$was" = "$want" ] || die "arm $label was $was in earlier runs, not $want; use another label"
  fi
  # The spec is a directory when it names one, as given or under the workspace, and a git ref in the arm repo
  # otherwise.
  if [ -d "$spec" ]; then
    specdir=$(cd "$spec" && pwd)
    case "$spec" in /*) ;; *) relative="$PWD" ;; esac
  elif [ "${spec#/}" = "$spec" ] && [ -d "$WS/$spec" ]; then
    specdir=$(cd "$WS/$spec" && pwd); relative="$WS"
  fi
  [ -n "$specdir" ] && arm_kind=dir
  # A kept arm's copy is used as it is; a half-written one (a copy that failed) is named here rather than left for
  # dispatch, which would report the copy instead of the real failure.
  if [ -n "$kept" ] && [ -d "$BENCH/arms/$label" ] && ! arm_copy_complete "$BENCH/arms/$label" "$arm_kind"; then
    die "the arm copy at $BENCH/arms/$label is incomplete; remove it to recopy from $spec"
  fi
  if [ -n "$specdir" ]; then
    [ -f "$specdir/agents/builder.md" ] || [ -f "$specdir/lessons/builder.md" ] || die "arm $label: $spec has neither agents/builder.md nor lessons/builder.md"
    ARM_DIR[$label]="$specdir"
    echo "arm $label: directory $specdir${relative:+ (relative to $relative)}${agent:+, agent $agent}${model:+, model $model}${temperature:+, temp $temperature}${top_p:+, top_p $top_p}${effort:+, effort $effort}${steps:+, steps $steps}"
    $dry && return 0
    # Dispatch reads a copy under arms/, taken at the first run: later edits to the directory do not reach a resumed bench.
    [ -n "$kept" ] && [ -d "$BENCH/arms/$label" ] && return 0
    copy_arm "$label" "$specdir" ""
    [ -n "$kept" ] || printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$spec" "${ARM_DIR[$label]}" "$agent" "$model" "$temperature" "$top_p" "$effort" "$steps" >> "$BENCH/arms.tsv"
    return 0
  fi
  if [ -n "$kept" ]; then sha=$(cut -f3 <<< "$kept"); else
    sha=$(git -C "$ARM_REPO" rev-parse --verify -q "$spec^{commit}" 2>/dev/null) || {
      case "$spec" in
        /*) die "arm $label: $spec is not a directory and not a commit in $ARM_REPO" ;;
        *) die "arm $label: $spec is not a directory at $PWD/$spec or $WS/$spec, and not a commit in $ARM_REPO" ;;
      esac
    }
  fi
  # The message names no absolute path: a bench's log can be committed by a test tree, and a home path in one fails
  # the release audit.
  [ "$ARM_REPO" = "$WS" ] || repoword="arm lib"
  echo "arm $label: $repoword $spec at $(git -C "$ARM_REPO" rev-parse --short "$sha")${agent:+, agent $agent}${model:+, model $model}${temperature:+, temp $temperature}${top_p:+, top_p $top_p}${effort:+, effort $effort}${steps:+, steps $steps}"
  $dry && return 0
  [ -n "$kept" ] && [ -d "$BENCH/arms/$label" ] && return 0
  copy_arm "$label" "" "$sha"
  [ -n "$kept" ] || printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$spec" "$sha" "$agent" "$model" "$temperature" "$top_p" "$effort" "$steps" >> "$BENCH/arms.tsv"
}

# A review on Claude needs the CLI signed in. An unsigned one produces no review, or one that names another agent, so
# the bench refuses up front with what `claude auth status` says rather than spending a replay to find out.
review_judge_claude() {
  local st
  command -v claude >/dev/null 2>&1 || die "--review claude needs the Claude CLI, which is not on PATH; use --review opencode or --review none"
  st=$(timeout 15 claude auth status 2>/dev/null) || true
  printf '%s' "$st" | jq -e '.loggedIn == true' >/dev/null 2>&1 \
    || die "--review claude needs a signed-in Claude CLI, and \`claude auth status\` does not say loggedIn: true$(printf '%s' "$st" | head -c 200 | tr '\n' ' ' | sed 's/^/: /'); use --review opencode or --review none"
}

bench_run() {
  local slug="${1:-}"; [ -n "$slug" ] && [ "${slug#-}" = "$slug" ] || die "usage: ws bench run <slug> --arm <label>=<git-ref|dir>[,agent=A][,model=M][,temp=T][,top_p=P][,effort=E][,steps=N] --arm ... [--review none|claude|opencode] [--plain] [--trials N] [--parallel P] [--dry-run] [tasks...]"
  shift
  local trials=1 par=1 dry=false a t tr row total=0 already=0 failed=0 label plain_flag="" holder d pruned=0; local -a arms=() tasks=() rows=()
  # No --review means the install's own judge: review.sh's WS_REVIEW_AGENT, or whatever it picks when that is empty.
  # An empty REVIEW passes no --agent.
  REVIEW="${WS_REVIEW_AGENT:-}"; review_flag=false
  while [ $# -gt 0 ]; do
    case "$1" in --trials) trials="$2"; shift 2 ;; --parallel) par="$2"; shift 2 ;; --arm) arms+=("$2"); shift 2 ;; --review) [ $# -ge 2 ] || die "--review takes none, claude or opencode"; REVIEW="$2"; review_flag=true; shift 2 ;; --plain) plain_flag=--plain; shift ;; --dry-run) dry=true; shift ;; -*) die "unknown flag $1" ;; *) tasks+=("$1"); shift ;; esac
  done
  case "$trials$par" in *[!0-9]*|'') die "--trials and --parallel take whole numbers" ;; esac
  [ "$trials" -ge 1 ] && [ "$par" -ge 1 ] || die "--trials and --parallel are at least 1"
  # review.sh takes claude or opencode as --agent, and nothing when the caller named no judge; no arm may be graded
  # by a judge the bench cannot name.
  case "$REVIEW" in none|claude|opencode|"") ;; *) die "--review takes none, claude or opencode, not '$REVIEW'" ;; esac
  # A plain arm measures the model with the result contract and the gate removed, so it runs unreviewed unless the
  # caller asked for a judge; the tests are still graded.
  if [ -n "$plain_flag" ] && ! $review_flag; then REVIEW=none; fi
  # A Claude judge the caller named needs the CLI signed in; an install whose own WS_REVIEW_AGENT is claude fails at
  # review time as any review would, with review.sh's own message.
  if $review_flag && [ "$REVIEW" = claude ]; then review_judge_claude; fi
  # One arm is enough to compare with the recorded first runs (report --baseline recorded).
  [ ${#arms[@]} -ge 1 ] || die "give at least one arm: --arm <label>=<git-ref|dir>[,agent=A][,model=M][,temp=T][,top_p=P][,effort=E][,steps=N]"
  load_project "$slug"
  CORPUS="$WS/plans/$SLUG/bench/corpus.tsv"; BENCH="$RUNS/bench"; TSV="$BENCH/runs.tsv"
  [ -f "$CORPUS" ] || die "no corpus for $SLUG (ws --project $SLUG bench add <name>)"
  [ ${#tasks[@]} -gt 0 ] || mapfile -t tasks < <(awk -F'\t' 'NR>1{print $1}' "$CORPUS")
  for t in "${tasks[@]}"; do [ -n "$(corpus_field "$t" base)" ] || die "$t is not in plans/$SLUG/bench/corpus.tsv"; done
  $dry || mkdir -p "$BENCH"
  # The run guard is a lock held for the whole run, not a pid file read and then written: two starts in the same
  # instant both read no live pid, both write, and both copy the same arm. A start that finds the lock held names the
  # pid inside it and stops before it touches a copy. A dry run takes no guard and writes nothing.
  if ! $dry; then
    exec 9>>"$BENCH/run.pid" || die "cannot open $BENCH/run.pid for the run guard"
    if ! flock -n 9; then
      holder=$(cat "$BENCH/run.pid" 2>/dev/null); die "a bench is already running for $SLUG${holder:+ (pid $holder)}"
    fi
    echo $$ > "$BENCH/run.pid"; trap 'rm -f "$BENCH/run.pid"' EXIT
    # A copy killed after its mkdir/cp (SIGKILL, OOM) leaves arms/<label>.tmp.<pid> that no later run would remove:
    # the pid is in the name, so a dead one's leftover goes here.
    pruned=0
    for d in "$BENCH"/arms/*.tmp.*; do
      [ -d "$d" ] || continue
      kill -0 "${d##*.}" 2>/dev/null && continue
      rm -rf "$d"; pruned=$((pruned + 1))
    done
    [ "$pruned" = 0 ] || echo "bench: removed $pruned stale arm copy left by a killed run"
  fi
  declare -gA ARM_DIR=() ARM_AGENT=() ARM_MODEL=() ARM_TEMP=() ARM_TOP_P=() ARM_EFFORT=() ARM_STEPS=()
  local -a labels=()
  for a in "${arms[@]}"; do resolve_arm "$a" "$dry" || exit 1; labels+=("${a%%=*}"); done
  [ "$(printf '%s\n' "${labels[@]}" | sort -u | wc -l)" -eq ${#labels[@]} ] || die "two arms share a label"
  # Trial-major, arms alternating within a task: drift over the hours (load, a model change) falls on every arm alike.
  for ((tr = 1; tr <= trials; tr++)); do for t in "${tasks[@]}"; do for label in "${labels[@]}"; do rows+=("$t"$'\t'"$label"$'\t'"$tr"); done; done; done
  total=${#rows[@]}
  if $dry; then
    echo "dry run: $total runs for $SLUG (${#tasks[@]} tasks x ${#labels[@]} arms x $trials trials); nothing is dispatched"
    echo "tests on each tip: ${BENCH_TEST_CMD:-${TEST_CMD:-none configured}}"
    if [ -n "$plain_flag" ]; then
      echo "plain: no result schema, no checked claims, no result check$( [ "$review_flag" = true ] && printf ' and review %s' "$REVIEW" ); grants, deny list, budget, timeout, memory cap and the evidence runner unchanged"
    fi
    for row in "${rows[@]}"; do
      IFS=$'\t' read -r t label tr <<< "$row"
      got=$(python3 "$PY" runs-get "$TSV" "$t" "$label" "$tr")
      [ "${got#*$'\t'}" = "done" ] && { echo "done already: ${got%%$'\t'*} $t arm $label trial $tr"; continue; }
      # The run reads arms/<label> once copied; before that copy the source directory is what it would carry.
      d="$BENCH/arms/$label"; [ -d "$d" ] || d="${ARM_DIR[$label]:-}"
      tp=$(bench_task_path "$d" "$t") || exit 1
      echo "would dispatch ${got:+${got%%$'\t'*}}${got:-bench-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')} task $t brief ${tp#"$WS"/} arm $label trial $tr base $(corpus_field "$t" base) budget \$$(corpus_field "$t" budget) timeout $(timeout_for "$t")m agent ${ARM_AGENT[$label]:-default} model ${ARM_MODEL[$label]:-default}${ARM_TEMP[$label]:+ temp ${ARM_TEMP[$label]}}${ARM_TOP_P[$label]:+ top_p ${ARM_TOP_P[$label]}}${ARM_EFFORT[$label]:+ effort ${ARM_EFFORT[$label]}}${ARM_STEPS[$label]:+ WS_MAX_STEPS=${ARM_STEPS[$label]}} review ${REVIEW:-default}${plain_flag:+ plain}"
    done
    return 0
  fi
  for row in "${rows[@]}"; do IFS=$'\t' read -r t label tr <<< "$row"; [ "$(python3 "$PY" runs-get "$TSV" "$t" "$label" "$tr" | cut -f2)" = "done" ] && already=$((already + 1)); done
  echo "bench: $already of $total runs already done; $((total - already)) to run, $par at a time"
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r t label tr <<< "$row"
    while [ "$(jobs -rp | wc -l)" -ge "$par" ]; do wait -n || failed=1; done
    [ "$failed" = 0 ] || break
    # The run guard's descriptor is not passed on: a detached child that outlived the bench would keep the lock.
    run_one "$t" "$label" "$tr" 9>&- &
  done
  while [ "$(jobs -rp | wc -l)" -gt 0 ]; do wait -n || failed=1; done
  [ "$failed" = 0 ] || die "a run failed (above); fix the cause and run the bench again: finished runs are kept"
  echo "bench: all $total runs done; ws bench report $SLUG"
}

# The corpus tasks' first runs, from the records dispatch kept, as rows of the arm "recorded" in recorded.tsv beside
# runs.tsv: the review is that run's only when no later dispatch of the task followed (review.sh keeps the latest).
write_recorded() { # <slug>
  local name rec stem review out="$WS/runs/$1/bench/recorded.tsv"
  CORPUS="$WS/plans/$1/bench/corpus.tsv"; RUNS="$WS/runs/$1"
  [ -f "$CORPUS" ] || die "no corpus for $1 (ws --project $1 bench add <name>)"
  rm -f "$out" "$WS/runs/$1/bench/recorded-arms.tsv"
  while IFS= read -r name; do
    rec=$(first_record "$name"); stem="${rec%.task.txt}"
    [ -f "$rec" ] || { note "no dispatch record for $name in runs/$1; left out of the recorded baseline"; continue; }
    if [ "$rec" = "$RUNS/$name.task.txt" ]; then review="$RUNS/$name.review.json"; else review="-"; fi
    python3 "$PY" recorded-add "$out" "$name" "$(corpus_field "$name" base)" "$stem.jsonl" "$stem.result.txt" "$review" "$WS/plans/$1/bench/$name.md" \
      || die "could not record $name's first run"
  done < <(awk -F'\t' 'NR>1{print $1}' "$CORPUS")
}

# Review one earlier replay from the patch it kept: check its base out in a throwaway worktree and branch, apply and
# commit the patch, then review it under the same opaque name a live replay uses. The verdict and blocking count go
# into runs.tsv; a patch that does not apply is recorded unreviewable with its reason rather than skipped.
# Returns 0 when reviewed, 2 when recorded unreviewable, 1 when the review produced no verdict (retry later).
bench_review_one() { # <run> <base> <arm> <task>
  local run="$1" base="$2" arm="$3" task="$4"
  local patch="$BENCH/evidence/$run/replay.patch" wt review verdict blocking teeth=""
  local log="$BENCH/logs/$run.review.log"
  wt="$(worktree_dir "$run")"; review="$RUNS/$run.review.json"
  mkdir -p "$BENCH/logs"; : > "$log"
  echo "bench: reviewing $run (arm $arm, task $task, base $(short "$base"))" | tee -a "$log"
  # The builder's evidence was kept beside the patch (it is never committed): put it back where the reviewer and
  # check-result look, or every "met (observed)" item reads as evidence the builder never produced.
  if ! replay_worktree "$PROJECT_PATH" "$base" "$wt" "$(branch_of "$run")" "$patch" "$BENCH/evidence/$run" "$log" "$run"; then
    local reason="$REPLAY_REASON"
    mkdir -p "$BENCH/evidence/$run"; printf '%s\n' "$reason" > "$BENCH/evidence/$run/unreviewable.txt"
    echo "bench: $run unreviewable: $reason (git output in ${log#"$WS"/})" | tee -a "$log"
    python3 "$PY" review-set "$TSV" "$run" unreviewable "" "" || return 1
    return 2
  fi
  echo "bench: restored $REPLAY_EVIDENCE_COUNT evidence file(s) into .ws-evidence/" | tee -a "$log"
  # Teeth first, so the review sees the verdict and runs.tsv records it beside the review.
  "$WS/bin/ws" --project "$SLUG" teeth "$run" >> "$log" 2>&1 || true
  teeth=$(teeth_of "$run")
  # A review from an interrupted pass is not read when this attempt fails to produce one; rounds/ keeps it.
  if [ -f "$review" ]; then keep_review_round "$review" "${review%.json}.md"; fi
  rm -f "$review"
  "$WS/scripts/review.sh" --project "$SLUG" "$run" >> "$log" 2>&1 || true
  verdict=$(jq -r '.verdict // empty' "$review" 2>/dev/null || true)
  if [ -z "$verdict" ]; then
    git -C "$PROJECT_PATH" worktree remove --force "$wt" 2>/dev/null
    git -C "$PROJECT_PATH" branch -q -D "$(branch_of "$run")" 2>/dev/null
    echo "bench: $run got no review verdict (see ${log#"$WS"/}); run again to retry it" >&2
    return 1
  fi
  blocking=$(jq -r '(.blocking // []) | length' "$review")
  git -C "$PROJECT_PATH" worktree remove --force "$wt" 2>/dev/null
  git -C "$PROJECT_PATH" branch -q -D "$(branch_of "$run")" 2>/dev/null
  python3 "$PY" review-set "$TSV" "$run" "$verdict" "$blocking" "$teeth" || return 1
  # The judge this pass used, kept beside the patch as a live run's judge.txt is.
  { echo "judge: ${REVIEW:-default}"; grep -m1 '^ws: review agent:' "$log" 2>/dev/null || true; } > "$BENCH/evidence/$run/judge.txt"
  echo "bench: $run reviewed: $verdict, $blocking blocking${teeth:+, teeth $teeth}" | tee -a "$log"
  return 0
}

bench_review() {
  local slug="${1:-}"; [ -n "$slug" ] && [ "${slug#-}" = "$slug" ] || die "usage: ws bench review <slug> [--arm <label>] [--limit N] [--dry-run] [runs...]"
  shift
  local arm="" limit="" dry=false row run base row_arm task rc reviewed=0 unrev=0 failed=0 total todo_text
  local -a names=() pargs=() todo=()
  while [ $# -gt 0 ]; do case "$1" in
    --arm) [ $# -ge 2 ] || die "--arm needs a label"; arm="$2"; shift 2 ;;
    --limit) [ $# -ge 2 ] || die "--limit takes a whole number"; limit="$2"; shift 2 ;;
    --dry-run) dry=true; shift ;;
    -*) die "unknown flag $1" ;;
    *) names+=("$1"); shift ;;
  esac; done
  if [ -n "$limit" ]; then case "$limit" in *[!0-9]*) die "--limit takes a whole number" ;; esac; [ "$limit" -ge 1 ] || die "--limit is at least 1"; fi
  load_project "$slug"
  BENCH="$RUNS/bench"; TSV="$BENCH/runs.tsv"
  [ -f "$TSV" ] || die "no bench runs for $SLUG (${TSV#"$WS"/})"
  [ -n "$arm" ] && pargs+=(--arm "$arm")
  [ -n "$limit" ] && pargs+=(--limit "$limit")
  todo_text=$(python3 "$PY" review-todo "$TSV" "${pargs[@]}" "${names[@]}") || exit 1
  [ -z "$todo_text" ] || mapfile -t todo <<< "$todo_text"
  total=${#todo[@]}
  if [ "$total" -eq 0 ]; then echo "bench: no unreviewed runs for $SLUG${arm:+ in arm $arm}"; return 0; fi
  if $dry; then
    for row in "${todo[@]}"; do
      IFS=$'\t' read -r run base row_arm task <<< "$row"
      if [ -f "$BENCH/evidence/$run/replay.patch" ]; then
        echo "would review $run (arm $row_arm, task $task, base $(short "$base")) from evidence/$run/replay.patch"
      else
        echo "would review $run (arm $row_arm, task $task, base $(short "$base")) as unreviewable: no evidence/$run/replay.patch"
      fi
    done
    echo "bench: $total run(s) would be reviewed; nothing created, reviewed or written"
    return 0
  fi
  for row in "${todo[@]}"; do
    IFS=$'\t' read -r run base row_arm task <<< "$row"
    bench_review_one "$run" "$base" "$row_arm" "$task"; rc=$?
    case "$rc" in 0) reviewed=$((reviewed + 1)) ;; 2) unrev=$((unrev + 1)) ;; *) failed=$((failed + 1)) ;; esac
  done
  echo "bench: $reviewed reviewed, $unrev recorded unreviewable, $failed with no verdict (of $total in this pass)"
  [ "$failed" -eq 0 ] || return 1
  return 0
}

bench_score() {
  local slug="" run="" events="" manifest="" sources="" workbook="" review=""
  local task="" arm="research" trial="1" base="-"
  while [ $# -gt 0 ]; do case "$1" in
    --events) events="${2:?--events needs a file}"; shift 2 ;;
    --manifest) manifest="${2:?--manifest needs a file}"; shift 2 ;;
    --sources) sources="${2:?--sources needs a file}"; shift 2 ;;
    --workbook) workbook="${2:?--workbook needs a file}"; shift 2 ;;
    --review) review="${2:?--review needs a file}"; shift 2 ;;
    --task) task="${2:?--task needs a name}"; shift 2 ;;
    --arm) arm="${2:?--arm needs a label}"; shift 2 ;;
    --trial) trial="${2:?--trial needs a whole number}"; shift 2 ;;
    --base) base="${2:?--base needs a ref}"; shift 2 ;;
    -*) die "unknown flag $1" ;;
    *) if [ -z "$slug" ]; then slug="$1"; elif [ -z "$run" ]; then run="$1"; else die "score takes one slug and one run"; fi; shift ;;
  esac; done
  [ -n "$slug" ] && [ -n "$run" ] \
    || die "usage: ws bench score <slug> <run> [--events FILE] [--manifest FILE] [--sources FILE] [--workbook FILE] [--review FILE] [--task NAME] [--arm LABEL] [--trial N] [--base REF]"
  load_project "$slug"
  local tsv="$RUNS/bench/runs.tsv" evidence="$RUNS/bench/evidence/$run"
  mkdir -p "$RUNS/bench"
  # A research run scores even when no replay recorded it: the row is added under the arm "research" unless --task,
  # --arm, --trial or --base say otherwise. An existing row keeps the fields it was recorded with.
  if [ ! -f "$tsv" ] || ! awk -F'\t' -v run="$run" 'NR > 1 && $1 == run { found = 1 } END { exit !found }' "$tsv"; then
    python3 "$PY" runs-start "$tsv" "$run" "${task:-$run}" "$arm" "$trial" "$base" || exit 1
  fi
  local ev="${events:-$RUNS/$run.jsonl}" man="$manifest" src="$sources" wb="$workbook" rev="$review"
  if [ -z "$manifest" ]; then
    if [ -f "$evidence/claims.tsv" ]; then man="$evidence/claims.tsv"
    elif [ -f "$evidence/claims.md" ]; then man="$evidence/claims.md"
    elif [ -f "$evidence/audit-manifest.tsv" ]; then man="$evidence/audit-manifest.tsv"
    elif [ -f "$evidence/audit-manifest.md" ]; then man="$evidence/audit-manifest.md"
    else man="-"; fi
  fi
  if [ -z "$sources" ]; then
    if [ -f "$evidence/sources.tsv" ]; then src="$evidence/sources.tsv"; else src="-"; fi
  fi
  if [ -z "$workbook" ]; then
    if [ -f "$evidence/workbook.tsv" ]; then wb="$evidence/workbook.tsv"
    elif [ -f "$evidence/workbook-dump.tsv" ]; then wb="$evidence/workbook-dump.tsv"
    elif [ -f "$evidence/workbook.xlsx" ]; then wb="$evidence/workbook.xlsx"
    else wb="-"; fi
  fi
  if [ -z "$review" ]; then
    if [ -f "$evidence/review-doc.json" ]; then rev="$evidence/review-doc.json"; else rev="-"; fi
  fi
  python3 "$PY" score "$tsv" "$run" "$ev" "$man" "$src" "$wb" "$rev"
}

bench_report() {
  local -a args=() base=()
  local runs_root=""
  while [ $# -gt 0 ]; do case "$1" in
    --baseline) base=(--baseline "${2:?--baseline needs an arm label}"); shift 2 ;;
    --runs) runs_root="${2:?--runs needs a directory}"; shift 2 ;;
    *) break ;;
  esac; done
  [ $# -gt 0 ] || die "usage: ws bench report [--baseline <label>|recorded] [--runs DIR] <slug>..."
  # --baseline recorded rewrites recorded.tsv, and --runs only reads.
  [ -z "$runs_root" ] || [ "${base[1]:-}" != recorded ] || die "--runs reads another runs/ directory and --baseline recorded writes to one; use one of them"
  local s tsv
  for s in "$@"; do
    s=$(resolve_slug "$s") || exit 1; tsv="${runs_root:-$WS/runs}/$s/bench/runs.tsv"
    [ -f "$tsv" ] || die "no bench runs for $s ($tsv)"
    [ "${base[1]:-}" = recorded ] && write_recorded "$s"
    args+=("$s=$tsv")
  done
  python3 "$PY" report "${base[@]}" "${args[@]}"
}

case "$sub" in
  add) bench_add "$@" ;;
  run) bench_run "$@" ;;
  review) bench_review "$@" ;;
  score) bench_score "$@" ;;
  report) bench_report "$@" ;;
  *) die "usage: ws bench add <name>... | ws bench run <slug> --arm L=<ref|dir>[,agent=A][,model=M][,temp=T][,top_p=P][,effort=E][,steps=N] --arm ... [--review none|claude|opencode] [--plain] [--trials N] [--parallel P] [--dry-run] [tasks...] | ws bench review <slug> [--arm L] [--limit N] [--dry-run] [runs...] | ws bench score <slug> <run> [--events FILE] [--manifest FILE] [--sources FILE] [--workbook FILE] [--review FILE] [--task NAME] [--arm LABEL] [--trial N] [--base REF] | ws bench report [--baseline L|recorded] [--runs DIR] <slug>..." ;;
esac
