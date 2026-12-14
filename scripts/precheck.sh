#!/usr/bin/env bash
# The checklist rules a script can check, run on a branch before the AI review. review.sh puts the output in
# the reviewer's prompt, so the reviewer spends its budget on judgment, not on re-deriving these.
# Usage: precheck.sh [--project slug] [--worktree dir] [--base sha] <name>
# prints FLAG/ok lines; exits 1 when anything is flagged. --worktree and --base let a caller check another
# checkout of the same name (review-compare used a scratch worktree at the reviewed SHA).
set -uo pipefail
. "$(dirname "$0")/lib.sh"
slug="" wt_override="" base_override=""
while [ $# -gt 0 ]; do case "$1" in
  --project) slug="$2"; shift 2 ;; --worktree) wt_override="$2"; shift 2 ;; --base) base_override="$2"; shift 2 ;;
  *) break ;; esac; done
name="${1:?usage: precheck.sh [--project slug] [--worktree dir] [--base sha] <name>}"
load_project "$slug"; wt="${wt_override:-$(worktree_dir "$name")}"; br="$(branch_of "$name")"
# A misspelled name, or a --worktree that is not a checkout, has no tip to check; without this the diffs below are
# empty and every rule reports ok for a branch that does not exist.
[ -d "$wt" ] || die "no worktree for $wt"
tip=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null) || tip=""
[ -n "$tip" ] || die "no tip commit for $name in $wt"
base="${base_override:-$(git -C "$PROJECT_PATH" merge-base "$PROJECT_BRANCH" "$br" 2>/dev/null)}"
[ -n "$base" ] || die "no merge base for $br against $PROJECT_BRANCH"
flags=0; flag() { echo "FLAG  rule $1: $2"; flags=$((flags+1)); }; ok() { echo "ok    rule $1: $2"; }
# Added lines as "file<TAB>line", without the files that are intended credits.
mapfile -t exempt < <(attribution_exempt)
difftext=$(git -C "$PROJECT_PATH" diff -U0 "$base" "$tip" -- . "${exempt[@]}")
added=$(printf '%s\n' "$difftext" | awk '/^\+\+\+ /{f=substr($0,7); next} /^\+/{print f"\t"substr($0,2)}')
changed=$(git -C "$PROJECT_PATH" diff --name-status "$base" "$tip")

# Rule 4: paths named in added prose (markdown, comments) exist at the tip.
# A path may be relative to the repo root or to the file that names it (a REPORT.md linking renders/x.png).
# Prose only: a committed data file (a JSON export, a mesh) has thousands of lines and no paths to check; feeding
# them through this per-line loop made one 24 MB export take minutes.
prose=$(printf '%s\n' "$added" | awk -F'\t' '$1 ~ /\.(md|markdown|rst|txt|py|sh|bash|ts|tsx|js|jsx|ya?ml|toml|cfg|ini)$/')
# Backticked spans without the backticks, in pure bash: the prose loop sees every added line, so spawning grep/tr/sed
# per line was seconds on a branch with many of them.
spans_of() { # <text>; sets spans
  local rest="$1"
  spans=()
  while [[ "$rest" =~ \`([^\`]*)\` ]]; do
    spans+=("${BASH_REMATCH[1]}")
    rest="${rest#*"${BASH_REMATCH[0]}"}"
  done
}
missing=$(printf '%s\n' "$prose" | while IFS=$'\t' read -r file line; do
  case "$line" in *'`'*) ;; *) continue ;; esac
  case "$file" in */*) dir=${file%/*} ;; *) dir=. ;; esac
  spans_of "$line"
  for span in "${spans[@]}"; do
    [[ "$span" =~ ^[A-Za-z0-9_./-]+/[A-Za-z0-9_.-]+\.[A-Za-z0-9]{1,5}(:[0-9]+(-[0-9]+)?)?$ ]] || continue
    p="$span"
    [[ "$p" =~ ^(.*):[0-9]+(-[0-9]+)?$ ]] && p="${BASH_REMATCH[1]}"
    printf '%s\t%s\n' "$dir" "$p"
  done
done | sort -u | while IFS=$'\t' read -r dir p; do
  case "$p" in
    /*|*://*|*'*'*) continue ;;
    node_modules/*|*/node_modules/*|.ws-evidence/*|*/.ws-evidence/*|vendor/*|*/vendor/*|third_party/*|*/third_party/*|third-party/*|*/third-party/*|.venv/*|*/.venv/*) continue ;;
  esac
  for c in "$p" "$dir/$p"; do git -C "$wt" cat-file -e "$tip:$c" 2>/dev/null || [ -e "$wt/$c" ] && continue 2; done; echo "$p"; done | head -10 | paste -sd' ')
[ -n "$missing" ] && flag 4 "paths named in added lines that are not in the branch: $missing"

# Rule 4, evidence paths: prose often names a saved log or source body under .ws-evidence/, which is untracked and
# so skipped by the branch path check above. A report that names a log it did not save is still a broken reference,
# and the film-school fix rounds and the ww1 round each had a named evidence file or source body that was not there.
# Check those paths in the worktree. A scratch file is working state, not evidence, so it stays out of the check.
missing_evidence=$(printf '%s\n' "$prose" | while IFS=$'\t' read -r file line; do
  case "$line" in *'`'*) ;; *) continue ;; esac
  case "$file" in */*) dir=${file%/*} ;; *) dir=. ;; esac
  spans_of "$line"
  for span in "${spans[@]}"; do
    p="${span%%:*}"
    case "$p" in
      .ws-evidence/scratch/*|*/.ws-evidence/scratch/*) continue ;;
      .ws-evidence/*|*/.ws-evidence/*) ;;
      *) continue ;;
    esac
    case "$p" in *'*'*|*://*) continue ;; esac
    for c in "$p" "$dir/$p"; do [ -e "$wt/$c" ] && continue 2; done
    echo "$p"
  done
done | sort -u | head -10 | paste -sd' ')
[ -n "$missing_evidence" ] && flag 4 "evidence paths named in added lines that are not in the worktree: $missing_evidence"

# Rule 4, citations: a backticked `path:NNN` or `path:NNN-MMM` names a line that exists at the tip, and an
# identifier backticked on the same added line occurs within 3 lines of that cite. The path check above only sees a
# backticked path containing a slash; a cite whose path cannot be resolved, including a bare `README.md:999`, is
# flagged here as not in the branch. A dependency, evidence or vendored tree is not the product. Files are read once
# and cached: a big cited file would otherwise be re-read for every cite and identifier on the line.
declare -A cited_text=() cited_count=()
cited_load() { # <repo-relative path> at the tip
  local p="$1"
  [ -n "${cited_count[$p]+x}" ] && return 0
  if git -C "$wt" cat-file -e "$tip:$p" 2>/dev/null; then
    cited_text[$p]=$(git -C "$wt" show "$tip:$p" 2>/dev/null || true)
    # Count the raw output: the command substitution above strips trailing newlines, so a file ending in a blank
    # line would lose that line from the count and its true last line would be flagged past the end.
    cited_count[$p]=$(git -C "$wt" show "$tip:$p" 2>/dev/null | awk 'END{print NR}')
  elif [ -f "$wt/$p" ]; then
    cited_text[$p]=$(<"$wt/$p")
    cited_count[$p]=$(awk 'END{print NR}' "$wt/$p")
  else
    return 1
  fi
}
cited_resolve() { # <citing dir> <path>; 0 resolved, 1 unresolved, 2 deliberately skipped
  local dir="$1" p="$2" c skipped=0
  case "$p" in /*|*://*|*'*'*) return 2 ;; esac
  for c in "$p" "$dir/$p"; do
    case "$c" in
      node_modules/*|*/node_modules/*|.ws-evidence/*|*/.ws-evidence/*|vendor/*|*/vendor/*|third_party/*|*/third_party/*|third-party/*|*/third-party/*|.venv/*|*/.venv/*) skipped=1; continue ;;
    esac
    if git -C "$wt" cat-file -e "$tip:$c" 2>/dev/null || [ -f "$wt/$c" ]; then printf '%s\n' "$c"; return 0; fi
  done
  [ "$skipped" = 1 ] && return 2
  return 1
}
skip_id=" bash sh node npm npx python3 python jq git sed awk grep ls cat stat sha256sum file head tail sort uniq diff cut tr find cp mkdir touch make cargo go pytest jest curl wget ws-run "
declare -A cite_sev=() cite_msg=()
cite_order=()
cite_add() { # <severity> <citing file> <message>
  local sev="$1" file="$2" msg="$3"
  if [ -z "${cite_sev[$file]+x}" ]; then
    cite_sev[$file]=$sev
    cite_order+=("$file")
  elif [ "$sev" -gt "${cite_sev[$file]}" ]; then
    cite_sev[$file]=$sev
  fi
  if [ -n "${cite_msg[$file]:-}" ]; then cite_msg[$file]+="; $msg"; else cite_msg[$file]="$msg"; fi
}
while IFS=$'\t' read -r cfile cline ctext; do
  [ -n "$cfile" ] || continue
  case "$ctext" in *'`'*) ;; *) continue ;; esac
  case "$cfile" in */*) cdir=${cfile%/*} ;; *) cdir=. ;; esac
  spans_of "$ctext"
  [ ${#spans[@]} -gt 0 ] || continue
  cites=()
  for span in "${spans[@]}"; do
    [[ "$span" =~ ^.+:[0-9]+(-[0-9]+)?$ ]] && cites+=("$span")
  done
  [ ${#cites[@]} -gt 0 ] || continue
  for cite in "${cites[@]}"; do
    cpath=${cite%:*}; crange=${cite##*:}
    lo=${crange%%-*}; hi=${crange##*-}
    resolved=$(cited_resolve "$cdir" "$cpath"); crc=$?
    if [ "$crc" -eq 2 ]; then continue; fi # a URL, glob or dependency/evidence path is not the product
    if [ "$crc" -ne 0 ]; then
      cite_add 0 "$cfile" "$cfile:$cline cites $cite, which is not in the branch"
      continue
    fi
    cited_load "$resolved" || continue
    count=${cited_count[$resolved]}
    if [ "$hi" -gt "$count" ]; then
      cite_add "$((hi-count))" "$cfile" "$cfile:$cline cites $cite, which has $count lines"
      continue
    fi
    near_lo=$((lo-3)); [ "$near_lo" -lt 1 ] && near_lo=1; near_hi=$((hi+3))
    near=$(printf '%s\n' "${cited_text[$resolved]}" | sed -n "${near_lo},${near_hi}p")
    for span in "${spans[@]}"; do
      [[ "$span" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
      [ ${#span} -ge 4 ] || continue
      case "$skip_id" in *" $span "*) continue ;; esac
      printf '%s\n' "${cited_text[$resolved]}" | grep -qw -- "$span" || continue
      printf '%s\n' "$near" | grep -qw -- "$span" && continue
      cite_add 0 "$cfile" "$cfile:$cline cites $cite for $span, which is not within 3 lines of it"
      break
    done
  done
done < <(printf '%s\n' "$difftext" | awk '
  /^\+\+\+ /{ f=substr($0,7); next }
  /^@@ /{ if (match($0, /\+[0-9]+/)) n=substr($0,RSTART+1,RLENGTH-1)+0; next }
  /^\+/ && !/^\+\+\+/ { print f"\t"n"\t"substr($0,2); n++; next }
  /^ /{ n++ }
' | awk -F'\t' '$1 ~ /\.(md|markdown|rst|txt|py|sh|bash|ts|tsx|js|jsx|ya?ml|toml|cfg|ini)$/')
# One FLAG per citing file, its cites joined on the line. The file's severity is its largest past-end overage, so
# the worst files come first; a stale or unresolved cite has no overage and follows the past-end ones.
cite_notes=$(
  for cfile in "${cite_order[@]}"; do
    printf '%s\t%s\n' "${cite_sev[$cfile]}" "${cite_msg[$cfile]}"
  done | sort -t$'\t' -k1,1nr -s | cut -f2- | head -5
)
cite_notes=$(printf '%s\n' "$cite_notes" | sed '/^$/d')
if [ -n "$cite_notes" ]; then
  while IFS= read -r note; do flag 4 "$note"; done <<< "$cite_notes"
fi
[ -z "$missing" ] && [ -z "$cite_notes" ] && ok 4 "every non-skipped backticked path and cited line in added lines exists"

# Rule 6: a deleted or renamed file is no longer referenced.
dangling=$(printf '%s\n' "$changed" | awk '$1=="D"{print $2} $1 ~ /^R/{print $2}' | while read -r p; do
  stem="$(basename "${p%.*}")"; [ ${#stem} -lt 4 ] && continue
  hits=$(git -C "$wt" grep -lw -- "$stem" "$tip" -- . ':!*.lock' ':!package-lock.json' 2>/dev/null | head -3 | sed "s|^$tip:||" | paste -sd,)
  [ -n "$hits" ] && echo "$p ($hits)"; done | head -5 | paste -sd';')
[ -n "$dangling" ] && flag 6 "deleted or renamed, still named in: $dangling" || ok 6 "no references to deleted or renamed files"

# Rule 11: changed SVGs are well-formed XML. A file that does not open as a document (`<svg` or `<?xml`) is a
# fragment kept as a golden (a path-only test fixture) and is not parsed.
bad_svg=$(printf '%s\n' "$changed" | awk '$1!="D" && $NF ~ /\.svg$/{print $NF}' | while read -r p; do
  head -c 300 "$wt/$p" 2>/dev/null | grep -qE '^[[:space:]]*<(svg|\?xml)' || continue
  python3 -c 'import sys,xml.dom.minidom as m; m.parse(sys.argv[1])' "$wt/$p" 2>/dev/null || echo "$p"; done | head -5 | paste -sd' ')
[ -n "$bad_svg" ] && flag 11 "SVGs that do not parse: $bad_svg" || ok 11 "changed SVGs parse"

# Rule 14: nothing staged that belongs in .ws-evidence or nowhere (logs, databases, scratch, evidence, large binaries).
junk=$(printf '%s\n' "$changed" | awk '$1!="D"{print $NF}' | grep -E '\.(log|db|sqlite3?|tmp|swp|orig|rej)$|(^|/)\.ws-evidence/|(^|/)node_modules/|(^|/)__pycache__/|\.DS_Store$' | head -5 | paste -sd' ')
big=$(printf '%s\n' "$changed" | awk '$1!="D"{print $NF}' | while read -r p; do [ -f "$wt/$p" ] && [ "$(stat -c %s "$wt/$p")" -gt 1048576 ] && echo "$p"; done | head -5 | paste -sd' ')
[ -n "$junk" ] && flag 14 "files that look like logs, databases or scratch: $junk" || ok 14 "no logs, databases or scratch files in the branch"
[ -n "$big" ] && flag 14 "files over 1 MB: $big"

# Rule 17: no date later than today's local date in added lines (the UTC date after 18:00 local).
today=$(TZ="${WS_TZ:-}" date +%Y-%m-%d)
future=$(printf '%s\n' "$added" | grep -oE '\b20[0-9]{2}-[01][0-9]-[0-3][0-9]\b' | sort -u | awk -v t="$today" '$0>t' | head -5 | paste -sd' ')
[ -n "$future" ] && flag 17 "dates after today ($today) in added lines: $future" || ok 17 "no future dates in added lines"

# Rule 18: secrets, home paths, the username.
secrets=$(printf '%s\n' "$added" | grep -nE 'AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY|sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|xox[baprs]-[A-Za-z0-9-]{10,}|(api[_-]?key|secret|password|token)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"'][A-Za-z0-9/+_-]{16,}' | cut -c1-120 | head -3)
# The same check as the merge's, so review and merge agree on what is a leak.
homes=$(home_path_leaks "$PROJECT_PATH" "$base" "$tip" | cut -c1-120 | head -3)
[ -n "$secrets" ] && flag 18 "possible secrets in added lines: $(echo "$secrets" | paste -sd'|')" || ok 18 "no secret patterns in added lines"
[ -n "$homes" ] && flag 18 "home paths or the username in added lines: $(echo "$homes" | paste -sd'|')"

# Rule 18, security: a branch that changes the dispatch deny list still denies the code-execution spellings the
# fix rounds found missing. DENY is a literal array; only the interpreter denies are generated from
# interp_combos. The corpus is fixed: each entry is a spelling a broad grant would otherwise run, and each was a
# blocking finding until the deny list named it. Only checked when the branch touches the list.
if printf '%s\n' "$changed" | grep -qE 'scripts/dispatch\.sh$'; then
  # A block ends at a line that is only `)` or ends in `")`, so a comment line ending in `)` cannot truncate it.
  deny_src=$(awk '/^DENY=\(/{f=1} f{print} f&&(/^\)[[:space:]]*$/||/"\)[[:space:]]*$/){exit}' "$wt/scripts/dispatch.sh" 2>/dev/null || true)
  combo_src=$(awk '/^declare -A interp_combos=\(/{f=1} f{print} f&&(/^\)[[:space:]]*$/||/"\)[[:space:]]*$/){exit}' "$wt/scripts/dispatch.sh" 2>/dev/null || true)
  deny_gaps=""
  for pat in 'Bash(bash -*c *)' 'Bash(*/bash -*c *)' 'Bash(eval*)' \
             'Bash(sort *--o*)' 'Bash(sort *--com*)' 'Bash(sort *--co*)'; do
    grep -qF -- "$pat" <<< "$deny_src" || deny_gaps+=" $pat"
  done
  for combo in Buc IEc anle lape; do
    grep -qw -- "$combo" <<< "$combo_src" || deny_gaps+=" interp_combos:$combo"
  done
  [ -n "$deny_gaps" ] && flag 18 "security: scripts/dispatch.sh no longer denies:${deny_gaps}" || ok 18 "the dispatch deny list keeps the code-execution spellings"
fi

# Rule 19: attribution (the merge refuses it; say so before the review, not after).
if [ -n "${WS_ATTRIBUTION_RE:-}" ]; then
  attrib=$(printf '%s\n' "$added" | grep -iE "$WS_ATTRIBUTION_RE" | cut -c1-120 | head -3)
  [ -n "$attrib" ] && flag 19 "attribution in added lines (the merge will refuse): $(echo "$attrib" | paste -sd'|')" || ok 19 "no attribution in added lines"
fi

# Rules 2 and 15, from the evidence runner's record (.ws-evidence/runs.tsv).
tsv="$wt/.ws-evidence/runs.tsv"
if [ -f "$tsv" ]; then
  runs=$(($(wc -l < "$tsv") - 1)); fails=$(awk -F'\t' 'NR>1 && $3!=0' "$tsv" | wc -l)
  # A command whose last run failed is fine when a later passing run named the same test files (or their
  # directory): builders save a failing run first, then pass a combined command.
  last_bad=$(awk -F'\t' '
    NR>1 { n++; cmd[n]=$5; rc[n]=$3 }
    END {
      for (i=1;i<=n;i++) { if (rc[i]==0) continue; later=0
        for (j=i+1;j<=n;j++) if (cmd[j]==cmd[i]) { later=1; break }
        if (later) continue
        k=split(cmd[i], w, " "); covered=1; files=0
        for (x=1;x<=k;x++) { if (w[x] !~ /(\.(ts|js|py|tsx)$|^test\/|^tests\/)/) continue; files++; ok=0
          for (j=i+1;j<=n;j++) if (rc[j]==0) { m=split(cmd[j], v, " "); for (y=1;y<=m;y++) if (index(w[x], v[y])==1 && v[y] ~ /^(test|tests|src|spike)/) { ok=1; break } if (ok) break }
          if (!ok) covered=0 }
        if (!files || !covered) print cmd[i] } }' "$tsv" | head -3 | paste -sd';')
  ok 15 "$runs runs recorded by ws-run with exit codes ($fails non-zero)"
  [ -n "$last_bad" ] && flag 15 "commands whose last recorded run failed: $last_bad"
  new_tests=$(printf '%s\n' "$changed" | awk '$1=="A"{print $NF}' | grep -E '(^|/)(test|tests|__tests__)/|\.(test|spec)\.[a-z]+$|(^|/)test_[^/]+\.py$' || true)
  if [ -n "$new_tests" ]; then
    [ "$fails" -gt 0 ] && ok 2 "new test files, and a failing run is on record before a passing one" || flag 2 "new test files ($(echo "$new_tests" | head -3 | paste -sd' ')) but no failing run on record in runs.tsv"
  fi
else
  echo "note  rules 2, 15: no .ws-evidence/runs.tsv (the builder did not use ws-run); the reviewer checks the logs by hand"
fi

# Rule 15, automation: scripts the branch adds that look like checks but that the test command never runs.
checks=$(printf '%s\n' "$changed" | awk '$1=="A"{print $NF}' | grep -iE '(^|/)scripts/.*(check|e2e|verify|assert|validate)[^/]*\.(js|ts|py|sh)$' | head -5)
if [ -n "$checks" ]; then
  unrun=$(echo "$checks" | while read -r p; do s="$(basename "${p%.*}")"; git -C "$wt" grep -qF -- "$s" "$tip" -- 'test/*' 'tests/*' '*/tests/*' '*.test.*' 'package.json' 'scripts/run-all-tests.sh' 'jest.config.*' 2>/dev/null || echo "$p"; done | paste -sd' ')
  [ -n "$unrun" ] && flag 15 "check scripts no test or test command runs, so nothing re-runs them: $unrun"
fi
echo "precheck: $flags flagged (branch $br at $(short "$tip"))"
[ "$flags" -eq 0 ]
