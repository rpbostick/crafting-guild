#!/usr/bin/env bash
# Check a finished run's structured result against the branch instead of trusting it.
# Usage: check-result.sh [--project slug] [--since sha] <name>
set -uo pipefail
. "$(dirname "$0")/lib.sh"
slug="" since=""
while [ $# -gt 0 ]; do case "$1" in --project) slug="$2"; shift 2 ;; --since) since="$2"; shift 2 ;; *) break ;; esac; done
name="${1:?usage: check-result.sh [--project slug] [--since sha] <name>}"
load_project "$slug"; wt="$(worktree_dir "$name")"
log="$RUNS/$name.jsonl"
ev="${log%.jsonl}.events.jsonl"; [ "$ev" = "$log" ] && ev="$log.events.jsonl"
res=$(result_json "$log")
# An OpenCode run that reported a retry or error in its event file: a recovered retry leaves a valid result, so
# the outcome is a limit only when the run has no valid result to show for it.
result_ok=0
if [ -n "$res" ] && [ "$(printf '%s' "$res" | jq -r 'if .structured_output == null then "null" else "ok" end' 2>/dev/null)" = ok ]; then result_ok=1; fi
# A run stopped by the usage limit: say so, with the reset time as an epoch, so ws chain can wait and resume.
if limit_report "$name" "$([ "$result_ok" = 0 ] && echo 1 || echo 0)"; then
  echo "partial work, if any, is in $wt"; exit 3
fi
if [ -z "$res" ]; then
  echo "NO RESULT: no result event in $log (still running, killed, or crashed). Last line:"; tail -c 300 "$log" 2>/dev/null; exit 2
fi
problems=0; flag() { echo "FAIL  $*"; problems=$((problems+1)); }; ok() { echo "ok    $*"; }
# A log no row of .ws-evidence/runs.tsv names was written by hand: it ends with whatever the builder typed, so a
# result can cite "tests passed" with nothing showing the command ran or how it ended. Only a .ws-evidence/*.log is
# a run log: the runner writes <label>.log and nothing else, so a rendered page, a screenshot or a note the result
# cites can carry no row. A tree with no runs.tsv at all reads the same way: the run never used the runner (a
# branch from before the runner is rare, a run that skipped it is not), so it gets the missing-row message too.
evidence_log() {  # evidence_log <cited path>: the worktree-relative .ws-evidence/ log it names, when it exists
  local p="$1"
  case "$p" in *.log) ;; *) return 1 ;; esac
  case "$p" in .ws-evidence/*.log) if [ -f "$wt/$p" ]; then printf '%s\n' "$p"; return 0; fi; return 1 ;; esac
  [ -f "$wt/.ws-evidence/$p" ] || return 1
  printf '.ws-evidence/%s\n' "$p"
}
row_state() {  # row_state <worktree-relative .ws-evidence path>: row, no_row, or no_tsv when runs.tsv is absent
  local tsv="$wt/.ws-evidence/runs.tsv"
  [ -f "$tsv" ] || { echo no_tsv; return 0; }
  # The runner writes .ws-evidence/<label>.log and a row holding that label, so the label is the log's base name.
  if awk -F'\t' -v f="$1" 'NR > 1 && $2 != "" && ".ws-evidence/" $2 ".log" == f { found = 1 } END { exit found ? 0 : 1 }' "$tsv"; then
    echo row
  else
    echo no_row
  fi
}
row_note() { printf '%s has no row in .ws-evidence/runs.tsv: run the command through bin/ws-run <label> <command> so the log records its exit code' "$1"; }
tsv_note() { printf '%s: .ws-evidence/runs.tsv is missing, so nothing shows the command ran: run it through bin/ws-run <label> <command>' "$1"; }
# The form a cited word names after its citation suffix: the whole word first, so a real file called "x:1" stays
# itself, then "::test_x", then a line number or list ("a.md:345", "a.md:12-20,24"), then a test id.
resolve_cited_path() {
  local p="$1"
  if [ ! -e "$wt/$p" ] && [ ! -e "$wt/.ws-evidence/$p" ]; then
    case "$p" in ?*::*) p="${p%%::*}" ;; esac
  fi
  if [ ! -e "$wt/$p" ] && [ ! -e "$wt/.ws-evidence/$p" ]; then
    [[ "$p" =~ ^(.+):[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] && p=${BASH_REMATCH[1]}
  fi
  if [ ! -e "$wt/$p" ] && [ ! -e "$wt/.ws-evidence/$p" ]; then
    [[ "$p" =~ ^(.+):[Tt]est[A-Za-z0-9_]*$ ]] && p=${BASH_REMATCH[1]}
  fi
  printf '%s' "$p"
}
cost_json=$(python3 -I "$WS/scripts/run_cost.py" --jsonl "$log" --db "$WS_ALLOWANCE_DB" --prices "$WS_ALLOWANCE_PRICES" 2>/dev/null || true)
cost_value=$(printf '%s' "$cost_json" | jq -r '.value // empty' 2>/dev/null)
cost_estimate=$(printf '%s' "$cost_json" | jq -r '.estimate // false' 2>/dev/null)
cost_reason=$(printf '%s' "$cost_json" | jq -r '.reason // empty' 2>/dev/null)
if [ -z "$cost_value" ]; then cost="?${cost_reason:+ ($cost_reason)}"
elif [ "$cost_estimate" = true ]; then cost=$(printf '~$%.4f' "$cost_value")
else cost=$(printf '$%.4f' "$cost_value"); fi
dur_ms=$(printf '%s' "$res" | jq -r '.duration_ms // empty')
if [ -n "$dur_ms" ]; then dur="$(awk -v ms="$dur_ms" 'BEGIN { printf "%.0fmin\n", int(ms / 60000) }')"
else dur='? (unmeasured: no duration)'; fi
out_tokens=$(printf '%s' "$res" | jq -r '.usage.output_tokens // empty')
cache_read=$(printf '%s' "$res" | jq -r '.usage.cache_read_input_tokens // empty')
if [ -n "$out_tokens" ]; then tok="out=$out_tokens"; else tok='out=? (unmeasured: no output tokens)'; fi
if [ -n "$cache_read" ]; then tok="$tok cache_read=$cache_read"
else tok="$tok cache_read=? (unmeasured: no cache reads)"; fi
claude_version=$(sed -n 's/^claude_version=//p' "$RUNS/$name.task.txt" 2>/dev/null | tail -1)
opencode_version=$(printf '%s' "$res" | jq -r '.opencode_version // empty' 2>/dev/null || true)
variant=$(printf '%s' "$res" | jq -r '.variant // empty' 2>/dev/null || true)
so=$(printf '%s' "$res" | jq -c '.structured_output // empty')
if [ -z "$so" ] || [ "$so" = "null" ]; then
  flag "no structured result: $(printf '%s' "$res" | jq -r '.result // .subtype // "?"' | head -c 200)"
  echo "cost=$cost $dur $tok"; exit 1
fi
echo "$(printf '%s' "$so" | jq -r '.status'): $(printf '%s' "$so" | jq -r '.summary' | head -c 200)"
# A visible change leaves a render: a `UI: yes` task without one does not check out, whatever the result says.
if task_is_ui "$name"; then
  # Fetched web sources under given/ are inputs, not the builder's render.
  if find "$wt/.ws-evidence" -path "$wt/.ws-evidence/given" -prune -o -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.webp' -o -iname '*.html' \) -print -quit 2>/dev/null | grep -q .; then
    ok "UI task has a render in .ws-evidence/"
  else
    flag "UI task without a render in .ws-evidence/"
  fi
fi
# The four edge-case questions a green unit suite cannot see: platform, clock, stored shape, state that resets.
# A light track warns; the full track does not check out until each one has an answer (`n/a` is an answer).
ec_missing=$(printf '%s' "$so" | jq -r '. as $o | ($o.edge_cases | if type == "object" then . else {} end) as $ec | ["platform","time","stored_data","state_resets"] | map(. as $k | select((($ec[$k] // "") | tostring | gsub("\\s"; "")) == "")) | join(", ")')
if [ -n "$ec_missing" ]; then
  if task_is_light "$name"; then echo "note  light-track result has no edge_cases answer for: $ec_missing"
  else flag "no edge_cases answer for: $ec_missing"; fi
else ok "edge_cases answered for platform, time, stored_data, state_resets"; fi
for c in $(printf '%s' "$so" | jq -r '.commits[]?'); do
  if git -C "$wt" cat-file -e "${c}^{commit}" 2>/dev/null && git -C "$wt" merge-base --is-ancestor "$c" HEAD 2>/dev/null; then ok "commit $(short "$c") is on the branch"; else flag "claimed commit $c is not on the branch"; fi
done
if [ "$(printf '%s' "$so" | jq -r '.tests == null')" = "false" ]; then
  lp=$(printf '%s' "$so" | jq -r '.tests.log_path'); t=$(printf '%s' "$so" | jq -r '"\(.tests.passed) passed, \(.tests.failed) failed (\(.tests.command))"')
  # Builders sometimes follow the path with prose ("runs.tsv (logs: a.log, b.log)"): the path is the first word.
  [ -n "$lp" ] && [ ! -f "$wt/$lp" ] && [ -f "$wt/${lp%% *}" ] && lp="${lp%% *}"
  # A suite run in parts names several logs ("a.log, b.log, c.log"): every one must exist (the list's
  # first word carries a trailing comma, so the first-word rule above does not find it).
  if [ -n "$lp" ] && [ ! -f "$wt/$lp" ]; then
    missing=$(printf '%s' "$lp" | tr ',' '\n' | sed 's/^ *//;s/ *$//;s/[`)]*$//' | awk 'NF' | while read -r one; do [ -f "$wt/$one" ] || echo "$one"; done | paste -sd' ')
    [ -z "$missing" ] && lp="$(printf '%s' "$lp" | tr ',' '\n' | sed 's/^ *//;s/ *$//' | awk 'NF' | head -1) (and the rest of the list)"
  fi
  if [ -n "$lp" ] && { [ -f "$wt/$lp" ] || [ -f "$wt/${lp%% *}" ]; }; then ok "tests $t, log at $lp"; else flag "tests claimed ($t) but no log at ${lp:-<none>}"; fi
  # The test log is what the evidence runner exists for, so the full track does not check out without a row; the
  # light track warns instead of failing. A missing runs.tsv is the same finding said the same way.
  if [ -n "$lp" ]; then
    for one in $(printf '%s' "$lp" | tr ',' '\n' | sed 's/^ *//;s/ *$//;s/[`)]*$//' | awk 'NF'); do
      rel=$(evidence_log "$one") || continue
      case "$(row_state "$rel")" in
        row) ;;
        no_tsv) if task_is_light "$name"; then echo "note  tests log $(tsv_note "$rel")"; else flag "tests log $(tsv_note "$rel")"; fi ;;
        *) if task_is_light "$name"; then echo "note  $(row_note "$rel")"; else flag "tests log $(row_note "$rel")"; fi ;;
      esac
    done
  fi
else echo "note  no tests run"; fi
# Done-when, item by item: a "done" with an item not met is a false claim; an observed item must cite
# evidence that exists; an item met on inference alone is shown so the review can judge it.
if [ "$(printf '%s' "$so" | jq 'has("done_when")')" = true ]; then
  nw=$(printf '%s' "$so" | jq '.done_when | length')
  if [ "$nw" -eq 0 ]; then
    tf=$(task_file "$name"); if [ -n "$tf" ] && grep -qiE '^#+ *done when|done when:' "$tf" 2>/dev/null; then flag "the task states a done-when but the result reports none"; fi
  fi
  notmet=$(printf '%s' "$so" | jq '[.done_when[] | select(.status != "met")] | length')
  [ "$(printf '%s' "$so" | jq -r '.status')" = "done" ] && [ "$notmet" -gt 0 ] && flag "status done, but $notmet done-when item(s) are not met"
  while IFS=$'\t' read -r st basis item ev; do
    [ -n "$st" ] || continue
    line="done-when $st ($basis): $(printf '%s' "$item" | head -c 120)"
    if [ "$st" != met ]; then echo "note  $line"; continue; fi
    if [ "$basis" = inferred ]; then echo "note  $line: inferred, not run ($(printf '%s' "$ev" | head -c 120))"; continue; fi
    # First word of the evidence, without the punctuation of the sentence it opens (".ws-evidence/a.log: 192");
    # a bare file name ("a.log") is looked up in .ws-evidence/ too.
    path=${ev%% *}; path=${path//\`/}
    # A cited line ("reports/a.md:345", "a.md:12-20", "a.md:11,13,16") names the file before the colon, unless
    # the word already names a file. A test id ("file.py::test_x", "file.py:test_x") names the file before the
    # suffix, as a line number does. A path followed by the punctuation of prose ("x.log's", "x.log,") names the
    # file up to that punctuation. Strip one trailing mark at a time and resolve the citation suffix again on each
    # stripped form, so "a.md:12,14." and ".log:93," resolve to the file; take the first form that exists. A word
    # with no file behind it keeps its resolved form for the flag, which tests the fully punctuation-stripped form,
    # so a missing "t.log:" or "x.log," is still flagged instead of read as a bare name that names no evidence path.
    cited=$(resolve_cited_path "$path")
    if [ -e "$wt/$cited" ] || [ -e "$wt/.ws-evidence/$cited" ]; then
      path=$cited; check=$path
    else
      # The resolved word is what the flag names, as a missing ":line" citation has always been reported by the
      # file it names rather than the whole word; the stripped word decides whether it names an evidence path.
      base=$cited; found=0
      form=$path
      curly=$(printf '\342\200\231')
      while :; do
        case "$form" in
          *\'s) next=${form%\'s} ;;
          *"$curly"s) next=${form%"$curly"s} ;;
          *\') next=${form%\'} ;;
          *"$curly") next=${form%"$curly"} ;;
          *,) next=${form%,} ;;
          *\;) next=${form%;} ;;
          *:) next=${form%:} ;;
          *\)) next=${form%)} ;;
          *.) next=${form%.} ;;
          *\") next=${form%\"} ;;
          *) break ;;
        esac
        [ "$next" = "$form" ] && break
        form=$next
        cited=$(resolve_cited_path "$form")
        if [ -e "$wt/$cited" ] || [ -e "$wt/.ws-evidence/$cited" ]; then path=$cited; found=1; break; fi
      done
      if [ "$found" = 1 ]; then
        check=$path
      else
        path=$base
        check=$(resolve_cited_path "$form")
      fi
    fi
    if [[ "$check" == */* || "$check" == *.log || "$check" == *.png || "$check" == *.txt ]] && [[ "$check" != http* ]] && [ ! -e "$wt/$check" ] && [ ! -e "$wt/.ws-evidence/$check" ] && ! git -C "$wt" cat-file -e "${check}^{commit}" 2>/dev/null; then
      flag "$line: evidence $path is not in the worktree"
    elif rel=$(evidence_log "$check"); then
      # The same runner rule as the test log: a hand-written evidence file carries no recorded exit code, and a
      # missing runs.tsv means no command was recorded at all.
      case "$(row_state "$rel")" in
        row) ok "$line" ;;
        no_tsv) echo "note  $line: $(tsv_note "$rel")" ;;
        *) echo "note  $line: $(row_note "$rel")" ;;
      esac
    else ok "$line"; fi
  done < <(printf '%s' "$so" | jq -r '.done_when[] | [.status, .basis, (.item | gsub("[\t\n]"; " ")), (.evidence | gsub("[\t\n]"; " "))] | @tsv')
  nu=$(printf '%s' "$so" | jq '.unknowns | length'); [ "$nu" -gt 0 ] && echo "note  unknowns: $(printf '%s' "$so" | jq -c '.unknowns')"
else echo "note  no done-when report (a result from before the field existed)"; fi
# Denials reach check-result two ways: OpenCode's parsed tool errors on the result line, and the permission
# events the builder's plugin wrote. They are merged so a denied call is listed once, in the shape Claude uses.
evden='[]'
[ -f "$ev" ] && evden=$(python3 -I "$WS/scripts/opencode_run.py" events-denials "$ev" 2>/dev/null) || evden='[]'
[ -n "$evden" ] || evden='[]'
all=$(printf '%s' "$res" | jq -c --argjson extra "$evden" '(.permission_denials // []) + $extra | unique_by([.tool_name, (.tool_input | tojson)])') || all='[]'
nd=$(printf '%s' "$all" | jq 'length'); nr=$(printf '%s' "$so" | jq '.denied | length')
if [ "$nd" -gt 0 ]; then echo "note  $nd denied call(s) (agent listed $nr): $(printf '%s' "$all" | jq -c '[.[] | (.tool_input.command // .tool_name)][:5]')"; else ok "no denied calls"; fi
if [ -n "$since" ]; then
  unlisted=$(git -C "$wt" rev-list "$since..HEAD" 2>/dev/null | while read -r c; do printf '%s' "$so" | jq -e --arg c "$c" --arg s "$(short "$c")" '.commits | index($c) // index($s)' >/dev/null || short "$c"; done | paste -sd' ')
  [ -n "$unlisted" ] && echo "note  commits made but not listed: $unlisted"
fi
d=$(git -C "$wt" status --short -uno | wc -l); u=$(git -C "$wt" status --short | grep -c "^??" || true); [ "$d" -gt 0 ] && echo "note  $d modified tracked file(s) left uncommitted"; [ "$u" -gt 0 ] && echo "note  $u untracked file(s) in the worktree (logs, caches)"
nq=$(printf '%s' "$so" | jq '.open_questions | length'); [ "$nq" -gt 0 ] && echo "note  open questions: $(printf '%s' "$so" | jq -c '.open_questions')"
# Web sources the builder asked for (a run with no web tool of its own): ws chain stops on these lines, ws web answers them.
nweb=$(printf '%s' "$so" | jq '.web_requests // [] | length')
[ "$nweb" -gt 0 ] && [ "$(printf '%s' "$so" | jq -r '.status')" = "done" ] && flag "status done, but the result asks for $nweb web source(s)"
printf '%s' "$so" | jq -r '.web_requests // [] | to_entries[] | .value as $r
  | "web   request \(.key + 1): \(if ($r.url // "") != "" then $r.url else "search: \($r.query // "(no url or query)")" end); why: \($r.why // ""); needed: \($r.needed // "")"
  | gsub("[\t\n]"; " ") | .[0:400]'
echo "cost=$cost $dur $tok tip=$(git -C "$wt" rev-parse --short HEAD)${claude_version:+ claude=$claude_version}${opencode_version:+ opencode=$opencode_version}${variant:+ variant=$variant}"
[ "$problems" -eq 0 ]
