#!/usr/bin/env bash
# Claude Code status line: each running builder with its elapsed time, tool calls so far,
# seconds since its last output, and its budget; then any preview servers. Cheap: no git calls.
# Wired in .claude/settings.json as statusLine; Claude Code pipes session JSON on stdin (ignored).
cat > /dev/null
WS="$(cd "$(dirname "$0")/.." && pwd)"
. "$WS/scripts/lib.sh"
# A session opened with `ws <slug>` is pinned (WS_PROJECT); the tutor tab sets WS_STATUS_ALL=1 to see every project.
slug="${WS_PROJECT:-$(cat "$WS/state/current" 2>/dev/null)}"; [ -n "$slug" ] || { echo "ws: no project"; exit 0; }
RUNS="$WS/runs/$slug"; now=$(date +%s); out=()
for pidf in "$RUNS"/*.pid; do
  [ -f "$pidf" ] || continue
  n=$(basename "$pidf" .pid); case "$n" in serve-*|chain|*.review|*.merge) continue ;; esac
  pid_file_alive "$pidf" || continue
  el=$(( now - $(stat -c %Y "$pidf") ))
  last=$(stat -c %Y "$RUNS/$n.jsonl" 2>/dev/null || echo "$now"); idle=$(( now - last ))
  calls=$(grep -oE '"type": *"tool_use"' "$RUNS/$n.jsonl" 2>/dev/null | wc -l)
  budget=$(sed -n 's/^budget=//p' "$RUNS/$n.task.txt" 2>/dev/null)
  out+=("▶ $n $((el/60))m$(printf '%02d' $((el%60)))s · $calls calls · quiet ${idle}s${budget:+ · \$$budget cap}")
done
# Merges and reviews run without pid files; find them by command line (ps etimes = seconds since start).
while read -r _ et args; do
  set -- $args; kind=$(basename "$2" .sh)
  case "$kind" in merge|review) ;; *) continue ;; esac
  n="${*: -1}"; [ "$kind" = merge ] && n="${*: -2:1}"
  out+=("⧗ $kind $n $((et/60))m$(printf '%02d' $((et%60)))s")
done < <(ps -eo pid=,etimes=,args= | grep -E "bash [^ ]*/scripts/(merge|review)\.sh " | grep -v grep)
for sf in "$RUNS"/serve-*.pid; do
  [ -f "$sf" ] || continue
  pid_file_alive "$sf" || continue
  w=$(basename "$sf" .pid); out+=("◉ ${w#serve-} :$(cut -d' ' -f2 "$sf")")
done
# The clock, then the last chain event with its time, so a reader can place what happened when.
logs=("$RUNS/chain.log"); [ -n "${WS_STATUS_ALL:-}" ] && logs=("$WS"/runs/*/chain.log)
last=""; lt=0
for lf in "${logs[@]}"; do
  [ -f "$lf" ] || continue; m=$(stat -c %Y "$lf"); [ "$m" -gt "$lt" ] || continue
  l=$(grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2} ' "$lf" | tail -1); [ -n "$l" ] || continue
  lt=$m; p=""; [ -n "${WS_STATUS_ALL:-}" ] && p="$(basename "$(dirname "$lf")") "
  last="$p$(cut -c12-16 <<< "$l") $(cut -d' ' -f4- <<< "$l" | sed 's/^ *//' | cut -c1-60)"
done
head="$(date +%H:%M) · ws $slug${last:+ · last: $last}"
if [ ${#out[@]} -eq 0 ]; then echo "$head · idle"; else
  printf '%s · %s' "$head" "${out[0]}"; for o in "${out[@]:1}"; do printf '  |  %s' "$o"; done; echo; fi
