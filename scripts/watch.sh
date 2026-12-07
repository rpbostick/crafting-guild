#!/usr/bin/env bash
# ws watch: the live picture of a project, read from runs/<slug>/ and the process table only. One line per live
# builder, review, merge, chain, bg command and preview with its phase, elapsed time, spend and last activity; the
# steps a chain has queued; and what `ws brief` says waits on the operator. The terminal view redraws in place;
# --once prints one frame for scripts and tests; --serve PORT keeps the same three sections answered as one page.
# A thing is live when its pid file holds a live process (pid_file_alive in lib.sh): <name>.pid, <name>.review.pid,
# <name>.merge.pid, chain.pid, bg/<name>.pid and serve-<what>.pid. A review and a merge write their own pid file for
# the time they run (scripts/review.sh, scripts/merge.sh), because neither has a builder's run pid of its own.
set -uo pipefail
. "$(dirname "$0")/lib.sh"

interval=10 once=false serve_port="" slug=""
usage() {
  cat <<'USAGE'
usage: watch.sh [--project slug] [--interval N] [--once] [--serve PORT]
  --interval N   refresh every N seconds (default 10)
  --once         print one frame and exit
  --serve PORT   serve the same sections as a page on 127.0.0.1:PORT, refreshed every N seconds, until Ctrl-C
USAGE
}
while [ $# -gt 0 ]; do
  case "$1" in
    --project) slug="${2:?--project needs a slug}"; shift 2 ;;
    --interval) interval="${2:?--interval needs a number of seconds}"; shift 2 ;;
    --once) once=true; shift ;;
    --serve) serve_port="${2:?--serve needs a port}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument $1" ;;
  esac
done
case "$interval" in ''|*[!0-9]*) die "--interval takes a whole number of seconds, not '$interval'" ;; esac
[ "$interval" -gt 0 ] || die "--interval takes a positive number of seconds"
if [ -n "$serve_port" ]; then
  case "$serve_port" in ''|*[!0-9]*) die "--serve takes a port number, not '$serve_port'" ;; esac
  [ "$serve_port" -ge 1 ] && [ "$serve_port" -le 65535 ] || die "--serve takes a port from 1 to 65535, not '$serve_port'"
fi
load_project "$slug"

# A Queued line means a dispatch whose wrapper has not started yet, so only a plausibly current one may be listed. A
# name carrying a re-dispatch's stamp (.<YYYYMMDD>T<HHMMSS>Z) is an archived log of a finished run, not work waiting,
# and a task file older than WS_WATCH_QUEUE_MAX_AGE (6h) is a dispatch nobody is coming back to. Both are hidden; the
# stale ones are counted onto a line of their own so a real wait is not hidden silently.
QUEUE_MAX_AGE_S=0
queue_age_seconds() { # <6h>: sets QUEUE_MAX_AGE_S
  local w="$1" n unit
  case "$w" in
    *[sSmMhHdD]) n="${w%?}"; unit="${w: -1}"; unit="${unit,,}" ;;
    *) die "WS_WATCH_QUEUE_MAX_AGE='$w' is not a window such as 6h, 30m or 1d" ;;
  esac
  case "$n" in ''|*[!0-9]*) die "WS_WATCH_QUEUE_MAX_AGE='$w' is not a window such as 6h, 30m or 1d" ;; esac
  [ "$n" -gt 0 ] || die "WS_WATCH_QUEUE_MAX_AGE='$w' has no length"
  case "$unit" in
    s) QUEUE_MAX_AGE_S=$n ;;
    m) QUEUE_MAX_AGE_S=$((n * 60)) ;;
    h) QUEUE_MAX_AGE_S=$((n * 3600)) ;;
    d) QUEUE_MAX_AGE_S=$((n * 86400)) ;;
  esac
}
queue_age_seconds "${WS_WATCH_QUEUE_MAX_AGE:-6h}"

RUN_KIND=() RUN_NAME=() RUN_PHASE=() RUN_ELAPSED=() RUN_SPEND=() RUN_ACT=()
QUEUED=() WAITING=()
CHAIN_STEP="" CHAIN_QUEUE="" CHAIN_TOTAL=0 CHAIN_INDEX=0 CHAIN_REMAINING=()

add_run() { # <kind> <name> <phase> <elapsed> <spend> <last activity>
  RUN_KIND+=("$1"); RUN_NAME+=("$2"); RUN_PHASE+=("$3"); RUN_ELAPSED+=("$4"); RUN_SPEND+=("$5"); RUN_ACT+=("$6")
}
add_queued() { QUEUED+=("$1"); }
add_waiting() { WAITING+=("$1"); }
trunc() { printf '%s' "${1:0:60}"; }

# A jsonl event's tool call as "<tool> <first argument>": OpenCode's tool_use part first, then Claude's assistant
# message content, so a log of either builder answers. Empty when the event is not a tool call.
tool_call_jq='
  if .type == "tool_use" then
    (.part.tool // .name // "tool") as $t
    | ([.part.state.input.command, .part.state.input.filePath, .part.state.input.pattern,
        .part.input.command, .part.input.file_path, .part.input.pattern,
        .input.command, .input.file_path, .input.pattern] | map(select(. != null and . != "")) | first // "") as $a
    | $t + (if $a == "" then "" else " " + $a end)
  elif .type == "assistant" then
    (([.message.content[]? | select(.type == "tool_use")] | first) // null) as $call
    | if $call == null then ""
      else $call.name + (([$call.input.command, $call.input.file_path, $call.input.pattern]
                         | map(select(. != null and . != "")) | first // "" ) as $a
                         | if $a == "" then "" else " " + $a end)
      end
  else "" end
'

builder_phase() { # <jsonl>
  local line
  if [ ! -r "$1" ]; then printf 'starting\n'; return; fi
  line=$(tail -n 30 "$1" 2>/dev/null | jq -R -r 'fromjson? // empty |
    if .type == "tool_use" then "calling " + (.part.tool // .name // "tool")
    elif .type == "assistant" then
      (([.message.content[]? | select(.type == "tool_use")] | first) // null) as $c
      | if $c == null then "thinking" else "calling " + $c.name end
    elif .type == "text" then "thinking"
    elif .type == "step_finish" then (if ((.part.reason // "") == "stop") then "finishing" else "thinking" end)
    elif .type == "result" then "finishing"
    elif .type == "step_start" then "thinking"
    elif .type == "system" then "starting"
    else "thinking" end' 2>/dev/null | tail -1)
  printf '%s\n' "${line:-starting}"
}

last_activity() { # <jsonl>
  local line
  [ -r "$1" ] || { printf -- '-\n'; return; }
  line=$(tail -n 60 "$1" 2>/dev/null | jq -R -r "fromjson? // empty | $tool_call_jq" 2>/dev/null | grep -v '^$' | tail -1)
  trunc "${line:--}"
}

# A run's spend: its <name>.cost when present, else the jsonl's step_finish costs summed, else the review's pass
# costs, else "?" rather than a number the files do not carry.
cost_number() { # <text>: true when it is one plain decimal, so awk and printf get a number they can read
  awk -v n="$1" 'BEGIN { exit !(n ~ /^[0-9]+([.][0-9]+)?$/) }'
}
# Whether a pass file belongs to the review now running: scripts/review.sh writes <name>.review.pid before it starts
# any pass, so a pass file older than that pid file was left by an earlier review of the same name. mtimes compare in
# whole seconds (stat -c %Y), so a pass file written in the pid file's own second counts as this review's; only a file
# that predates the review drops out. A missing pid file counts the file, as no start is known to compare against.
review_wrote() { # <name> <file>
  local pidf="$RUNS/$1.review.pid" s m
  [ -f "$pidf" ] || return 0
  s=$(stat -c %Y "$pidf" 2>/dev/null) || return 0
  m=$(stat -c %Y "$2" 2>/dev/null) || return 1
  [ "$m" -ge "$s" ]
}

spend_of() { # <name> <builder|review>
  local name="$1" kind="$2" f v sum="" rc=0 total=0 seen=false
  f="$RUNS/$name.cost"
  if [ -f "$f" ]; then
    v=$(head -n1 "$f" 2>/dev/null | tr -d ' $,')
    if cost_number "$v"; then printf '$%.2f\n' "$v"; else printf '?\n'; fi
    return
  fi
  if [ "$kind" = builder ] || [ "$kind" = chain ]; then
    [ -r "$RUNS/$name.jsonl" ] || { printf '?\n'; return; }
    v=$(jq -R -r 'fromjson? // empty | select(.type == "step_finish") | (.part.cost // empty)' "$RUNS/$name.jsonl" 2>/dev/null) || rc=$?
    if [ "$rc" != 0 ]; then printf '?\n'; return; fi
    [ -n "$v" ] || { printf '?\n'; return; }
    sum=$(printf '%s\n' "$v" | awk '($1 ~ /^[0-9]+([.][0-9]+)?$/) { s += $1 } END { printf "%.2f", s }')
    printf '$%s\n' "$sum"
    return
  fi
  # A review keeps one cost file per pass, written when that pass finishes: the value on the first line, whether it
  # was priced from token classes on the second, and the reason it is unmeasured on the third. A merge carries no
  # cost file. Only the passes the review now running started count, so an earlier review's pass costs are not summed
  # in. An unmeasured pass makes the total unmeasured: a partial sum would read as the whole review's spend.
  if [ "$kind" = review ]; then
    local reason="" estimated=false
    local -a pass_lines
    for f in "$RUNS/$name.review.pass"*.cost; do
      [ -f "$f" ] || continue
      review_wrote "$name" "$f" || continue
      pass_lines=()
      readarray -t pass_lines < "$f" || true
      v="${pass_lines[0]:-}"
      v="${v//[ $,]/}"
      [ -n "$v" ] || continue
      if ! cost_number "$v"; then
        reason="${pass_lines[2]:-no cost on this pass}"
        continue
      fi
      total=$(awk -v t="$total" -v x="$v" 'BEGIN { printf "%.6f", t + x }')
      seen=true
      [ "${pass_lines[1]:-}" = true ] && estimated=true
    done
    if [ -n "$reason" ]; then printf '? (unmeasured: %s)\n' "$reason"; return; fi
    if $seen && $estimated; then printf '~$%.2f\n' "$total"; return; fi
    if $seen; then printf '$%.2f\n' "$total"; return; fi
    printf '? (unmeasured: no pass cost)\n'
    return
  fi
  printf '?\n'
}

# The pass a live review is on: the lowest pass whose status file is not ok, of the passes this review started.
review_phase() { # <name>
  local name="$1" f total=0 i st cur=""
  for f in "$RUNS/$name.review.pass"*.status; do
    [ -f "$f" ] || continue
    review_wrote "$name" "$f" || continue
    total=$((total + 1))
  done
  [ "$total" -gt 0 ] || { printf 'reviewing\n'; return; }
  for i in $(seq 1 "$total"); do
    st=$(cat "$RUNS/$name.review.pass$i.status" 2>/dev/null)
    [ "$st" = ok ] || { cur="$i"; break; }
  done
  [ -n "$cur" ] || cur="$total"
  printf 'pass %s of %s\n' "$cur" "$total"
}

# Seconds since <file>'s last write, for the log lines that stand in for a phase.
idle_of() { # <file>
  local m d
  m=$(stat -c %Y "$1" 2>/dev/null) || { printf -- '-\n'; return; }
  d=$(( $(date +%s) - m )); [ "$d" -lt 0 ] && d=0
  printf '%ss ago\n' "$d"
}

# The newest of <review pass raw/err> files: the review's last write, of the review now running.
review_activity() { # <name>
  local name="$1" f newest="" mt=0
  for f in "$RUNS/$name.review.pass"*.json.raw "$RUNS/$name.review.pass"*.err "$RUNS/$name.review.pass"*.json; do
    [ -f "$f" ] || continue
    review_wrote "$name" "$f" || continue
    [ "$(stat -c %Y "$f" 2>/dev/null || echo 0)" -gt "$mt" ] || continue
    mt=$(stat -c %Y "$f"); newest="$f"
  done
  [ -n "$newest" ] || { printf -- '-\n'; return; }
  printf 'log %s\n' "$(idle_of "$newest")"
}

# A chain's current step and the queue behind it, from chain.status's step word and chain.log's start line.
chain_state() {
  CHAIN_STEP="" CHAIN_QUEUE="" CHAIN_TOTAL=0 CHAIN_INDEX=0 CHAIN_REMAINING=()
  local status queue_line i line q
  status=$(head -n1 "$RUNS/chain.status" 2>/dev/null) || status=""
  [ -n "$status" ] || { CHAIN_STEP=""; return; }
  # <running|waiting> YYYY-MM-DD HH:MM ZONE <step>[: reason]
  CHAIN_STEP=$(printf '%s\n' "$status" | awk '{ print $5 }')
  CHAIN_STEP="${CHAIN_STEP%%:*}"
  queue_line=$(sed -n 's/.*  chain start: \(.*\) (\([0-9][0-9]*\) steps, project [^)]*)$/\1 \2/p' \
    "$RUNS/chain.log" 2>/dev/null | tail -1)
  [ -n "$queue_line" ] || return
  CHAIN_TOTAL="${queue_line##* }"
  CHAIN_QUEUE=$(ws_path "${queue_line% *}")
  [ -f "$CHAIN_QUEUE" ] || { CHAIN_QUEUE=""; return; }
  i=0
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    i=$((i + 1))
    # shellcheck disable=SC2086  # word splitting under set -f is intended: one queue line becomes its words
    set -f; set -- $line; set +f
    q="${1:-}"
    if [ -n "$CHAIN_STEP" ] && [ "$q" = "$CHAIN_STEP" ] && [ "$CHAIN_INDEX" = 0 ]; then CHAIN_INDEX=$i; fi
    [ "$CHAIN_INDEX" -gt 0 ] && [ "$i" -gt "$CHAIN_INDEX" ] && CHAIN_REMAINING+=("$q")
  done < "$CHAIN_QUEUE"
}

collect() {
  RUN_KIND=() RUN_NAME=() RUN_PHASE=() RUN_ELAPSED=() RUN_SPEND=() RUN_ACT=()
  QUEUED=() WAITING=()
  local pidf n start phase act stage mname i bpf sf port stale
  shopt -s nullglob

  # Builders: a run pid that is not the chain's, a preview's, a review's or a merge's.
  for pidf in "$RUNS"/*.pid; do
    n=$(basename "$pidf" .pid)
    case "$n" in chain|serve-*|*.review|*.merge) continue ;; esac
    pid_file_alive "$pidf" || continue
    start=$(stat -c %Y "$pidf" 2>/dev/null || date +%s)
    add_run builder "$n" "$(builder_phase "$RUNS/$n.jsonl")" "$(bg_elapsed "$start")" \
      "$(spend_of "$n" builder)" "$(last_activity "$RUNS/$n.jsonl")"
  done

  # Reviews and merges write a pid file for the time they run.
  for pidf in "$RUNS"/*.review.pid; do
    n=$(basename "$pidf" .review.pid)
    pid_file_alive "$pidf" || continue
    start=$(stat -c %Y "$pidf" 2>/dev/null || date +%s)
    add_run review "$n" "$(review_phase "$n")" "$(bg_elapsed "$start")" \
      "$(spend_of "$n" review)" "$(review_activity "$n")"
  done
  mname=""; stage=""
  if [ -f "$RUNS/merge.unfinished" ]; then
    read -r mname _ _ stage < "$RUNS/merge.unfinished" || true
  fi
  for pidf in "$RUNS"/*.merge.pid; do
    n=$(basename "$pidf" .merge.pid)
    pid_file_alive "$pidf" || continue
    start=$(stat -c %Y "$pidf" 2>/dev/null || date +%s)
    phase="starting"; [ "${mname:-}" = "$n" ] && [ -n "${stage:-}" ] && phase="$stage"
    act="-" ; [ -f "$RUNS/$n.merge-tests.log" ] && act="tests log $(idle_of "$RUNS/$n.merge-tests.log")"
    add_run merge "$n" "$phase" "$(bg_elapsed "$start")" "$(spend_of "$n" merge)" "$act"
  done

  # A chain: its step and index from chain.status and chain.log; its queue behind it.
  if pid_file_alive "$RUNS/chain.pid"; then
    chain_state
    start=$(stat -c %Y "$RUNS/chain.pid" 2>/dev/null || date +%s)
    phase="$CHAIN_STEP"
    if [ -n "$CHAIN_STEP" ] && [ "$CHAIN_TOTAL" -gt 0 ]; then
      if [ "$CHAIN_INDEX" -gt 0 ]; then phase="$CHAIN_STEP $CHAIN_INDEX/$CHAIN_TOTAL"; else phase="$CHAIN_STEP ?/$CHAIN_TOTAL"; fi
    fi
    act=$(tail -n1 "$RUNS/chain.log" 2>/dev/null | sed 's/^[0-9-]* [0-9:]* [A-Za-z0-9+-]*  //')
    add_run chain chain "${phase:-running}" "$(bg_elapsed "$start")" "$(spend_of chain chain)" "$(trunc "${act:--}")"
    for i in "${!CHAIN_REMAINING[@]}"; do
      add_queued "$(basename "$CHAIN_QUEUE"): ${CHAIN_REMAINING[$i]} (step $((CHAIN_INDEX + i + 1))/$CHAIN_TOTAL)"
    done
  fi

  # A ws bg command: not a builder, and its log is the only place its progress shows.
  for bpf in "$RUNS"/bg/*.pid; do
    n=$(basename "$bpf" .pid)
    pid_file_alive "$bpf" || continue
    [ -f "$RUNS/bg/$n.exit" ] && continue
    add_run bg "$n" running "$(bg_elapsed "$(stat -c %Y "$bpf" 2>/dev/null || date +%s)")" "?" \
      "$(trunc "$(tail -n1 "$RUNS/bg/$n.log" 2>/dev/null)")"
  done

  # A preview server: its pid file holds "<pid> <port>".
  for sf in "$RUNS"/serve-*.pid; do
    pid_file_alive "$sf" || continue
    n=$(basename "$sf" .pid); n="${n#serve-}"
    port=$(cut -d' ' -f2 "$sf" 2>/dev/null)
    add_run serve "$n" "on :${port:-?}" "$(bg_elapsed "$(stat -c %Y "$sf" 2>/dev/null || date +%s)")" "?" \
      "http://127.0.0.1:${port:-?}/"
  done

  # Dispatched runs whose wrapper has not started yet: a task but no pid at all and no result. A pid file whose
  # process is gone is a wrapper that started and died, not a dispatch still waiting to start. Only a plausibly
  # current one is listed: a stamped name is an archived log of a finished run, and a task file older than
  # QUEUE_MAX_AGE_S is stale. The stale count keeps the hidden dispatches visible.
  stale=0
  for pidf in "$RUNS"/*.task.txt; do
    n=$(basename "$pidf" .task.txt)
    [ -f "$RUNS/$n.pid" ] && continue
    [ -f "$RUNS/$n.result.txt" ] && continue
    [[ "$n" =~ \.[0-9]{8}T[0-9]{6}Z$ ]] && continue
    m=$(stat -c %Y "$pidf" 2>/dev/null) || continue
    [ $(( $(date +%s) - m )) -le "$QUEUE_MAX_AGE_S" ] || { stale=$((stale + 1)); continue; }
    add_queued "dispatched, not started: $n"
  done
  [ "$stale" -eq 0 ] || add_queued "+$stale older, hidden"

  # The same lines ws brief prints for this project, at most three.
  while IFS= read -r n; do
    [ ${#WAITING[@]} -ge 3 ] && break
    [ -n "$n" ] && add_waiting "$n"
  done < <(waiting_lines "$SLUG" "$RUNS" "$PROJECT_PATH" "$PROJECT_BRANCH" 2>/dev/null)
}

frame_has_anything() {
  [ ${#RUN_KIND[@]} -gt 0 ] || [ ${#QUEUED[@]} -gt 0 ] || [ ${#WAITING[@]} -gt 0 ]
}

print_frame() {
  local i
  if ! frame_has_anything; then printf 'nothing running\n'; return; fi
  printf 'ws watch · %s · %s\n\n' "$SLUG" "$(now_local)"
  printf 'Running\n'
  if [ ${#RUN_KIND[@]} -eq 0 ]; then
    printf '  nothing running\n'
  else
    for i in "${!RUN_KIND[@]}"; do
      printf '  %-7s %-28s %-18s %-10s %-8s %s\n' "${RUN_KIND[$i]}" "${RUN_NAME[$i]}" "${RUN_PHASE[$i]}" \
        "${RUN_ELAPSED[$i]}" "${RUN_SPEND[$i]}" "${RUN_ACT[$i]}"
    done
  fi
  printf '\nQueued\n'
  if [ ${#QUEUED[@]} -eq 0 ]; then printf '  nothing queued\n'
  else for i in "${!QUEUED[@]}"; do printf '  %s\n' "${QUEUED[$i]}"; done; fi
  printf '\nWaiting on the operator\n'
  if [ ${#WAITING[@]} -eq 0 ]; then printf '  nothing waiting on you\n'
  else for i in "${!WAITING[@]}"; do printf '  %s\n' "${WAITING[$i]}"; done; fi
}

html_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

# The diffwright palette report-page.py renders in: warm paper in light, near-black #161513 in dark, teal accent.
css() {
  cat <<'CSS'
:root {
  color-scheme: dark;
  --bg: #161513; --surface: #201f1c; --surface-2: #2a2925;
  --text: #ece9e2; --muted: #a9a59c; --border: #3d3b36;
  --accent: #4fd1c0; --accent-ink: #0d1a18;
  --code-bg: #26251f; --table-head: #2a2925;
}
* { box-sizing: border-box; }
html { background: var(--bg); }
body {
  margin: 0; background: var(--bg); color: var(--text);
  font: 16px/1.6 ui-sans-serif, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
}
main { max-width: 68rem; margin: 0 auto; padding: 1.6rem clamp(1rem, 4vw, 2rem) 4rem; }
h1 { font-size: 1.5rem; margin: .2rem 0 1.4rem; }
h2 { font-size: 1.15rem; margin: 2.2rem 0 .7rem; padding-top: .9rem; border-top: 1px solid var(--border); }
.muted { color: var(--muted); font-weight: 400; }
table { border-collapse: collapse; width: 100%; font-size: .92rem; display: block; overflow-x: auto; }
th, td { text-align: left; vertical-align: top; padding: .45rem .6rem; border-bottom: 1px solid var(--border); }
th { background: var(--table-head); font-weight: 640; white-space: nowrap; }
td.name { color: var(--accent); white-space: nowrap; }
ul { padding-left: 1.3rem; }
.foot { margin-top: 3rem; padding-top: 1rem; border-top: 1px solid var(--border); color: var(--muted); font-size: .8rem; }
CSS
}

render_html() {
  local i
  printf '<!doctype html>\n<html lang="en" data-theme="dark">\n<head>\n'
  printf '<meta charset="utf-8">\n<meta name="viewport" content="width=device-width, initial-scale=1">\n'
  printf '<meta http-equiv="refresh" content="%s">\n' "$interval"
  printf '<title>ws watch · %s</title>\n<style>\n' "$(html_escape "$SLUG")"
  css
  printf '</style>\n</head>\n<body>\n<main>\n'
  printf '<h1>ws watch <span class="muted">%s · %s</span></h1>\n' "$(html_escape "$SLUG")" "$(html_escape "$(now_local)")"
  printf '<h2>Running</h2>\n'
  if [ ${#RUN_KIND[@]} -eq 0 ]; then
    printf '<p class="muted">nothing running</p>\n'
  else
    printf '<table>\n<thead><tr><th>Kind</th><th>Name</th><th>Phase</th><th>Elapsed</th><th>Spend</th><th>Last activity</th></tr></thead>\n<tbody>\n'
    for i in "${!RUN_KIND[@]}"; do
      printf '<tr><td>%s</td><td class="name">%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n' \
        "$(html_escape "${RUN_KIND[$i]}")" "$(html_escape "${RUN_NAME[$i]}")" "$(html_escape "${RUN_PHASE[$i]}")" \
        "$(html_escape "${RUN_ELAPSED[$i]}")" "$(html_escape "${RUN_SPEND[$i]}")" "$(html_escape "${RUN_ACT[$i]}")"
    done
    printf '</tbody>\n</table>\n'
  fi
  printf '<h2>Queued</h2>\n'
  if [ ${#QUEUED[@]} -eq 0 ]; then
    printf '<p class="muted">nothing queued</p>\n'
  else
    printf '<ul>\n'
    for i in "${!QUEUED[@]}"; do printf '<li>%s</li>\n' "$(html_escape "${QUEUED[$i]}")"; done
    printf '</ul>\n'
  fi
  printf '<h2>Waiting on the operator</h2>\n'
  if [ ${#WAITING[@]} -eq 0 ]; then
    printf '<p class="muted">nothing waiting on you</p>\n'
  else
    printf '<ul>\n'
    for i in "${!WAITING[@]}"; do printf '<li>%s</li>\n' "$(html_escape "${WAITING[$i]}")"; done
    printf '</ul>\n'
  fi
  printf '<div class="foot">ws watch, refreshed every %ss · runs/%s</div>\n' "$interval" "$(html_escape "$SLUG")"
  printf '</main>\n</body>\n</html>\n'
}

page_dir="" server_pid=""
cleanup_serve() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null
    wait "$server_pid" 2>/dev/null
  fi
  [ -n "$page_dir" ] && rm -rf "$page_dir"
}
serve_page() {
  local i
  page_dir=$(mktemp -d) || die "cannot make a temporary directory for the page"
  trap cleanup_serve EXIT
  trap 'exit 0' INT TERM
  collect
  render_html > "$page_dir/index.html"
  python3 -m http.server "$serve_port" --bind 127.0.0.1 --directory "$page_dir" >/dev/null 2>&1 &
  server_pid=$!
  for i in $(seq 1 50); do
    kill -0 "$server_pid" 2>/dev/null || break
    (exec 3<>"/dev/tcp/127.0.0.1/$serve_port") 2>/dev/null && break
    sleep 0.1
  done
  kill -0 "$server_pid" 2>/dev/null || die "could not serve on 127.0.0.1:$serve_port (is the port taken?)"
  if [ -n "${WS_BROWSER_CMD:-}" ]; then
    printf 'open it: %s http://127.0.0.1:%s/\n' "$WS_BROWSER_CMD" "$serve_port"
  else
    printf 'open it: http://127.0.0.1:%s/\n' "$serve_port"
  fi
  while :; do
    sleep "$interval"
    collect
    # A browser may fetch while the next frame is written: write beside it and move it into place.
    render_html > "$page_dir/index.html.tmp" || continue
    mv "$page_dir/index.html.tmp" "$page_dir/index.html"
  done
}

if $once; then collect; print_frame; exit 0; fi
if [ -n "$serve_port" ]; then serve_page; exit 0; fi
while :; do
  clear 2>/dev/null || printf '\033c'
  collect
  print_frame
  sleep "$interval"
done
