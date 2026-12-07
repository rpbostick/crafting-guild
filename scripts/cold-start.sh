#!/usr/bin/env bash
# Ground truth in about twenty seconds: where the project is, what changed, what is running,
# what is in flight. No tests here; merges run them. --brief is what the SessionStart hook prints.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
brief=false; [ "${1:-}" = "--brief" ] && brief=true && shift
# A chat session with no slug has no project: one line names its folder and stops before state/current, the brief or a
# plan is read. An explicit slug wins, so `ws status <slug>` in a chat tab prints that project's brief.
if [ -n "${WS_CHAT_DIR:-}" ] && [ -z "${1:-}" ]; then
  echo "chat: $WS_CHAT_DIR (not a project)"
  exit 0
fi
slug="${1:-}"
[ -z "$slug" ] && slug="${WS_PROJECT:-}"
[ -z "$slug" ] && [ -f "$WS/state/current" ] && slug="$(head -n1 "$WS/state/current")"
echo "=== ws cold-start $(now_local) (v$(cat "$WS/VERSION" 2>/dev/null || echo ?)) ==="
# The hourly brief: name the file, its age and what waits on you, so a session knows where to look.
if $brief; then
  ask_prompts_line
  maintenance_due_line
  bn=0; planw=""; ufw=""
  while IFS= read -r bslug; do
    [ -n "$bslug" ] || continue
    while IFS= read -r _; do bn=$((bn + 1)); done < <(waiting_lines "$bslug" "$WS/runs/$bslug" \
      "$(conf_var "$WS/projects/$bslug.conf" PROJECT_PATH)" "$(conf_var "$WS/projects/$bslug.conf" PROJECT_BRANCH)")
    while IFS= read -r planline; do
      if [ -n "$planline" ]; then planw+="$bslug: $planline"$'\n'; fi
    done < <(plan_waiting_lines "$WS/plans/$bslug")
    ufline=$(unfinished_merge_line "$WS/runs/$bslug" \
      "$(conf_var "$WS/projects/$bslug.conf" PROJECT_PATH)" "$(conf_var "$WS/projects/$bslug.conf" PROJECT_BRANCH)")
    [ -z "$ufline" ] || ufw+="$bslug: $ufline"$'\n'
  done < <(project_slugs)
  if [ -f "$WS/reports/brief.md" ]; then
    echo "brief: reports/brief.md, $(age_str "$(stat -c %Y "$WS/reports/brief.md")") old, $bn waiting on you (ws brief prints it)"
  else
    echo "brief: no reports/brief.md yet, $bn waiting on you (ws brief prints one; --write saves it)"
  fi
  if [ -n "$ufw" ]; then printf '%s' "$ufw" | sed 's/^/  /'; fi
  if [ -n "$planw" ]; then printf '%s' "$planw" | sed 's/^/  /'; fi
fi
if [ -z "$slug" ] || [ ! -f "$WS/projects/$slug.conf" ]; then
  echo "no project selected. Registered: $(find "$WS/projects" -maxdepth 1 -name '*.conf' -printf '%f\n' 2>/dev/null | sort | sed 's/\.conf$//' | paste -sd' ' | grep . || echo none)"
  echo "start one with: bin/ws <slug>   (register: bin/ws init <path>)"
  exit 0
fi
load_project "$slug"
echo "project: $SLUG at $PROJECT_PATH (branch $PROJECT_BRANCH; tests: ${TEST_CMD:-none})"
# Which project every ws command in this session will act on, and whether another session has moved the selection.
if [ -n "${WS_PROJECT:-}" ]; then echo "selected: $WS_PROJECT, pinned to this session (WS_PROJECT)"; else echo "selected: $SLUG via state/current (not pinned: a terminal, or a session not started with ws <slug>)"; fi
cur=$(head -n1 "$WS/state/current" 2>/dev/null || true)
[ -n "${WS_PROJECT:-}" ] && [ -n "$cur" ] && [ "$cur" != "$WS_PROJECT" ] && echo "CONFLICT: state/current names '$cur' (another ws <slug> selection is open). This session is pinned to $WS_PROJECT and stays on it; commands without --project act on $cur (pass --project $WS_PROJECT to be explicit)."
others=$(find "$WS/projects" -maxdepth 1 -name '*.conf' -printf '%f\n' 2>/dev/null | sort | sed 's/\.conf$//' | grep -vx "$SLUG" | paste -sd' ')
[ -n "$others" ] && echo "other registered projects: $others (use ws --project <slug> to act on one)"
echo "workspace: $WS (plans in plans/$SLUG, runs in runs/$SLUG, lessons in lessons/)"
# From inside an OpenCode session, one line names the open and orphan conversations and the command that prunes them.
# The guard on OPENCODE_SESSION_ID keeps a terminal or a test brief from waiting on a server this project never
# started; a server that does not answer prints "unknown" and never fails the cold start.
if $brief && [ -n "${OPENCODE_SESSION_ID:-}" ] && [ -x "$WS/scripts/sessions-list.sh" ]; then
  sessions_line=$(WS_SESSIONS_TIMEOUT="${WS_SESSIONS_TIMEOUT:-2}" "$WS/scripts/sessions-list.sh" --brief --slug "$SLUG" 2>/dev/null) || sessions_line=""
  [ -z "$sessions_line" ] || printf '%s\n' "$sessions_line"
fi
# Free space, from one df call over the workspace and the project checkout, silent while both keep the floor free: a
# model pull or a suite that fills the disk otherwise shows up first as its own failure. It warns; it never stops the brief.
disk_line=$(disk_space_report "$WS" "$PROJECT_PATH")
[ -n "$disk_line" ] && printf '%s\n' "$disk_line"
echo
echo "--- $SLUG git ---"
cur=$(git -C "$PROJECT_PATH" rev-parse --abbrev-ref HEAD 2>/dev/null)
echo "checked out: $cur"
if [ -n "$(git -C "$PROJECT_PATH" status --short 2>/dev/null)" ]; then
  echo "uncommitted:"; git -C "$PROJECT_PATH" status --short | head -15
else echo "working tree clean"; fi
git -C "$PROJECT_PATH" log -5 --format="  %h %ad %s" --date=short
if git -C "$PROJECT_PATH" remote get-url origin >/dev/null 2>&1; then
  if timeout 15 git -C "$PROJECT_PATH" fetch origin -q 2>/dev/null; then
    a=$(git -C "$PROJECT_PATH" rev-list --count "origin/$PROJECT_BRANCH..$PROJECT_BRANCH" 2>/dev/null || echo ?)
    b=$(git -C "$PROJECT_PATH" rev-list --count "$PROJECT_BRANCH..origin/$PROJECT_BRANCH" 2>/dev/null || echo ?)
    echo "vs origin/$PROJECT_BRANCH: $a ahead, $b behind"
  else echo "vs origin: could not fetch (offline?)"; fi
fi
# Build-mode drift: direct commits on the main branch that did not come through an agent branch.
direct=$(git -C "$PROJECT_PATH" log "$PROJECT_BRANCH" --first-parent --no-merges --since='7 days ago' --format=%h 2>/dev/null | wc -l)
merged=$(git -C "$PROJECT_PATH" log "$PROJECT_BRANCH" --first-parent --merges --since='7 days ago' --format=%h 2>/dev/null | wc -l)
echo "last 7 days on $PROJECT_BRANCH: $merged branch merges, $direct direct commits$([ "$direct" -gt "$merged" ] && [ "$direct" -gt 3 ] && echo '  <- more direct commits than merges: is work going through builders?')"
echo
echo "--- worktrees and runs ---"
# The list comes from git, not from a directory listing: a stray folder under .worktrees/ (a copy of a run's replies,
# say) is not a worktree, and reading it as one shows unfinished work that nothing can merge.
worktree_line() { # <path> <branch>
  local name ahead dirty
  name=$(basename "$1")
  ahead=$(git -C "$PROJECT_PATH" rev-list --count "$PROJECT_BRANCH..$2" 2>/dev/null || echo ?)
  dirty=$(git -C "$1" status --short 2>/dev/null | wc -l)
  echo "  worktree $name [$2] +$ahead commits, $dirty uncommitted files"
}
flush_worktree() { # the entry read so far, at its blank line or at the end of the list
  [ -n "$wt_path" ] || return 0
  if [ "$wt_path" != "$wt_main" ]; then worktree_line "$wt_path" "${wt_branch:-HEAD}"; wt_shown=1; fi
  wt_path=""; wt_branch=""
}
# The main checkout is the first entry and gets no line of its own.
wt_main=$(git -C "$PROJECT_PATH" rev-parse --path-format=absolute --show-toplevel 2>/dev/null)
wt_shown=0; wt_path=""; wt_branch=""
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    'worktree '*) wt_path=${line#worktree }; wt_branch="" ;;
    'branch refs/heads/'*) wt_branch=${line#branch refs/heads/} ;;
    '') flush_worktree ;;
  esac
done < <(git -C "$PROJECT_PATH" worktree list --porcelain 2>/dev/null)
flush_worktree
[ "$wt_shown" -eq 1 ] || echo "  no worktrees"
# The other live orchestrator sessions in this workspace, read read-only from the client store: without this a
# session reads another's plan text and has to infer whose it is. Only the caller's own id is left out, and that id is
# WS_SESSION_ID: runs/<slug>/session.id records the last session that recorded itself for this project, not the caller,
# so a cold start run from a terminal or from a second session on the same project would hide a live session by
# matching it. With no caller id nothing is hidden, since a spurious line is a smaller harm than a hidden one. A
# missing or unreadable store prints nothing, and the line never changes an exit status.
session_ids=()
[ -n "${WS_SESSION_ID:-}" ] && session_ids+=("$WS_SESSION_ID")
other_session_lines ${session_ids[@]+"${session_ids[@]}"} | sed 's/^/  /'
running=0
for pidf in "$RUNS"/*.pid; do
  [ -f "$pidf" ] || continue
  n=$(basename "$pidf" .pid)
  # A preview's and the chain's own pid files have their own lines below; a review's and a merge's are not builders.
  case "$n" in chain|serve-*|*.review|*.merge) continue ;; esac
  if pid_file_alive "$pidf"; then
    pid=$(cat "$pidf")
    started=$(stat -c %Y "$pidf"); el=$(( $(date +%s) - started ))
    last=$(stat -c %Y "$RUNS/$n.jsonl" 2>/dev/null || echo "$started"); idle=$(( $(date +%s) - last ))
    echo "  RUNNING $n (pid $pid, $((el/60)) min, last output $((idle))s ago)"; running=$((running+1))
  fi
done
[ "$running" -eq 0 ] && echo "  no builder running"
# A ws bg job is a detached command, not a builder; an editor with no background output still needs to see it.
for bpf in "$RUNS"/bg/*.pid; do
  [ -f "$bpf" ] || continue
  bgn=$(basename "$bpf" .pid)
  pid_file_alive "$bpf" || continue
  [ -f "$RUNS/bg/$bgn.exit" ] && continue
  echo "  bg $bgn ($(bg_elapsed "$(stat -c %Y "$bpf")"), log runs/$SLUG/bg/$bgn.log)"
done
# A merge a crash cut off leaves its commit on the main branch untested. It replaces a stale chain running line:
# a chain cannot be live around an unheld unfinished merge, so that status is the one the crash left behind.
ufline=$(unfinished_merge_line "$RUNS" "$PROJECT_PATH" "$PROJECT_BRANCH")
if [ -f "$RUNS/chain.status" ]; then
  cs=$(cat "$RUNS/chain.status")
  dead=$(chain_dead_line "$RUNS")
  if pid_file_alive "$RUNS/chain.pid"; then echo "  CHAIN running (pid $(cat "$RUNS/chain.pid")): $cs (log runs/$SLUG/chain.log; wait on it again under run_in_background if this session did not start it)"
  elif [ -n "$ufline" ] && [ "${cs%% *}" = running ]; then echo "  $ufline"
  elif [ -n "$dead" ]; then echo "  $dead"; [ -z "$ufline" ] || echo "  $ufline"
  else echo "  chain: $(chain_status_display "$RUNS" "$cs")"; [ -z "$ufline" ] || echo "  $ufline"; fi
elif [ -n "$ufline" ]; then echo "  $ufline"; fi
for sf in "$RUNS"/serve-*.pid; do
  [ -f "$sf" ] || continue; sp=$(cut -d' ' -f1 "$sf"); port=$(cut -d' ' -f2 "$sf"); what=$(basename "$sf" .pid); what="${what#serve-}"
  if pid_file_alive "$sf"; then echo "  SERVING $what on :$port (pid $sp; stop: ws serve stop $what)"; else rm -f "$sf"; fi
done
# A merge's post-merge chore that failed: the line says who and the exit code, the log is beside it.
if [ -f "$RUNS/post-merge.status" ] && [ "$(cut -d' ' -f1 "$RUNS/post-merge.status")" = failed ]; then
  pm=$(cat "$RUNS/post-merge.status"); pm_name=$(cut -d' ' -f3 "$RUNS/post-merge.status")
  echo "  POST-MERGE FAILED: $pm (log: runs/$SLUG/post-merge-$pm_name.log)"
fi
"$WS/scripts/wake.sh" --project "$SLUG" status-lines
for r in $(ls -t "$RUNS"/*.result.txt 2>/dev/null | head -5); do
  n=$(basename "$r" .result.txt); echo "  last: $n: $(head -n1 "$r" | cut -c1-110)"
done
# The path audit of recent runs: one warning line each, printed only when the run's audit file exists. A stamped
# file belongs to a run a re-dispatch replaced, so it is skipped. The line never changes an exit status; ws wait
# writes it from the run's events.
for pf in $(ls -t "$RUNS"/*.path-audit.txt 2>/dev/null | head -5); do
  n=$(basename "$pf" .path-audit.txt)
  case "$n" in *.[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) continue ;; esac
  echo "  $n: $(head -n1 "$pf")"
done
echo
# The block runs from its heading to the next section; blank lines between its paragraphs are skipped.
echo "--- in flight (plans/$SLUG) ---"
found=0
for p in "$WS/plans/$SLUG"/*.md; do
  [ -f "$p" ] || continue
  # The archive itself and task files keep their historical blocks on purpose: archive-inflight's own defaults
  # skip them, so counting them here warned every session about a plan it cannot archive.
  case "$(basename "$p")" in in-flight-history.md|task-*.md) continue ;; esac
  has_inflight "$p" || continue
  echo "  ${p#"$WS/"}:"; inflight_block "$p" 12 "    "; found=1
  if [ "$(inflight_count "$p")" -gt 1 ]; then
    echo "    more than one in-flight block: ws archive-inflight keeps the first and moves the rest to plans/$SLUG/in-flight-history.md"
  fi
done
[ "$found" -eq 0 ] && echo "  none. Plans: $(find "$WS/plans/$SLUG" -maxdepth 1 -name '*.md' -printf '%f\n' 2>/dev/null | sort | paste -sd' ' | grep . || echo none)"
echo
echo "--- lessons ---"
# lessons/<role>.local.md holds the operator's own lessons beside the shared ones; the cap applies to each file.
read_line="  read lessons/orchestrator.md ($(grep -c '^- ' "$WS_LESSONS_DIR/orchestrator.md") lines)"
[ -f "$WS_LESSONS_DIR/orchestrator.local.md" ] && read_line+=" and lessons/orchestrator.local.md ($(grep -c '^- ' "$WS_LESSONS_DIR/orchestrator.local.md") lines)"
echo "$read_line before dispatching"
for lf in "$WS_LESSONS_DIR"/*.md; do n=$(wc -l < "$lf"); [ "$n" -gt "${WS_LESSONS_CAP:-40}" ] && echo "  lessons/$(basename "$lf") is $n lines, over the cap of $WS_LESSONS_CAP: prune it before adding to it"; done
al=$(cat "$RUNS/audit.last" 2>/dev/null || echo never)
if [ "$al" = never ] || [ $(( ( $(date +%s) - $(date -d "$al" +%s 2>/dev/null || echo 0) ) / 86400 )) -ge 7 ]; then
  echo "  automation audit due (last: $al): run ws audit and turn its top finding into the next tool fix or light task"
fi
# ws doctor, quietly: only its failures (with their fix) and warnings are printed.
allowance=$(allowance_lines)
if [ -n "$allowance" ]; then echo "--- OpenCode Go allowance ---"; printf '%s\n' "$allowance" | sed 's/^/  /'; fi
echo "--- setup (ws doctor) ---"
doc=$("$WS/scripts/doctor.sh" --project "$SLUG" 2>&1); dx=$?
problems=$(printf '%s\n' "$doc" | grep -E '^(FAIL|warn)  ' | sed 's/^/  /')
fixes=$(printf '%s\n' "$doc" | grep -A1 '^FAIL' | grep '^      fix:' | sed 's/^      /    /')
if [ -n "$problems" ]; then printf '%s\n' "$problems"; [ -n "$fixes" ] && printf '%s\n' "$fixes"; else echo "  ok: every check passes"; fi
[ "$dx" -ne 0 ] && echo "  a required check failed: dispatches and chains will fail until it is fixed (ws doctor shows each fix)"
# A project's own flag line, from COLD_START_CMD in its conf. It runs in the project with a timeout and
# prints only when it prints something: a missing deployment, database or account is silent, and cold start
# never fails on it. The command filters for its own flag; cold start prints what it says.
if [ -n "${COLD_START_CMD:-}" ]; then
  flag=$(cd "$PROJECT_PATH" && timeout 20 bash -c "$COLD_START_CMD" 2>/dev/null || true)
  if [ -n "$flag" ]; then echo; echo "--- project flag ---"; printf '%s\n' "$flag" | sed 's/^/  /'; fi
fi
$brief && exit 0
echo
echo "--- workspace ---"
git -C "$WS" status --short | head -5
echo "checklist: $(grep -cE '^[0-9]+\. ' "$WS/checklist.md") rules"
echo "=== done ==="
