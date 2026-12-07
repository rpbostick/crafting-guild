#!/usr/bin/env bash
# ws watch on a throwaway project: a fake runs/ directory holding a live builder, a review on pass 2, a review whose
# earlier run left passes and a log behind, a merge in its tests, a chain at step 2 of 4 with a queue, finished and
# dead runs, an unreadable log and a missing cost.
# The frame must name each with its phase and drop the finished and dead ones, the queue must name the steps after
# the chain's and drop a stamped name and a task file older than WS_WATCH_QUEUE_MAX_AGE (counting the stale ones),
# `nothing running` must be the empty workspace's whole answer, --serve must answer 200 with the three
# headings and drop a dispatch that ages out while it serves, and an unreadable log or a missing cost must read `?`
# rather than crash. selftest.sh runs this and a failing case exits 1, so a before-run records every case.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
repo=$(mktemp -d)
slug="watch-$(basename "$repo" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9\n' '-' | sed 's/-*$//')"
runs="$WS/runs/$slug"
conf="$WS/projects/$slug.conf"
plans="$WS/plans/$slug"
rc=0 case_rc=0 out=""
live_pids=()
fail() { echo "watch check FAILED: $1"; printf '%s\n' "${out:-}"; rc=1; case_rc=1; }
case_start() { case_rc=0; }
case_end() { [ "$case_rc" = 0 ] && echo "$1 ok"; }
live() { sleep 600 & live_pid=$!; live_pids+=("$live_pid"); disown "$live_pid" 2>/dev/null; }
cleanup() {
  local p
  for p in "${live_pids[@]}"; do kill -KILL -- "-$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null; done
  chmod -R u+rwX "$runs" 2>/dev/null
  rm -rf "$repo" "$runs" "$plans"
  rm -f "$conf"
}
trap cleanup EXIT
git -C "$repo" init -q -b main
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m first
printf 'PROJECT_PATH="%s"\nPROJECT_BRANCH="main"\nTEST_CMD="true"\n' "$repo" > "$conf"
mkdir -p "$runs" "$plans"
ws() { "$WS/bin/ws" --project "$slug" "$@"; }
section() { printf '%s\n' "$1" | awk -v want="$2" '$0 == want { f = 1; next } /^(Running|Queued|Waiting on the operator)$/ { f = 0 } f'; }
fetch_page() { # <port>: the served page's status line and body
  python3 - "$1" <<'PY'
import sys
import urllib.request
with urllib.request.urlopen("http://127.0.0.1:%s/" % sys.argv[1], timeout=5) as r:
    print(r.status)
    print(r.read().decode())
PY
}

# An empty workspace: one line, exit 0.
case_start
out=$(ws watch --once 2>&1); x=$?
[ "$x" = 0 ] && [ "$out" = "nothing running" ] || fail "empty workspace (exit $x): ${out:-<no output>}"
case_end "ws watch --once prints nothing running and exits 0 on an empty workspace"

# The fixtures. One live builder's last event is a tool call; a finished run and a dead pid sit beside it.
cat > "$runs/livebuilder.jsonl" <<'JSON'
{"type":"step_finish","part":{"reason":"tool-calls","cost":0.1}}
{"type":"tool_use","part":{"tool":"bash","state":{"status":"running","input":{"command":"cat a.txt"}}}}
JSON
printf 'task=%s\n' "$repo/live.md" > "$runs/livebuilder.task.txt"
live; printf '%s\n' "$live_pid" > "$runs/livebuilder.pid"
cp "$runs/livebuilder.jsonl" "$runs/finished.jsonl"
printf 'done: ok\n' > "$runs/finished.result.txt"
printf 'task=%s\n' "$repo/finished.md" > "$runs/finished.task.txt"
sleep 0.05 & dead=$!; wait "$dead" 2>/dev/null
printf '%s\n' "$dead" > "$runs/gone.pid"
cp "$runs/livebuilder.jsonl" "$runs/gone.jsonl"
printf 'task=%s\n' "$repo/gone.md" > "$runs/gone.task.txt"
# A review on pass 2, whose spend is the two pass cost files.
live; printf '%s\n' "$live_pid" > "$runs/rev.review.pid"
printf 'ok\n' > "$runs/rev.review.pass1.status"
: > "$runs/rev.review.pass2.status"
printf '0.05\n' > "$runs/rev.review.pass1.cost"
printf '0.06\n' > "$runs/rev.review.pass2.cost"
# A merge in its tests: its pid is live and the marker names the stage.
live; printf '%s\n' "$live_pid" > "$runs/mergething.merge.pid"
head=$(git -C "$repo" rev-parse HEAD)
printf '%s %s %s tests\n' mergething "$head" "$head" > "$runs/merge.unfinished"
printf 'running the suite\n' > "$runs/mergething.merge-tests.log"
# A chain at step 2 of a 4-step queue.
live; printf '%s\n' "$live_pid" > "$runs/chain.pid"
printf 'running %s step2\n' "$(now_local)" > "$runs/chain.status"
printf 'step1 %s\nstep2 %s\nstep3 %s\nstep4 %s\n' "$repo/s1.md" "$repo/s2.md" "$repo/s3.md" "$repo/s4.md" > "$repo/queue"
printf '%s  chain start: %s (4 steps, project %s)\n' "$(now_local)" "$repo/queue" "$slug" > "$runs/chain.log"
# A dispatch whose wrapper has not started.
printf 'task=%s\n' "$repo/notstarted.md" > "$runs/notstarted.task.txt"
# An unreadable log and a readable one with no step_finish: both spend `?`.
live; printf '%s\n' "$live_pid" > "$runs/nocost.pid"
printf '{"type":"step_start"}\n' > "$runs/nocost.jsonl"
chmod 000 "$runs/nocost.jsonl"
live; printf '%s\n' "$live_pid" > "$runs/missingcost.pid"
printf '{"type":"text","part":{"text":"hello"}}\n' > "$runs/missingcost.jsonl"

case_start
out=$(ws watch --once 2>&1); x=$?
run=$(section "$out" Running)
[ "$x" = 0 ] || fail "the frame exited $x"
grep -qE 'builder +livebuilder +calling bash ' <<< "$run" || fail "no builder line with its phase: ${run:-<no Running section>}"
grep -q 'bash cat a.txt' <<< "$run" || fail "the builder's last activity is not its last tool call"
grep -qE 'builder +livebuilder +calling bash +[0-9]+ min +\$0\.10' <<< "$run" || fail "the builder's spend is not the log's step_finish total"
grep -qE 'review +rev +pass 2 of 2' <<< "$run" || fail "the review is not on pass 2 of 2"
grep -qE 'review +rev +pass 2 of 2 +[0-9]+ min +\$0\.11' <<< "$run" || fail "the review's spend is not its two pass costs"
grep -qE 'merge +mergething +tests' <<< "$run" || fail "the merge is not in its tests"
grep -qE 'chain +chain +step2 2/4' <<< "$run" || fail "the chain is not at step 2 of 4"
grep -q 'finished' <<< "$run" && fail "a finished run is listed under Running"
grep -q 'gone' <<< "$run" && fail "a gone pid is listed under Running"
case_end "the frame names the live builder, review, merge and chain with their phases"

case_start
[ "$x" = 0 ] || fail "the frame exited $x"
grep -q 'nocost' <<< "$run" || fail "the builder with an unreadable log is missing"
grep -q 'missingcost' <<< "$run" || fail "the builder with no step_finish is missing"
nocost_line=$(grep ' nocost ' <<< "$run")
missing_line=$(grep ' missingcost ' <<< "$run")
case "$nocost_line" in *' ? '*) ;; *) fail "an unreadable log does not read ?: ${nocost_line:-<no line>}" ;; esac
case "$missing_line" in *' ? '*) ;; *) fail "a missing cost does not read ?: ${missing_line:-<no line>}" ;; esac
case_end "an unreadable log and a missing cost read ? and do not crash"

case_start
queued=$(section "$out" Queued)
grep -qF 'queue: step3 (step 3/4)' <<< "$queued" || fail "step 3 is not queued: ${queued:-<no Queued section>}"
grep -qF 'queue: step4 (step 4/4)' <<< "$queued" || fail "step 4 is not queued"
grep -q 'step2' <<< "$queued" && fail "the chain's current step is listed as queued"
grep -q 'dispatched, not started: gone' <<< "$queued" && fail "a dispatch whose pid is gone is listed as not started"
grep -qF 'dispatched, not started: notstarted' <<< "$queued" || fail "a dispatched run with no pid and no result is not named"
case_end "the queue names the steps after the chain's and the dispatched run"

# A dispatch record is only work waiting when it is plausibly current: three task files older than
# WS_WATCH_QUEUE_MAX_AGE are stale (hidden, but counted on one line), and a stamped name is a finished run's archived
# log rather than a dispatch at all, so it is hidden without a count.
case_start
for i in 1 2 3; do printf 'task=%s\n' "$repo/old$i.md" > "$runs/old$i.task.txt"; done
printf 'task=%s\n' "$repo/restamped.md" > "$runs/restamped.20261107T011038Z.task.txt"
touch -d '1 day ago' "$runs/old1.task.txt" "$runs/old2.task.txt" "$runs/old3.task.txt"
queued=$(section "$(ws watch --once 2>&1)" Queued)
grep -q 'dispatched, not started: old' <<< "$queued" && fail "a task file older than the queue age is listed: ${queued:-<no Queued section>}"
grep -q 'restamped' <<< "$queued" && fail "a stamped name is listed as a waiting dispatch"
grep -qF '+3 older, hidden' <<< "$queued" || fail "the stale dispatches are not counted: ${queued:-<no Queued section>}"
case_end "a stamped name and a stale task file are hidden, and the stale ones are counted"

# A current dispatch beside the stamped one is listed; the stamped one still is not.
case_start
printf 'task=%s\n' "$repo/freshwait.md" > "$runs/freshwait.task.txt"
queued=$(section "$(ws watch --once 2>&1)" Queued)
grep -qF 'dispatched, not started: freshwait' <<< "$queued" || fail "a current waiting dispatch is not listed: ${queued:-<no Queued section>}"
grep -q 'restamped' <<< "$queued" && fail "the stamped name is listed beside the current dispatch"
grep -qF '+3 older, hidden' <<< "$queued" || fail "the stale count changed beside a current dispatch: ${queued:-<no Queued section>}"
case_end "a current dispatch is listed beside a stamped one, and only the current one"

# The age comes from config.sh, so an override hides a dispatch the default age keeps. Any other task file a slow
# suite has made older than the override counts too, so the case asserts a floor rather than an exact total.
case_start
touch -d '10 seconds ago' "$runs/freshwait.task.txt"
queued=$(section "$(WS_WATCH_QUEUE_MAX_AGE=1s ws watch --once 2>&1)" Queued)
grep -q 'dispatched, not started: freshwait' <<< "$queued" && fail "WS_WATCH_QUEUE_MAX_AGE=1s still lists a 10-second-old dispatch: ${queued:-<no Queued section>}"
n=$(sed -n 's/^  +\([0-9][0-9]*\) older, hidden$/\1/p' <<< "$queued")
[ -n "$n" ] && [ "$n" -ge 4 ] || fail "the one-second queue age does not count the hidden dispatch: ${queued:-<no Queued section>}"
case_end "WS_WATCH_QUEUE_MAX_AGE from config.sh sets the age a dispatch may wait"

case_start
runsout=$(ws runs 2>&1)
grep -qE '^  finished:' <<< "$runsout" || fail "ws runs does not list the finished run: ${runsout:-<no output>}"
grep -q ' finished ' <<< "$run" && fail "watch lists the finished run that ws runs lists"
case_end "the finished run is in ws runs and not under Running"

# A name that a review ran before: three passes with costs and the last pass's log, their files backdated by an hour,
# then the review now running on its pass 1 of 2. Only this review's own pass files may count, so a frame that reads
# every pass file on disk is what these assertions catch.
case_start
live; printf '%s\n' "$live_pid" > "$runs/stale.review.pid"
for i in 1 2 3; do printf 'ok\n' > "$runs/stale.review.pass$i.status"; done
printf '0.10\n' > "$runs/stale.review.pass1.cost"
printf '0.20\n' > "$runs/stale.review.pass2.cost"
printf '0.30\n' > "$runs/stale.review.pass3.cost"
printf '{}\n' > "$runs/stale.review.pass3.json.raw"
touch -d '1 hour ago' "$runs/stale.review.pass"*.status "$runs/stale.review.pass"*.cost \
  "$runs/stale.review.pass3.json.raw"
: > "$runs/stale.review.pass1.status"
: > "$runs/stale.review.pass2.status"
: > "$runs/stale.review.pass1.cost"
: > "$runs/stale.review.pass2.cost"
stale_out=$(ws watch --once 2>&1); sx=$?
[ "$sx" = 0 ] || fail "the frame beside a second review exited $sx"
stale_run=$(section "$stale_out" Running)
stale_line=$(grep ' stale ' <<< "$stale_run")
grep -qE 'review +stale +pass 1 of 2 ' <<< "$stale_run" || fail "a review with the last review's pass files is not on its own pass 1 of 2: ${stale_line:-<no line>}"
grep -qE 'review +stale +pass 1 of 2 +[0-9]+ min +\?' <<< "$stale_run" || fail "a review with no pass cost of its own does not read ?: ${stale_line:-<no line>}"
grep -q 'pass 3 of 3' <<< "$stale_run" && fail "the review shows the earlier review's pass count"
grep -q '0\.30' <<< "$stale_run" && fail "the review's spend includes the earlier review's pass cost"
grep -q ' log ' <<< "$stale_line" && fail "the review's last activity is the earlier review's log: ${stale_line:-<no line>}"
case_end "a review counts its own pass files, not an earlier review's"

# A review's spend carries how it was measured: a pass priced from token classes shows the ~, and a pass no price can
# price shows its reason from the cost file's third line instead of a bare ?.
case_start
live; printf '%s\n' "$live_pid" > "$runs/estrev.review.pid"
printf '5.0\ntrue\n' > "$runs/estrev.review.pass1.cost"
live; printf '%s\n' "$live_pid" > "$runs/unpricedrev.review.pid"
printf '?\nfalse\nno price for test/missing\n' > "$runs/unpricedrev.review.pass1.cost"
cost_out=$(ws watch --once 2>&1); cx=$?
[ "$cx" = 0 ] || fail "the frame beside an estimated review exited $cx"
cost_run=$(section "$cost_out" Running)
est_line=$(grep ' estrev ' <<< "$cost_run")
un_line=$(grep ' unpricedrev ' <<< "$cost_run")
case "$est_line" in *'~$5.00'*) ;; *) fail "an estimated review's spend does not show ~: ${est_line:-<no line>}" ;; esac
case "$un_line" in *'? (unmeasured: no price for test/missing)'*) ;; *) fail "an unpriced review's spend does not name its reason: ${un_line:-<no line>}" ;; esac
case_end "a review's spend marks an estimate and names why an unpriced pass has none"

# Waiting on the operator: the first three of four plan lines. The merge marker is set aside so it does not take one.
case_start
mv "$runs/merge.unfinished" "$repo/marker"
for i in 1 2 3 4; do printf '# plan %s\n\nWaiting on you: item %s\n' "$i" "$i" > "$plans/p$i.md"; done
out=$(ws watch --once 2>&1)
waiting=$(section "$out" 'Waiting on the operator')
mv "$repo/marker" "$runs/merge.unfinished"
n=$(grep -c . <<< "$waiting")
[ "$n" = 3 ] || fail "the waiting section has $n lines, not 3: ${waiting:-<none>}"
grep -q 'item 1' <<< "$waiting" || fail "waiting line 1 is missing"
grep -q 'item 4' <<< "$waiting" && fail "a fourth waiting line is shown"
case_end "the waiting section shows at most three lines"

# --serve: 200 with the three headings, then the port closes when it is stopped.
case_start
port=""
for p in $(seq 18800 18850); do
  (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null || { port=$p; break; }
done
[ -n "$port" ] || fail "no free port in 18800..18850"
setsid "$WS/bin/ws" --project "$slug" watch --serve "$port" --interval 1 > "$repo/serve.out" 2>&1 &
wpid=$!
live_pids+=("$wpid")
disown "$wpid" 2>/dev/null
up=0
for _ in $(seq 1 100); do
  (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && { up=1; break; }
  kill -0 "$wpid" 2>/dev/null || break
  sleep 0.1
done
[ "$up" = 1 ] || fail "the page never answered on :$port: $(cat "$repo/serve.out" 2>/dev/null)"
for _ in $(seq 1 50); do grep -q "open it: .*127.0.0.1:$port/" "$repo/serve.out" && break; sleep 0.1; done
grep -q "open it: .*127.0.0.1:$port/" "$repo/serve.out" || fail "the serve line does not name the URL: $(cat "$repo/serve.out")"
page=$(fetch_page "$port")
[ "$(head -n1 <<< "$page")" = 200 ] || fail "the page did not answer 200: $(head -n1 <<< "$page")"
for h in Running Queued "Waiting on the operator"; do
  grep -qF ">$h<" <<< "$page" || fail "the page has no $h heading"
done
grep -qF 'http-equiv="refresh" content="1"' <<< "$page" || fail "the page carries no refresh"
# The queue age is read on every frame, not once at startup: a dispatch that ages past it leaves the Queued section
# while the page keeps serving its last frame.
printf 'task=%s\n' "$repo/aging.md" > "$runs/aging.task.txt"
shown=0
for _ in $(seq 1 40); do
  page=$(fetch_page "$port")
  grep -q 'dispatched, not started: aging' <<< "$page" && { shown=1; break; }
  sleep 0.2
done
[ "$shown" = 1 ] || fail "a dispatch added while the page serves is not listed"
touch -d '1 day ago' "$runs/aging.task.txt"
aged=0
for _ in $(seq 1 40); do
  page=$(fetch_page "$port")
  ! grep -q 'dispatched, not started: aging' <<< "$page" && grep -qF '+4 older, hidden' <<< "$page" && { aged=1; break; }
  sleep 0.2
done
[ "$aged" = 1 ] || fail "a dispatch aged past the queue age is still queued while the page runs: $(section "$page" Queued)"
kill -TERM -- "-$wpid" 2>/dev/null
wait "$wpid" 2>/dev/null
closed=0
for _ in $(seq 1 50); do
  (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null || { closed=1; break; }
  sleep 0.1
done
[ "$closed" = 1 ] || fail "the page is still answered after the watch was stopped"
case_end "ws watch --serve answers 200 with the three headings and stops with its server"

exit "$rc"
