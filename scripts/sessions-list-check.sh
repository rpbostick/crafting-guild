#!/usr/bin/env bash
# Cases for scripts/sessions-list.sh. Every case runs in a scratch copy of the workspace and points both
# WS_TAB_RUNS_ROOT and RUNS at directories under it, so no case can write the real runs/ tree. The project server is a
# stand-in HTTP server and the client is a stand-in `opencode`, so the cases need no live OpenCode server.
set -uo pipefail
# A suite run from inside an OpenCode session carries that session's id; the record cases set their own.
unset OPENCODE_SESSION_ID
REAL="$(cd "$(dirname "$0")/.." && pwd)"
source_script="$REAL/scripts/sessions-list.sh"
if [ "${1:-}" = --source ]; then source_script="${2:?--source needs a script}"; shift 2; fi
T=$(mktemp -d)
slug="sessions-check-$$"
project="$T/ws/product"
server_pid=""
bg_pid=""
cleanup() {
  [ -n "$bg_pid" ] && kill "$bg_pid" 2>/dev/null
  [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null
  rm -f "$REAL/projects/$slug.conf"
  rm -rf "$T"
}
trap cleanup EXIT

fail() { echo "$1 FAILED${2:+: $2}"; rc=1; }
pass() { echo "$1 ok"; }
rc=0

mkdir -p "$T/ws/bin" "$T/ws/scripts" "$T/ws/projects" "$T/ws/runs" "$T/bin" "$T/data" "$T/state" "$project/.worktrees/w" "$T/other"
git init -q -b main "$project"
cp "$source_script" "$T/ws/scripts/sessions-list.sh" || { echo "copy sessions-list.sh FAILED"; exit 1; }
cp "$REAL/scripts/lib.sh" "$T/ws/scripts/" || { echo "copy lib.sh FAILED"; exit 1; }
cp "$REAL/scripts/oc-service-password.sh" "$T/ws/scripts/" 2>/dev/null || true
cp "$REAL/config.sh" "$T/ws/config.sh" || { echo "copy config.sh FAILED"; exit 1; }
cp "$REAL/bin/ws" "$T/ws/bin/ws" || { echo "copy bin/ws FAILED"; exit 1; }
cat > "$T/ws/projects/$slug.conf" <<EOF
PROJECT_PATH="$project"
PROJECT_BRANCH="main"
TEST_CMD="true"
EOF

cat > "$T/api.py" <<'PY'
import base64, http.server, os, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.split("?")[0] != "/api/session":
            self.send_response(404)
            self.end_headers()
            return
        want = "Basic " + base64.b64encode(
            (os.environ.get("API_USER", "opencode") + ":" + os.environ.get("API_PASS", "testpw")).encode()
        ).decode()
        if self.headers.get("Authorization", "") != want:
            self.send_response(401)
            self.end_headers()
            return
        with open(os.environ["API_FIXTURE"], "rb") as fh:
            body = fh.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(os.environ["API_PORT_FILE"], "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
: > "$T/api.port"
API_FIXTURE="$T/api.json" API_PORT_FILE="$T/api.port" python3 -I "$T/api.py" &
server_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
  [ -s "$T/api.port" ] && break
  sleep 0.1
done
[ -s "$T/api.port" ] || { echo "stand-in API server FAILED to start"; exit 1; }
url="http://127.0.0.1:$(cat "$T/api.port")"

cat > "$T/bin/opencode" <<'SH'
#!/usr/bin/env bash
printf '%s\t%s\n' "$PWD" "$*" >> "$STUB_LOG"
case "${1:-}" in
  --version) printf 'opencode v2.2.7\n'; exit 0 ;;
  session)
    case "${2:-}" in
      export)
        id="${*: -1}"
        printf '{"id":"%s","exported":true}\n' "$id"
        exit 0 ;;
      delete|list) exit 0 ;;
    esac ;;
esac
exit 0
SH
chmod +x "$T/bin/opencode"

# run_sessions <script> <tab-root> <runs> [args...]
run_sessions() {
  local script="$1" tabroot="$2" runs="$3"
  shift 3
  env -u WS_PROJECT -u WS_TAB_PID -u WS_TAB_RUNS_ROOT -u RUNS -u WS_WAKE_URL -u OPENCODE_PASSWORD -u OPENCODE_SERVER_PASSWORD \
    PATH="$T/bin:$PATH" WS_OPENCODE_LINE=2 OPENCODE_PASSWORD=testpw WS_WAKE_URL="$url" \
    WS_TAB_RUNS_ROOT="$tabroot" RUNS="$runs" WS_PROJECT="$slug" \
    XDG_STATE_HOME="$T/state" XDG_DATA_HOME="$T/data" STUB_LOG="$T/opencode.log" \
    bash "$script" "$@"
}

started_at() { ps -o lstart= -p "$$" | sed 's/^ *//;s/  */ /g'; }

# A live tab for this shell process, optionally with its session and port records.
live_tab() { # <root> <session-or-empty> <port>
  local root="$1" sid="$2" port="$3"
  mkdir -p "$root/$slug/tabs"
  printf '%s\n' "$(started_at)" > "$root/$slug/tab.$$"
  if [ -n "$sid" ]; then printf '%s\n' "$sid" > "$root/$slug/tabs/$$.session"; else rm -f "$root/$slug/tabs/$$.session"; fi
  if [ -n "$port" ]; then printf '%s\n' "$port" > "$root/$slug/tabs/$$.port"; else rm -f "$root/$slug/tabs/$$.port"; fi
}

reset_runs() { rm -rf "$T/ws/runs/$slug"; mkdir -p "$T/ws/runs/$slug"; : > "$T/opencode.log"; }

now_ms=$(date +%s%3N)
old_ms=$(( now_ms - 30 * 86400000 ))
young_ms=$(( now_ms - 60000 ))

# Case 1: a live tab maps its conversation open with pid and port; a busy turn is open (busy); another project's
# session is not in this workspace's list.
reset_runs
cat > "$T/api.json" <<EOF
[
 {"id":"ses_tab","title":"My tab","directory":"$project","time":{"created":$now_ms,"updated":$now_ms}},
 {"id":"ses_busy","title":"Busy now","directory":"$project/.worktrees/w","time":{"created":$now_ms,"updated":$now_ms,"busy":$((now_ms - 1000))}},
 {"id":"ses_orphan","title":"Old orphan","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_other","title":"Other project","directory":"$T/other","time":{"created":$old_ms,"updated":$old_ms}}
]
EOF
live_tab "$T/ws/runs" ses_tab 4321
out=$(run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --slug "$slug" 2>&1); x=$?
if [ "$x" = 0 ] \
  && grep -qE "^open +ses_tab  pid $$ port 4321" <<< "$out" \
  && grep -qF 'open (busy)' <<< "$out" && grep -qF 'ses_busy' <<< "$out" \
  && grep -qF 'orphan' <<< "$out" && grep -qF 'ses_orphan' <<< "$out" \
  && ! grep -qF 'ses_other' <<< "$out"; then
  pass "sessions list maps a live tab and marks a running turn busy"
else fail "sessions list map/busy" "exit $x: $out"; fi
out=$(run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --brief --slug "$slug" 2>&1); x=$?
if [ "$x" = 0 ] && grep -qF "ws sessions --prune --slug $slug" <<< "$out" \
  && grep -qF '4 session(s) seen' <<< "$out"; then
  pass "sessions --brief prints the runnable prune command with the slug and the count seen"
else fail "sessions brief" "exit $x: $out"; fi
out=$(run_sessions "$T/ws/bin/ws" "$T/ws/runs" "$T/ws/runs/$slug" --project "$slug" sessions --slug "$slug" 2>&1); x=$?
if [ "$x" = 0 ] && grep -qE "^open +ses_tab  pid $$ port 4321" <<< "$out"; then
  pass "ws sessions reaches the listing through the launcher"
else fail "ws sessions launcher" "exit $x: $out"; fi

# Case 2: a dry run names only the old orphan under the project and deletes nothing. The busy session, the other
# project's session, the young one, and the ones named by keep-sessions, a wake and a running bg job are kept.
reset_runs
cat > "$T/api.json" <<EOF
[
 {"id":"ses_old","title":"Old orphan","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_busy","title":"Busy now","directory":"$project","time":{"created":$old_ms,"updated":$now_ms,"busy":$now_ms}},
 {"id":"ses_other","title":"Other project","directory":"$T/other","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_kept","title":"Kept","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_wake","title":"Woken later","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_bg","title":"Background","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_young","title":"Young","directory":"$project","time":{"created":$young_ms,"updated":$young_ms}}
]
EOF
printf 'ses_kept\n' > "$T/ws/runs/$slug/keep-sessions"
mkdir -p "$T/ws/runs/$slug/wake" "$T/ws/runs/$slug/bg"
printf 'session=ses_wake\nurl=%s\n' "$url" > "$T/ws/runs/$slug/wake/w1.job"
python3 -I -c 'import time; time.sleep(60)' ses_bg &
bg_pid=$!
printf '%s\n' "$bg_pid" > "$T/ws/runs/$slug/bg/job.pid"
out=$(run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --prune --slug "$slug" 2>&1); x=$?
if [ "$x" = 0 ] && grep -qF 'would delete ses_old' <<< "$out" \
  && ! grep -q 'would delete ses_busy' <<< "$out" && ! grep -q 'would delete ses_other' <<< "$out" \
  && ! grep -q 'would delete ses_kept' <<< "$out" && ! grep -q 'would delete ses_wake' <<< "$out" \
  && ! grep -q 'would delete ses_bg' <<< "$out" && ! grep -q 'would delete ses_young' <<< "$out" \
  && grep -qF '1 of 7 session(s) seen' <<< "$out" \
  && grep -qF 'dry run' <<< "$out" && [ ! -s "$T/opencode.log" ]; then
  pass "sessions prune dry run names only the old orphan and deletes nothing"
else fail "sessions prune dry run" "exit $x: $out; log: $(cat "$T/opencode.log" 2>/dev/null)"; fi
kill "$bg_pid" 2>/dev/null; wait "$bg_pid" 2>/dev/null; bg_pid=""

# Case 3: --yes exports each candidate before deleting it, and never touches the busy or another project's session.
reset_runs
cat > "$T/api.json" <<EOF
[
 {"id":"ses_delete","title":"Delete me","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_busy","title":"Busy now","directory":"$project","time":{"created":$old_ms,"updated":$now_ms,"busy":$now_ms}},
 {"id":"ses_other","title":"Other project","directory":"$T/other","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_young","title":"Young","directory":"$project","time":{"created":$young_ms,"updated":$young_ms}}
]
EOF
out=$(run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --prune --slug "$slug" --yes 2>&1); x=$?
exports=$(grep -c 'session export .*ses_delete' "$T/opencode.log" 2>/dev/null || true)
deletes=$(grep -c 'session delete .*ses_delete' "$T/opencode.log" 2>/dev/null || true)
otherdeletes=$(grep -c 'session delete .*ses_\(busy\|other\|young\)' "$T/opencode.log" 2>/dev/null || true)
if [ "$x" = 0 ] && [ "$exports" = 1 ] && [ "$deletes" = 1 ] && [ "$otherdeletes" = 0 ] \
  && grep -qF 'deleted ses_delete' <<< "$out" \
  && [ -f "$T/ws/runs/$slug/deleted-sessions/ses_delete.json" ] \
  && jq -e . "$T/ws/runs/$slug/deleted-sessions/ses_delete.json" >/dev/null 2>&1 \
  && awk -F'\t' -v dir="$T/ws" '$1 == dir { found = 1 } END { exit !found }' "$T/opencode.log"; then
  pass "sessions prune exports each old orphan and deletes only it"
else fail "sessions prune delete" "exit $x: $out; exports=$exports deletes=$deletes other=$otherdeletes log: $(cat "$T/opencode.log" 2>/dev/null)"; fi

# Case 4: a live tab with no session record refuses the prune and names the file whose id would map it.
reset_runs
cat > "$T/api.json" <<EOF
[
 {"id":"ses_old","title":"Old orphan","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}}
]
EOF
live_tab "$T/ws/runs" "" 4322
out=$(run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --prune --slug "$slug" --yes 2>&1); x=$?
if [ "$x" != 0 ] && grep -qF "pid $$" <<< "$out" \
  && grep -qF "runs/$slug/tabs/$$.session" <<< "$out" \
  && grep -qF "ws sessions --record $$" <<< "$out" \
  && grep -qF "deleted-sessions/<id>.json" <<< "$out" \
  && [ ! -s "$T/opencode.log" ]; then
  pass "sessions prune refuses while a live tab has no session record and names --record as the remedy"
else fail "sessions prune unrecorded tab" "exit $x: $out; log: $(cat "$T/opencode.log" 2>/dev/null)"; fi

# Case 5: the real script, run from the real workspace with RUNS pointed at scratch, writes no runs/<slug> there.
# This is the same override every case above uses, checked against the real $WS/runs path.
reset_runs
cat > "$T/api.json" <<EOF
[
 {"id":"ses_guard","title":"Guard","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}}
]
EOF
cat > "$REAL/projects/$slug.conf" <<EOF
PROJECT_PATH="$project"
PROJECT_BRANCH="main"
TEST_CMD="true"
EOF
guard_runs="$T/guard-runs"
out=$(run_sessions "$REAL/scripts/sessions-list.sh" "$T/guard-tabs" "$guard_runs" --prune --slug "$slug" --yes 2>&1); x=$?
if [ "$x" = 0 ] && [ ! -e "$REAL/runs/$slug" ] \
  && [ -f "$guard_runs/deleted-sessions/ses_guard.json" ] \
  && grep -qF 'deleted ses_guard' <<< "$out"; then
  pass "sessions cases write only the scratch runs tree"
else fail "sessions real runs guard" "exit $x: $out; real=$REAL/runs/$slug"; fi

# Case 6: a response holding exactly the requested limit is reported as possibly truncated. WS_SESSIONS_LIMIT keeps the
# fixture small; the script's default ceiling is what the live run uses.
reset_runs
cat > "$T/api.json" <<EOF
[
 {"id":"ses_one","title":"One","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_two","title":"Two","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_three","title":"Three","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}}
]
EOF
out=$(WS_SESSIONS_LIMIT=3 run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --brief --slug "$slug" 2>&1); x=$?
if [ "$x" = 0 ] && grep -qF 'may be truncated' <<< "$out" \
  && grep -qF '3 session(s) seen' <<< "$out"; then
  pass "sessions warns that a full-limit response may be truncated"
else fail "sessions truncation note" "exit $x: $out"; fi

# Case 7: a response below the limit is complete, so it carries no truncation note.
reset_runs
cat > "$T/api.json" <<EOF
[
 {"id":"ses_one","title":"One","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}},
 {"id":"ses_two","title":"Two","directory":"$project","time":{"created":$old_ms,"updated":$old_ms}}
]
EOF
out=$(WS_SESSIONS_LIMIT=3 run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --brief --slug "$slug" 2>&1); x=$?
if [ "$x" = 0 ] && ! grep -qF 'may be truncated' <<< "$out" \
  && grep -qF '2 session(s) seen' <<< "$out"; then
  pass "sessions prints no truncation note below the limit"
else fail "sessions no truncation note" "exit $x: $out"; fi

# Case 8: --record writes the caller's session for a live tab, atomically and 0600, and prints the file and the tab.
reset_runs
live_tab "$T/ws/runs" "" 4323
record_file="$T/ws/runs/$slug/tabs/$$.session"
out=$(OPENCODE_SESSION_ID=ses_recorded run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --record $$ 2>&1); x=$?
if [ "$x" = 0 ] && [ "$(cat "$record_file" 2>/dev/null)" = ses_recorded ] \
  && [ "$(stat -c %a "$record_file" 2>/dev/null)" = 600 ] \
  && [ -z "$(compgen -G "$T/ws/runs/$slug/tabs/$$.session.tmp.*")" ] \
  && grep -qF "ses_recorded" <<< "$out" && grep -qF "pid $$" <<< "$out"; then
  pass "sessions --record writes the caller's session for a live tab"
else fail "sessions --record writes" "exit $x: $out"; fi

# Case 9: the two-argument form writes an id known from another shell and validates its shape only.
out=$(run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --record $$ ses_othertab 2>&1); x=$?
if [ "$x" = 0 ] && [ "$(cat "$record_file" 2>/dev/null)" = ses_othertab ]; then
  pass "sessions --record <pid> <session-id> writes an id from another shell without a caller id"
else fail "sessions --record explicit id" "exit $x: $out"; fi
out=$(run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --record $$ not-a-session 2>&1); x=$?
if [ "$x" != 0 ] && grep -qF 'ses_' <<< "$out" && [ "$(cat "$record_file" 2>/dev/null)" = ses_othertab ]; then
  pass "sessions --record refuses an explicit id of the wrong shape"
else fail "sessions --record bad explicit id" "exit $x: $out"; fi

# Case 10: --record refuses a caller id missing from the environment, and leaves no file.
rm -f "$record_file"
out=$(run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --record $$ 2>&1); x=$?
if [ "$x" != 0 ] && grep -qF 'OPENCODE_SESSION_ID' <<< "$out" && [ ! -e "$record_file" ]; then
  pass "sessions --record refuses a missing caller session id"
else fail "sessions --record missing caller" "exit $x: $out"; fi

# Case 11: --record refuses a pid that is not a live tab of this project.
sleep 0.1 & deadpid=$!; wait "$deadpid" 2>/dev/null || true
printf '%s\n' 'Mon Jan  1 00:00:00 2001' > "$T/ws/runs/$slug/tab.$deadpid"
out=$(OPENCODE_SESSION_ID=ses_recorded run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "$T/ws/runs/$slug" --record "$deadpid" 2>&1); x=$?
if [ "$x" != 0 ] && grep -qF 'not a live tab' <<< "$out" \
  && [ ! -e "$T/ws/runs/$slug/tabs/$deadpid.session" ]; then
  pass "sessions --record refuses a pid that is not a live tab"
else fail "sessions --record dead pid" "exit $x: $out"; fi

# Case 12: a live chat tab has no project conf, so --record resolves runs/chat the way ws chat does and writes its
# session there. The pid alone selects chat; no --project is needed from inside the chat tab.
mkdir -p "$T/ws/runs/chat/tabs"
printf '%s\n' "$(started_at)" > "$T/ws/runs/chat/tab.$$"
chat_record="$T/ws/runs/chat/tabs/$$.session"
out=$(OPENCODE_SESSION_ID=ses_chat run_sessions "$T/ws/scripts/sessions-list.sh" "$T/ws/runs" "" --record $$ 2>&1); x=$?
if [ "$x" = 0 ] && [ "$(cat "$chat_record" 2>/dev/null)" = ses_chat ] \
  && [ "$(stat -c %a "$chat_record" 2>/dev/null)" = 600 ] \
  && grep -qF "runs/chat/tabs/$$.session" <<< "$out"; then
  pass "sessions --record writes a live chat tab's session under runs/chat"
else fail "sessions --record chat tab" "exit $x: $out"; fi
rm -f "$T/ws/runs/chat/tab.$$" "$chat_record"

[ "$rc" = 0 ] && echo "sessions list cases passed"
exit "$rc"
