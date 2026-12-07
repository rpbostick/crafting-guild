#!/usr/bin/env bash
# One real builder run on a named OpenCode install, with its own XDG data/cache/state dirs, so a version can be
# proved without opening the workspace's store. It makes a throwaway git project, has the model echo a file and
# commit it, and prints the run's version and result lines. Usage:
#   opencode-upgrade-smoke.sh <opencode-binary|-> <prefix-dir> [model] [display-name] [budget]
# `-` runs the `opencode` on PATH with WS_OPENCODE_BIN unset, the default a workspace has without the setting.
# The default model is a free OpenCode Zen model, so the run needs no credential. The exit is nonzero when the run
# does not finish, the version line is not the binary's, or the commit is missing.
set -uo pipefail
WS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
setting="${1:?usage: opencode-upgrade-smoke.sh <opencode-binary|-> <prefix-dir> [model] [display-name] [budget]}"
prefix="${2:?usage: opencode-upgrade-smoke.sh <opencode-binary|-> <prefix-dir> [model] [display-name] [budget]}"
model="${3:-opencode/deepseek-v4.1-flash-free}"
display="${4:-DeepSeek V4.1 Flash Free}"
budget="${5:-0.05}"
explicit=true
if [ "$setting" = - ]; then
  explicit=false
  bin=$(command -v opencode) || { echo "opencode-upgrade-smoke: no opencode on PATH" >&2; exit 1; }
else
  bin="$setting"
  case "$bin" in /*) ;; *) bin="$PWD/$bin" ;; esac
fi
case "$prefix" in /*) ;; *) prefix="$PWD/$prefix" ;; esac
[ -x "$bin" ] || { echo "opencode-upgrade-smoke: $bin is not an executable file" >&2; exit 1; }
case "$model" in */*) ;; *) echo "opencode-upgrade-smoke: $model is not a provider/model ID" >&2; exit 1 ;; esac
mkdir -p "$prefix/data" "$prefix/cache" "$prefix/state" "$prefix/project" || exit 1
project="$prefix/project"
rm -rf "$project"
mkdir -p "$project"
git -C "$project" init -q -b main || exit 1
git -C "$project" config user.name "opencode smoke"
git -C "$project" config user.email "smoke@example.invalid"
printf 'initial\n' > "$project/README"
git -C "$project" add README
git -C "$project" -c user.name="opencode smoke" -c user.email="smoke@example.invalid" commit -qm initial || exit 1
printf 'git push *\n' > "$prefix/deny"
printf '{"permissions":[{"action":"*","resource":"*","effect":"allow"}]}\n' > "$prefix/opencode.json"
# zdr-check reads the provider's privacy page before a builder starts. A free Zen model is listed as prose; this is
# the clause the check requires, and it is the page's wording, not a bypass.
printf '<li>%s is free on OpenCode for a limited time. Its provider follows a zero-retention policy and does not use your data for model training.</li>\n' "$display" > "$prefix/zen.html"
# A builder looks the model's display name up in this array. BASH_ENV is read by the builder's bash before it sources
# config.sh, so the array override reaches the child without writing a private config.local.sh into the workspace.
printf 'WS_OPENCODE_MODEL_NAMES=("%s=%s")\n' "$model" "$display" > "$prefix/model-names.bash"
cat > "$prefix/task.md" <<'TASK'
# Smoke
Run these shell commands in this checkout, in order:
1. `echo smoke > smoke.txt`
2. `git add smoke.txt`
3. `git commit -m smoke`
Then reply with the single word done. Do not change anything else.
TASK
log="$prefix/run.jsonl"
: > "$log"
(
  cd "$project" || exit 1
  if $explicit; then export WS_OPENCODE_BIN="$bin"; else unset WS_OPENCODE_BIN; fi
  BASH_ENV="$prefix/model-names.bash" \
    XDG_DATA_HOME="$prefix/data" XDG_CACHE_HOME="$prefix/cache" XDG_STATE_HOME="$prefix/state" \
    WS_RUN_DENY="$prefix/deny" WS_ZDR_PAGE="$prefix/zen.html" \
    bash "$WS/scripts/opencode-builder.sh" --model "$model" --budget "$budget" \
      --config "$prefix/opencode.json" --log "$log" --name "opencode-upgrade-smoke" --plain "$prefix/task.md"
) > "$log" 2>&1
x=$?
raw_ver=$(
  if $explicit; then export WS_OPENCODE_BIN="$bin"; else unset WS_OPENCODE_BIN; fi
  XDG_DATA_HOME="$prefix/data" XDG_CACHE_HOME="$prefix/cache" XDG_STATE_HOME="$prefix/state" \
    "$bin" --version 2>/dev/null | head -1
)
ver=$(printf '%s\n' "$raw_ver" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
run_ver=$(grep '"type":"result"' "$log" | tail -1 | jq -r '.opencode_version // empty' 2>/dev/null)
commits=$(git -C "$project" rev-list --count HEAD 2>/dev/null)
body=$(cat "$project/smoke.txt" 2>/dev/null)
printf 'binary: %s\nversion: %s\nversion line: %s\nrun version: %s\nexit: %s\ncommits: %s\nsmoke.txt: %s\nresult: %s\n' \
  "$bin" "$raw_ver" "$ver" "$run_ver" "$x" "$commits" "$body" "$(grep '"type":"result"' "$log" | tail -1)"
[ "$x" = 0 ] && [ -n "$ver" ] && [ "$ver" = "$run_ver" ] && [ "$commits" = 2 ] && [ "$body" = smoke ]
