#!/usr/bin/env bash
# Focused cases for WS_OPENCODE_BIN: a builder's version line and client follow it, an unset or empty value keeps
# `opencode` from PATH, and an explicit value that does not resolve fails with that value before any client starts.
# selftest.sh runs this; it also runs alone from the worktree root.
set -uo pipefail
WS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d) || { echo "opencode-bin check: cannot make a scratch directory"; exit 1; }
trap 'rm -rf "$T"' EXIT
rc=0
fail() { echo "$1 FAILED: ${2:-}"; rc=1; }
pass() { echo "$1 ok"; }

# Each client records its argv and replays the sample log, so the check reads the call from the client side.
make_client() { # <dir> <version>
  cat > "$1/opencode" <<EOF
#!/usr/bin/env bash
case "\$1" in
  --version) echo "opencode v$2"; exit 0 ;;
esac
printf '%s\n' "\$*" >> "\${OC_CALLS:?the check needs OC_CALLS}"
cat "\${OC_SAMPLE:?the check needs OC_SAMPLE}"
EOF
  chmod +x "$1/opencode"
}
mkdir -p "$T/bin-default" "$T/bin-alt"
make_client "$T/bin-default" 2.2.7
make_client "$T/bin-alt" 2.4.2
printf '{"permission":{}}\n' > "$T/opencode.json"
printf 'git push *\n' > "$T/deny"
printf '# smoke\nReply with the result.\n' > "$T/prompt.md"
printf '<td>DeepSeek V4.1 Flash</td><td>Not used</td><td>0 days*</td><p>DeepSeek: ZDR agreement is renewed monthly. The current agreement is valid through October 31, 2026.</p>\n' > "$T/go.html"
sample="$WS/scripts/fixtures/opencode-sample.jsonl"

run_builder() { # <bin setting|unset> <log> <calls>
  local setting="$1" log="$2" calls="$3" x=0
  (
    unset WS_OPENCODE_BIN
    [ "$setting" = unset ] || export WS_OPENCODE_BIN="$setting"
    PATH="$T/bin-default:$PATH" OC_CALLS="$calls" OC_SAMPLE="$sample" \
      WS_ZDR_PAGE="$T/go.html" WS_TODAY=2026-10-31 WS_RUN_DENY="$T/deny" \
      bash "$WS/scripts/opencode-builder.sh" --model opencode-go/deepseek-v4.1-flash --budget 1 \
        --config "$T/opencode.json" --log "$log" --name "opencode-bin-check" --plain "$T/prompt.md"
  ) > "$log" 2>&1 || x=$?
  return "$x"
}
version_line() { grep '"type":"result"' "$1" | tail -1 | jq -r '.opencode_version // empty' 2>/dev/null; }

run_builder "$T/bin-alt/opencode" "$T/alt.log" "$T/alt.calls"; x=$?
v=$(version_line "$T/alt.log")
[ "$x" = 0 ] && [ "$v" = 2.4.2 ] && [ -s "$T/alt.calls" ] && [ ! -e "$T/default.calls" ] \
  && pass "WS_OPENCODE_BIN runs the named client and records its version" \
  || fail "WS_OPENCODE_BIN runs the named client and records its version" "exit $x version=$v calls=$(cat "$T/alt.calls" 2>/dev/null)
$(tail -5 "$T/alt.log" 2>/dev/null)"

run_builder unset "$T/unset.log" "$T/unset.calls"; x=$?
v=$(version_line "$T/unset.log")
[ "$x" = 0 ] && [ "$v" = 2.2.7 ] && [ -s "$T/unset.calls" ] \
  && pass "an unset WS_OPENCODE_BIN keeps the opencode on PATH" \
  || fail "an unset WS_OPENCODE_BIN keeps the opencode on PATH" "exit $x version=$v calls=$(cat "$T/unset.calls" 2>/dev/null)"

run_builder "" "$T/empty.log" "$T/empty.calls"; x=$?
v=$(version_line "$T/empty.log")
[ "$x" = 0 ] && [ "$v" = 2.2.7 ] && [ -s "$T/empty.calls" ] \
  && pass "an empty WS_OPENCODE_BIN keeps the opencode on PATH" \
  || fail "an empty WS_OPENCODE_BIN keeps the opencode on PATH" "exit $x version=$v calls=$(cat "$T/empty.calls" 2>/dev/null)"

missing="$T/missing/opencode"
run_builder "$missing" "$T/missing.log" "$T/missing.calls"; x=$?
[ "$x" != 0 ] && grep -Fq "WS_OPENCODE_BIN=$missing" "$T/missing.log" && [ ! -e "$T/missing.calls" ] \
  && pass "an unresolvable WS_OPENCODE_BIN fails with the path before a client starts" \
  || fail "an unresolvable WS_OPENCODE_BIN fails with the path before a client starts" "exit $x
$(cat "$T/missing.log" 2>/dev/null)"

# The review launcher resolves the same value. Its reply must be a valid review or it would ask for a continue; this
# sample is valid, so one call and one version line prove the path.
jq -c 'if .type == "text" then .part.text = "{\"verdict\":\"merge\",\"summary\":\"stand-in\",\"blocking\":[],\"suggestions\":[]}" else . end' \
  "$sample" > "$T/review-sample.jsonl"
(
  unset WS_OPENCODE_BIN
  export WS_OPENCODE_BIN="$T/bin-alt/opencode"
  PATH="$T/bin-default:$PATH" OC_CALLS="$T/review.calls" OC_SAMPLE="$T/review-sample.jsonl" \
    WS_ZDR_PAGE="$T/go.html" WS_TODAY=2026-10-31 \
    bash "$WS/scripts/opencode-review.sh" --model opencode-go/deepseek-v4.1-flash --budget 1 \
      --config "$T/opencode.json" --log "$T/review.log" --name "opencode-bin-check-review" "$T/prompt.md"
) > "$T/review.log" 2>&1; x=$?
v=$(version_line "$T/review.log")
[ "$x" = 0 ] && [ "$v" = 2.4.2 ] && [ -s "$T/review.calls" ] \
  && pass "a review follows WS_OPENCODE_BIN and records its version" \
  || fail "a review follows WS_OPENCODE_BIN and records its version" "exit $x version=$v calls=$(cat "$T/review.calls" 2>/dev/null)
$(tail -5 "$T/review.log" 2>/dev/null)"

exit "$rc"
