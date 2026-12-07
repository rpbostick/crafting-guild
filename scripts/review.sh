#!/usr/bin/env bash
# One review per branch, before merge. Read-only reviewer, confined to the worktree; the diff goes on stdin to
# Claude or in the prompt to OpenCode. With WS_REVIEW_AGENT empty it runs on the only installed client, or picks by
# the changed files when both are, so a single-client install needs no setting.
# Usage: review.sh [--project slug] [--budget USD] [--model M|provider/model] [--agent claude|opencode]
#                  [--passes N] [--variant <name>] [--print-prompt] <name>
# --variant is OpenCode's model variant (its reasoning effort); every pass gets it. It has no meaning on Claude, so
# a Claude review ignores it.
# --print-prompt prints the reviewer's whole prompt and stops before running the reviewer.
# --passes N (1-3, default WS_REVIEW_PASSES) runs N independent reviews and writes their union: every pass's blocking
# findings and suggestions, deduped by file and a line within 5 for the same fault (blocking) or by line alone
# (suggestions), a suggestion dropped when a blocking finding names the same fault, and the strictest verdict. A branch
# whose changed files are all `.md` reviews once unless --passes says otherwise; anything else uses WS_REVIEW_PASSES.
# Two or three passes run at the same time and are unioned in pass order. Each pass keeps its own files beside the record
# (<record>.pass<i>.json and its .raw); a pass retried once writes <record>.pass<i>.retry1.json.raw and
# <record>.pass<i>.retry1.err beside them, so no attempt truncates a log another attempt may still be writing. Every
# record carries `passes`: 1 for a one-pass review,
# so a reader can tell its count apart from a review written before the field existed. A review written beside a record
# (--out) runs one pass unless --passes says otherwise, so a shadow or a comparison stays one review per arm.
# --worktree, --base and --out are used by review-compare: review another checkout and write beside the record.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
slug="" budget="$WS_REVIEW_BUDGET" model="$WS_REVIEW_MODEL" model_flag="" variant="" show_prompt=false
agent="${WS_REVIEW_AGENT:-}" agent_reason=""
[ -n "$agent" ] && agent_reason="WS_REVIEW_AGENT"
wt_override="" base_override="" out_base="" passes="" passes_flag=""
while [ $# -gt 0 ]; do case "$1" in
  --passes) passes="$2"; passes_flag=1; shift 2 ;;
  --project) slug="$2"; shift 2 ;; --budget) budget="$2"; shift 2 ;; --model) model="$2"; model_flag=1; shift 2 ;;
  --variant) variant="$2"; shift 2 ;;
  --agent) agent="$2"; agent_reason="--agent"; shift 2 ;; --worktree) wt_override="$2"; shift 2 ;; --base) base_override="$2"; shift 2 ;;
  --out) out_base="$2"; shift 2 ;; --print-prompt) show_prompt=true; shift ;; *) break ;; esac; done
name="${1:?usage: review.sh [flags] <name>}"
# A branch is docs-only when its diff is not empty and every changed path ends in `.md`; any script, bin, config,
# project entry or test file makes it code. This decides the pass count only, not the review agent.
docs_only_branch() { # <changed files, one per line>
  local path any=""
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    any=1
    case "$path" in *.md) ;; *) return 1 ;; esac
  done <<< "$1"
  [ -n "$any" ]
}
case "${WS_REVIEW_SHADOW:-}" in ""|opencode) ;; *) die "WS_REVIEW_SHADOW is '${WS_REVIEW_SHADOW}'; set it to opencode or leave it empty" ;; esac
load_project "$slug"; wt="${wt_override:-$(worktree_dir "$name")}"; br="$(branch_of "$name")"
[ -d "$wt" ] || die "no worktree for $name"
[ "$(git -C "$wt" status --short -uno | wc -l)" -eq 0 ] || die "worktree has modified tracked files; commit or discard first"
unt=$(git -C "$wt" status --short | grep -c "^??" || true); [ "$unt" -gt 0 ] && note "$unt untracked file(s) in the worktree are not part of the branch"
# A review of the branch has no builder run pid of its own: record one for the time it runs, so `ws watch` shows
# the pass it is on and a dead process leaves nothing to mistake for a live review. A review written beside another
# record (review-compare, a shadow) belongs to that record, not to the branch's own live review, so it writes none.
if [ -z "$out_base" ]; then
  echo $$ > "$RUNS/$name.review.pid"
  trap 'rm -f "$RUNS/$name.review.pid"' EXIT
fi
tip=$(git -C "$wt" rev-parse HEAD); base="${base_override:-$(git -C "$PROJECT_PATH" merge-base "$PROJECT_BRANCH" "$br")}"
[ -n "$base" ] || die "no merge base for $br"
[ "$tip" != "$base" ] || die "branch $br has no commits beyond $PROJECT_BRANCH"
stat=$(git -C "$PROJECT_PATH" diff --stat "$base" "$tip" | tail -40)
files=$(git -C "$PROJECT_PATH" diff --name-only "$base" "$tip")
if [ -z "$passes_flag" ]; then
  if [ -n "$out_base" ]; then
    passes=1
  elif docs_only_branch "$files"; then
    passes=1
    note "docs-only branch: one review pass"
  else
    passes="${WS_REVIEW_PASSES:-1}"
  fi
fi
case "$passes" in 1|2|3) ;; *) die "--passes and WS_REVIEW_PASSES take 1, 2 or 3, not '$passes'" ;; esac
if [ -z "$agent_reason" ]; then
  agent=$(auto_review_agent "$files")
  have_claude=""; have_opencode=""
  client_installed claude && have_claude=1
  client_installed opencode && have_opencode=1
  if [ -n "$have_claude" ] && [ -z "$have_opencode" ]; then agent_reason="only claude is installed"
  elif [ -n "$have_opencode" ] && [ -z "$have_claude" ]; then agent_reason="only opencode is installed"
  elif [ "$agent" = opencode ]; then agent_reason="docs-only branch"
  elif [ -z "$files" ]; then agent_reason="no changed files"
  else agent_reason="branch changes files outside the docs paths"; fi
fi
case "$agent" in claude|opencode) ;; *) die "unknown agent '$agent' (claude or opencode)" ;; esac
[ "$agent" = opencode ] && opencode_bin >/dev/null
note "review agent: $agent ($agent_reason)"
if [ "$agent" = opencode ]; then
  # A review model for OpenCode is a provider/model ID, and has no light-track alias of its own.
  [ -n "$model_flag" ] || model="$WS_OPENCODE_MODEL"
  case "$model" in */*) ;; *) die "--agent opencode takes a provider/model ID for --model, not '$model'" ;; esac
elif [ -z "$model_flag" ] && [ -n "${WS_REVIEW_MODEL_LIGHT:-}" ] && task_is_light "$name"; then
  # A light-track branch reviews on the cheaper model unless --model says otherwise.
  model="$WS_REVIEW_MODEL_LIGHT"; note "light track: reviewing on $model"
fi
diff=$(git -C "$PROJECT_PATH" diff "$base" "$tip" -- . ':(exclude)*.svg' ':(exclude)*.png' ':(exclude)*.lock' ':(exclude)*.min.js' ':(exclude)*.obj' ':(exclude)*.stl' ':(exclude)*.3mf' ':(exclude)*.glb' ':(exclude)*.gltf' ':(exclude)*.csv')
bytes=${#diff}; capped=""
if [ "$bytes" -gt 200000 ]; then diff="${diff:0:200000}"; capped="(diff truncated at 200 KB of $bytes; read the files for the rest)"; fi
commits=$(git -C "$PROJECT_PATH" log --format='%h %s' "$base..$tip")
# The rules a script can check, checked first; the reviewer takes these as given and spends its budget on judgment.
# Another project's plan that names this branch may need it to stay as it is (a demo, a recording): say so before the merge.
plans_root="${WS_PLANS_DIR:-$WS/plans}"
others=$(grep -rlw --include='*.md' -e "$name" "$plans_root" 2>/dev/null | grep -v "^$plans_root/$SLUG/" | sed "s|^$plans_root/|plans/|" | head -5)
[ -z "$others" ] || note "$name is named in other projects' plans; read them before merging: $(echo $others)"
pre_args=(--project "$SLUG"); [ -n "$wt_override" ] && pre_args+=(--worktree "$wt_override"); [ -n "$base_override" ] && pre_args+=(--base "$base_override")
pre=$("$WS/scripts/precheck.sh" "${pre_args[@]}" "$name" 2>&1)
pre_file="$RUNS/$name.precheck.txt"; [ -n "$out_base" ] && pre_file="$out_base.precheck.txt"
printf '%s\n' "$pre" > "$pre_file"
# Claim sentences in added prose and comments: a script can see a sentence that says what the code does ("only",
# "every", "always", "never", "all", "must", "cannot", "regardless", "except"); whether the code keeps it is the
# reviewer's. It prints none when the diff adds no such sentence.
cl_args=(--project "$SLUG"); [ -n "$wt_override" ] && cl_args+=(--worktree "$wt_override"); [ -n "$base_override" ] && cl_args+=(--base "$base_override")
claims=$("$WS/scripts/claims.sh" "${cl_args[@]}" "$name" 2>&1)
claims_file="$RUNS/$name.claims.txt"; [ -n "$out_base" ] && claims_file="$out_base.claims.txt"
printf '%s\n' "$claims" > "$claims_file"
# Test-quality candidates: a script can see a bare bound, a test with no assertion, a test that names no changed
# path, a duplicate or a missing failing-before run; whether a test really exercises the change is the reviewer's.
tq_args=(--project "$SLUG"); [ -n "$wt_override" ] && tq_args+=(--worktree "$wt_override"); [ -n "$base_override" ] && tq_args+=(--base "$base_override")
tq=$("$WS/scripts/test-quality.sh" "${tq_args[@]}" "$name" 2>&1)
tq_file="$RUNS/$name.test-quality.txt"; [ -n "$out_base" ] && tq_file="$out_base.test-quality.txt"
printf '%s\n' "$tq" > "$tq_file"
# Evidence claims: a done-when item that reports met on observed evidence is suspect when the path it names is
# missing, or when it claims a failing-before run and the named log holds no failure marker. Whether the cited
# evidence really backs the item is the reviewer's call.
ec_args=(--project "$SLUG"); [ -n "$wt_override" ] && ec_args+=(--worktree "$wt_override")
ec=$("$WS/scripts/evidence-claims.sh" "${ec_args[@]}" "$name" 2>&1)
ec_file="$RUNS/$name.evidence-claims.txt"; [ -n "$out_base" ] && ec_file="$out_base.evidence-claims.txt"
printf '%s\n' "$ec" > "$ec_file"
ec_note=""
[ "$ec" = none ] || ec_note="Evidence-claim check (scripts/evidence-claims.sh, already run on this run's report; candidates, not verdicts; judge each FLAG: a done-when item whose observed evidence is missing, or whose failing-before log has no failure marker, may be unbacked):
$ec"
# ws teeth's verdict, only when it was run at this SHA: a toothless test is a blocking finding the reviewer must
# judge (the model that wrote the test does not get the last word). A result for another SHA is stale and omitted.
teeth_note=""
teeth_file="$RUNS/$name.teeth.txt"
if [ -f "$teeth_file" ] && [ "$(sed -n 's/^sha: //p' "$teeth_file" | head -1)" = "$tip" ]; then
  teeth_verdict=$(head -1 "$teeth_file"); teeth_files=$(sed -n 's/^test files: //p' "$teeth_file" | head -1)
  case "$teeth_verdict" in
    "teeth: toothless"*) teeth_note="Teeth: toothless (the branch's tests still pass with its non-test changes reverted${teeth_files:+; test files: $teeth_files}). A toothless result is a blocking finding under rule 2 unless you can say why the test is still sound." ;;
    "teeth: ok"*) teeth_note="Teeth: ok (the branch's tests fail once its non-test changes are reverted${teeth_files:+; test files: $teeth_files})." ;;
    "teeth: error"*) teeth_note="Teeth: error (the test run crashed before reporting a failing test; read ${teeth_file#"$WS"/})." ;;
    "teeth: n/a"*) teeth_note="Teeth: n/a (${teeth_verdict#teeth: n/a })." ;;
  esac
fi
# The task's done-when and the builder's own report of it, so the review checks each item against the
# diff and the evidence instead of rediscovering what was asked.
tf=$(task_file "$name"); dw=""
[ -n "$tf" ] && [ -f "$tf" ] && dw=$(awk 'tolower($0) ~ /^#+ *done when/ {on=1; next} on && /^#/ {exit} on' "$tf")
[ -z "$dw" ] && [ -n "$tf" ] && [ -f "$tf" ] && dw=$(grep -iE 'done when' "$tf" | head -5)
report=$(result_json "$RUNS/$name.jsonl" | jq -r '.structured_output // empty | . as $o | ($o.edge_cases | if type == "object" then . else {} end) as $ec | "status: \(.status)\n" + ((.done_when // []) | map("- \(.status) (\(.basis)): \(.item) | evidence: \(.evidence)") | join("\n")) + "\nunknowns: \((.unknowns // []) | join("; "))" + "\nedge_cases:\n" + (["platform","time","stored_data","state_resets"] | map(. as $k | "- \($k): \(($ec[$k] // "(missing)") | tostring)") | join("\n"))' 2>/dev/null)
# Claude reads the diff on stdin, but `opencode run` closes stdin so it cannot wait on a prompt nobody sends: the
# OpenCode prompt carries the diff after this text instead.
diff_where="on stdin"; [ "$agent" = opencode ] && diff_where="below"
# 2.x has no --pure, so the review runs from the workspace and cannot load the branch's `.opencode` plugins or
# `opencode.json`. The branch is then read by absolute path under the read-only config's external-directory grant.
review_where="working directory $wt (read-only)"
files_for_review="$files"
evidence_dir=".ws-evidence/"
if [ "$agent" = opencode ] && [ "$(opencode_line)" = 2 ]; then
  review_where="branch checkout at $wt (read-only); this run's working directory is the workspace, so read the branch's files under $wt by absolute path"
  files_for_review=$(printf '%s\n' "$files" | sed "s|^|$wt/|")
  evidence_dir="$wt/.ws-evidence/"
fi
prompt="You are the reviewer for branch $br of project $SLUG, $review_where. Review the whole branch against the checklist and answer with the JSON verdict.

# Your role
$(cat "$WS/agents/reviewer.md")

# Lessons
$(lessons_for reviewer "$agent")

# Checklist
$(cat "$WS/checklist.md")

# Branch
Commits since $PROJECT_BRANCH:
$commits

Changed files:
$files_for_review

Diff stat:
$stat

The task's done-when:
${dw:-(the task file states none)}

The builder's report of it (claims to check, not facts):
${report:-(no structured report from the builder)}

Mechanical precheck (scripts/precheck.sh, already run on this branch; take its ok lines as checked, judge each FLAG: a real defect is blocking under its rule, a false alarm is not a finding):
$pre
${teeth_note:+$(printf '\n%s\n' "$teeth_note")}
Claims in the diff (scripts/claims.sh, already run on this branch; candidates, not verdicts; check each against the code that does it and treat a sentence the code does not keep as a false claim):
$claims
Test-quality check (scripts/test-quality.sh, already run on this branch; these are candidates, not verdicts. Judge each FLAG: a test that cannot fail is blocking under rule 2, one that names no changed path may still exercise it through an entrypoint, a false alarm is not a finding):
$tq
${ec_note:+$(printf '\n%s\n' "$ec_note")}
In the JSON, \`blocking\` and \`suggestions\` are always arrays: write \`[]\`, never \`false\` or \`true\`, and never a second key for the findings; \`rule\` is a number or a short string. Each \`blocking\` item is \`{\"file\", \"line\", \"rule\", \"why\"}\` and each \`suggestions\` item is \`{\"file\", \"line\", \"why\"}\`: \`why\` carries the finding text, never \`finding\`, \`message\` or \`reason\`, and \`file\` and \`line\` are required.

The full diff is $diff_where $capped. Read any changed file in full with Read when you need context. Logs and renders the builder saved are under ${evidence_dir} in the worktree (untracked, so not in the diff); read them there."
if $show_prompt; then printf '%s\n' "$prompt"; exit 0; fi
# A Claude review spends Claude money like ws claude and a Claude builder, so it honours the same day cap. Several
# passes start one client each, so the check sees the whole spend the review is about to make, not one pass's share.
# The rows themselves are appended per attempt from run_pass (see record_review_spend): the preflight orders the
# budget × passes check before any attempt, and moving that append into one of the pass branches would hide the
# single-pass path and every failed attempt from the next check.
if [ "$agent" = claude ]; then
  claude_cap_check "$(LC_ALL=C awk -v b="$budget" -v p="${passes:-1}" 'BEGIN { printf "%g", b * p }')"
fi
out="$RUNS/$name.review.json"; errf="$RUNS/$name.review.err"; mdf="$RUNS/$name.review.md"
if [ -n "$out_base" ]; then out="$out_base.json"; errf="$out_base.err"; mdf="$out_base.md"; fi
oc_config="$RUNS/$name.opencode-review.json"
oc_prompt="$RUNS/$name.review-prompt.txt"
# Beside a record (a shadow, review-compare) key both by the out base: another review of the same name can run
# at the same time.
if [ -n "$out_base" ]; then oc_config="$out_base.opencode-review.json"; oc_prompt="$out_base.review-prompt.txt"; fi
# The result lines a client wrote into a raw log. `grep -a` keeps a log whose truncation left NUL bytes from being
# reported as a binary match instead of its lines, and `fromjson?` drops a line a partial or interleaved write left
# unparsable, so a whole line written after it still counts.
review_result_lines() { # <raw>
  tr -d '\000' < "$1" 2>/dev/null | grep -a '"type":"result"' | jq -R -c 'fromjson? // empty' 2>/dev/null
}
review_last_result_line() { review_result_lines "$1" | tail -1; }
review_structured_output() { review_result_lines "$1" | jq -c 'select(.structured_output != null) | .structured_output' 2>/dev/null | tail -1; }
# One Claude pass attempt's spend goes to the day-cap ledger here, inside run_pass, so every path that runs an
# attempt records exactly one row: the single-pass path, each pass of a multi-pass review and each retry. A failed
# attempt appends before it returns, with the budget and unknown-cost, because a killed or failed pass spent up to
# its budget and must stay visible to the next preflight. An OpenCode review appends nothing.
record_review_spend() { # <result json holding total_cost_usd, is_error and api_error_status>
  [ "$agent" = claude ] || return 0
  claude_ledger_append "$SLUG" "$name" review "$budget" "$1"
}
# One review on the chosen agent, logged to <raw> and <err>. A retry names the attempt it repeats in <earlier raw>,
# newest first; the review is taken from the first of those logs that holds one, so a retry that wrote nothing usable
# does not throw away the attempt's review. Sets so (the structured review), result_line (OpenCode's result event),
# pass_cost, pass_cost_estimate and pass_cost_reason; returns 2 after printing why when no log gave a review.
run_pass() { # <raw> <err> <opencode config> <opencode prompt> [<earlier attempt raw>...]
  local raw="$1" err="$2" cfg="$3" pf="$4" fallback r rs found_raw reported_cost cost_value cost_estimate cost_reason
  local -a cmd raws
  raws=("$raw"); shift 4; raws+=("$@")
  result_line=""; so=""; found_raw="$raw"
  if [ "$agent" = opencode ]; then
    # A 2.x review runs from the workspace (see opencode-review.sh), so its config grants read access to the
    # branch's worktree as an external directory; a 1.x review still runs inside the worktree and needs no grant.
    local -a cfg_args=(--read-only --line "$(opencode_line)")
    [ "$(opencode_line)" = 2 ] && cfg_args+=(--directory "$wt")
    python3 -I "$WS/scripts/opencode_run.py" config "${cfg_args[@]}" > "$cfg" || die "could not build the OpenCode review config"
    printf '%s\n\n# The diff\n%s\n' "$prompt" "$diff" > "$pf"
    cmd=("$WS/scripts/opencode-review.sh" --model "$model" --budget "$budget" --config "$cfg"
      --log "$raw" --name "ws:$SLUG:review:$name")
    [ -n "$variant" ] && cmd+=(--variant "$variant")
    cmd+=("$pf")
    ( cd "$wt" && timeout --kill-after=30s 30m "${cmd[@]}" ) < /dev/null > "$raw" 2>"$err" || true
  else
    cmd=(claude -p "$prompt" --restricted --permission-prompts none --json-schema "$(cat "$WS/schema/review.json")"
      --max-budget-usd "$budget" --output-format json --name "ws:$SLUG:review:$name")
    [ -n "$model" ] && cmd+=(--model "$model")
    ( cd "$wt" && printf '%s\n' "$diff" | timeout --kill-after=30s 30m "${cmd[@]}" ) > "$raw" 2>"$err" || true
    so=$(jq -c '.structured_output // empty' "$raw" 2>/dev/null)
    # A model at its usage limit: review once more on the light-track model rather than stop the review (or a chain).
    fallback="${WS_REVIEW_MODEL_LIGHT:-}"
    if [ -z "$so" ] && [ -n "$fallback" ] && [ "$fallback" != "$model" ] && jq -r '.result // empty' "$raw" 2>/dev/null | grep -qiE "reached your .*limit|usage limit"; then
      note "$model is at its usage limit; reviewing on $fallback"
      if [ -n "$model" ]; then cmd[${#cmd[@]}-1]="$fallback"; else cmd+=(--model "$fallback"); fi  # --model is added last
      ( cd "$wt" && printf '%s\n' "$diff" | timeout --kill-after=30s 30m "${cmd[@]}" ) > "$raw" 2>"$err" || true
      so=$(jq -c '.structured_output // empty' "$raw" 2>/dev/null)
    fi
  fi
  # The log this attempt just wrote first, then the attempt a retry repeats: the first one that holds a review wins.
  for r in "${raws[@]}"; do
    [ -f "$r" ] || continue
    if [ "$agent" = opencode ]; then
      rs=$(review_structured_output "$r")
      if [ -n "$rs" ]; then so="$rs"; result_line=$(review_last_result_line "$r"); found_raw="$r"; break; fi
      [ -n "$result_line" ] || { result_line=$(review_last_result_line "$r"); found_raw="$r"; }
    else
      rs=$(jq -c '.structured_output // empty' "$r" 2>/dev/null)
      if [ -n "$rs" ] && [ "$rs" != "null" ]; then so="$rs"; found_raw="$r"; break; fi
    fi
  done
  if [ -z "$so" ] || [ "$so" = "null" ]; then
    if [ "$agent" = opencode ]; then
      echo "review failed: $(printf '%s' "$result_line" | jq -r '.result // .subtype // "no output"' 2>/dev/null | head -c 300)"
    else
      echo "review failed: $(jq -r '.result // .subtype // "no output"' "$raw" 2>/dev/null | head -c 300)"
    fi
    tail -n 5 "$err"
    # The raw result may already carry the spend and a usage-limit reply, even with no review in it: hand the ledger
    # what the client actually said, so a reported cost is not replaced by the budget.
    record_review_spend "$(jq -c '{total_cost_usd: (.total_cost_usd // null), is_error: (.is_error // false), api_error_status: (.api_error_status // null)}' "$raw" 2>/dev/null || echo '{}')"
    return 2
  fi
  # The client's own reported cost is the displayed cost only when it is positive: a raw that stores total_cost_usd 0
  # (a subscription) carries no measured cost, so the line prices its token classes and marks the estimate ~, or prints
  # ? with the reason. The reported value is kept separately for the ledger below, which books what the client said.
  reported_cost=$(jq -s -r '[.[] | select((.total_cost_usd | type) == "number") | .total_cost_usd] | last // empty' \
    "$found_raw" 2>/dev/null || true)
  if [ -n "$reported_cost" ] && awk -v c="$reported_cost" 'BEGIN { exit !(c + 0 > 0) }'; then
    cost_value="$reported_cost"; cost_estimate=false; cost_reason=""
  else
    IFS='|' read -r cost_value cost_estimate cost_reason <<< "$(measure_run_cost "$found_raw")"
  fi
  pass_cost="${cost_value:-?}"
  pass_cost_estimate=false
  if [ "$cost_estimate" = true ] && [ -n "$cost_value" ]; then pass_cost_estimate=true; fi
  pass_cost_reason="$cost_reason"
  pass_cost_display=$(cost_display "$cost_value" "$cost_estimate" "$cost_reason")
  # The ledger is Claude spend only; record_review_spend returns at once for another agent. It receives the reported
  # value, including a stored 0, while the display above may show a token-priced estimate: an estimate never reaches
  # the cap's arithmetic, and a subscription's reported 0 is booked as 0 rather than the budget. No numeric report
  # leaves the ledger its budget/unknown-cost fallback.
  record_review_spend "$(jq -n --arg c "$reported_cost" '{total_cost_usd: ($c | tonumber?)}')"
}
# One pass in its own subshell: run it, write its record, then leave its cost and status in files keyed by the pass.
# The passes share no state beyond these files, so they can run at the same time without overwriting each other's
# `so`, `result_line` and `pass_cost`. Any raw after the seventh argument is an earlier attempt of the same pass, which
# a retry falls back on when its own run gave no review.
run_pass_job() { # <i> <status file> <cost file> <raw> <err> <opencode config> <opencode prompt> [<earlier raw>...]
  local i="$1" status="$2" costf="$3" pass_out
  pass_out="${out%.json}.pass$i.json"
  run_pass "$4" "$5" "$6" "$7" "${@:8}" || { echo "fail" > "$status"; return 2; }
  jq -n --arg sha "$tip" --arg when "$(now_local)" --argjson r "$so" '{reviewed_sha:$sha, when:$when} + $r' > "$pass_out" \
    || { echo "fail" > "$status"; return 2; }
  # The value stays first so watch.sh's spend reads it; the second line carries whether it was priced from tokens, and
  # the third the reason no source could price it, so a live surface can print both.
  printf '%s\n%s\n%s\n' "$pass_cost" "$pass_cost_estimate" "$pass_cost_reason" > "$costf"
  echo "ok" > "$status"
}
if [ "$passes" -eq 1 ]; then
  run_pass "$out.raw" "$errf" "$oc_config" "$oc_prompt" || exit 2
  cost="$pass_cost"; cost_text="$pass_cost_display"
else
  [ "$agent" = claude ] && note "$passes passes on claude: this review costs $passes Claude reviews"
  pass_pids=()
  for i in $(seq 1 "$passes"); do
    pass_out="${out%.json}.pass$i.json"
    status="${out%.json}.pass$i.status"; costf="${out%.json}.pass$i.cost"
    : > "$status"; : > "$costf"
    ( run_pass_job "$i" "$status" "$costf" "$pass_out.raw" "${errf%.err}.pass$i.err" \
        "${oc_config%.json}.pass$i.json" "${oc_prompt%.txt}.pass$i.txt" ) >> "${errf%.err}.pass$i.err" 2>&1 &
    pass_pids+=($!)
  done
  for pid in "${pass_pids[@]}"; do wait "$pid" || true; done
  # A pass that dies on a transient OpenCode server error is retried once, after the other passes finish, so one bad
  # pass no longer fails a whole review. A usage-limit pass fails again at once and the chain's limit path takes over.
  # The retry writes its own raw and err files: a retried attempt's log may still be open and must not be truncated
  # under it, and a log holding two sessions' events cannot be read cleanly either way.
  if [ "${WS_REVIEW_PASS_RETRY:-1}" -gt 0 ]; then
    for i in $(seq 1 "$passes"); do
      status="${out%.json}.pass$i.status"
      [ "$(cat "$status" 2>/dev/null)" != "ok" ] || continue
      attempt_raw="${out%.json}.pass$i.json.raw"
      retry_raw="${out%.json}.pass$i.retry1.json.raw"
      retry_err="${errf%.err}.pass$i.retry1.err"
      note "pass $i failed; retrying it once (raw: ${retry_raw#"$RUNS/"}; err: ${retry_err#"$RUNS/"})"
      sleep "${WS_REVIEW_PASS_RETRY_DELAY:-5}"
      : > "$status"
      run_pass_job "$i" "$status" "${out%.json}.pass$i.cost" "$retry_raw" "$retry_err" \
        "${oc_config%.json}.pass$i.json" "${oc_prompt%.txt}.pass$i.txt" "$attempt_raw" >> "$retry_err" 2>&1 || true
    done
  fi
  failed=0
  for i in $(seq 1 "$passes"); do
    if [ "$(cat "${out%.json}.pass$i.status" 2>/dev/null)" != "ok" ]; then
      echo "pass $i of $passes failed; no union written"
      grep -h -m1 '^review failed:' "${errf%.err}.pass$i.err" "${errf%.err}.pass$i".retry*.err 2>/dev/null | head -1 || true
      failed=1
    fi
  done
  [ "$failed" = 0 ] || exit 2
  union_args=()
  for i in $(seq 1 "$passes"); do
    pass_out="${out%.json}.pass$i.json"
    pass_cost=$(cat "${out%.json}.pass$i.cost")
    union_args+=("$pass_out" "$pass_cost")
    note "pass $i of $passes: $(jq -r '.verdict' "$pass_out"), $(jq '.blocking | length' "$pass_out") blocking"
  done
  so=$(python3 -I "$WS/scripts/review_match.py" union "${union_args[@]}") || die "could not union the $passes review passes"
  cost=$(jq -r '.total_cost_usd // empty' <<< "$so")
  if [ -n "$cost" ]; then cost_text=$(cost_display "$cost" "$(jq -r '.cost_estimated // false' <<< "$so")" "")
  else cost="?"; cost_text="? (unmeasured: $(jq -r '.cost_unmeasured // 1' <<< "$so") pass(es) have no cost)"; fi
fi
[ ! -f "$out" ] || keep_review_round "$out" "$mdf"
jq -n --arg sha "$tip" --arg when "$(now_local)" --argjson passes "$passes" --argjson r "$so" \
  '$r + {reviewed_sha:$sha, when:$when, passes:$passes}' > "$out"
verdict=$(jq -r '.verdict' "$out")
{
  echo "# Review of $br at $(short "$tip") ($(now_local))"; echo; echo "**Verdict: $verdict.** $(jq -r '.summary' "$out")"; echo
  echo "## Blocking"; jq -r '.blocking[] | "- \(.file):\(.line) (rule \(.rule)): \(.why)"' "$out"; [ "$(jq '.blocking|length' "$out")" -eq 0 ] && echo "- none"
  echo; echo "## Suggestions (carry forward, do not block)"; jq -r '.suggestions[] | "- \(.file):\(.line): \(.why)"' "$out"; [ "$(jq '.suggestions|length' "$out")" -eq 0 ] && echo "- none"
  echo; echo "## Precheck"; grep -E '^(FLAG|note)' "$pre_file" | sed 's/^/- /'; grep -qE '^(FLAG|note)' "$pre_file" || echo "- all ok"
  # Every evidence-claim FLAG repeats here whatever the reviewer's summary says, so a flag cannot be dropped
  # silently: a reviewer may disagree with one in writing, never leave it out.
  echo; echo "## Evidence claims"; if grep -qE '^FLAG' "$ec_file" 2>/dev/null; then grep -E '^FLAG' "$ec_file" | sed 's/^/- /'; else printf -- '- %s\n' "$(head -1 "$ec_file" 2>/dev/null)"; fi
  echo; echo "cost=$cost_text  reviewed_sha=$tip"
} > "$mdf"
cat "$mdf"
# The deciding review's verdict, count and findings, taken while this file is still this SHA's review: a chain's
# fix round reviews the next SHA into the same path, so the shadow must not read it again when it finishes.
claude_findings=$(jq -c '[.blocking[]? | {file, line, why}]' "$out" 2>/dev/null || true)
claude_blocking_n=$(jq -r '(.blocking // []) | length' "$out" 2>/dev/null || true)
# A shadow review: the same SHA and merge base reviewed on another agent, beside the deciding review. It runs
# detached so it outlives this review and a chain's later merge, checks the SHA out in its own scratch worktree
# (never the builder's, which a merge may remove), writes runs/<slug>/shadow/<name>-<sha>.{json,md} and appends
# the pair to runs/<slug>/review-shadow.tsv. It never changes this review's verdict or exit status.
if [ -n "${WS_REVIEW_SHADOW:-}" ] && [ "$agent" != "$WS_REVIEW_SHADOW" ] && [ -z "$out_base" ]; then
  if [ ! -x "$WS/scripts/review-shadow.sh" ]; then
    note "shadow review skipped: scripts/review-shadow.sh is not executable"
  elif [ "${WS_REVIEW_SHADOW_MODEL#*/}" = "$WS_REVIEW_SHADOW_MODEL" ]; then
    note "shadow review skipped: WS_REVIEW_SHADOW_MODEL '$WS_REVIEW_SHADOW_MODEL' is not a provider/model ID"
  elif ! allowance_check "$WS_REVIEW_SHADOW_MODEL"; then
    note "shadow review skipped: $ALLOWANCE_REASON"
    printf '%s  %s %s: %s\n' "$(now_local)" "$name" "$(short "$tip")" "$ALLOWANCE_REASON" >> "$RUNS/shadow-skipped.log"
  else
    shadow_dir="$RUNS/shadow"; mkdir -p "$shadow_dir"
    shadow_log="$shadow_dir/$name-$tip.log"
    snap=(--claude-verdict "$verdict")
    [ -n "$claude_blocking_n" ] && snap+=(--claude-blocking "$claude_blocking_n")
    [ -n "$claude_findings" ] && snap+=(--claude-json "$claude_findings")
    cap=()
    if [ -n "${WS_REVIEW_MEM:-}" ]; then
      if systemd-run --user --scope --quiet true >/dev/null 2>&1; then
        cap=(systemd-run --user --scope --quiet -p "MemoryMax=$WS_REVIEW_MEM" -p MemorySwapMax=0 \
          --unit "ws-$SLUG-shadow-$name-$(date -u +%Y%m%dT%H%M%SZ)" --description "ws shadow review $SLUG/$name")
      else
        note "shadow review runs with no memory cap: systemd-run --user --scope is unavailable"
      fi
    fi
    ( cd "$WS" && exec ${cap[@]+"${cap[@]}"} setsid "$WS/scripts/review-shadow.sh" --project "$SLUG" --run \
        --name "$name" --sha "$tip" --base "$base" --claude-review "$out" "${snap[@]}" \
        --model "$WS_REVIEW_SHADOW_MODEL" --budget "$WS_REVIEW_SHADOW_BUDGET" ) \
      < /dev/null > "$shadow_log" 2>&1 &
    note "shadow review started on $WS_REVIEW_SHADOW (log: ${shadow_log#"$WS/"})"
  fi
fi
[ "$verdict" = "merge" ]
