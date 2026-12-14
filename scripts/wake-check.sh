#!/usr/bin/env bash
# ws wake on a throwaway project with stand-ins for systemd-run, systemctl, systemd-analyze and opencode; selftest.sh runs this.
# The stand-in systemd-run records its arguments and, unless told not to, runs the unit's command at once.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
# wake.sh reads --at in WS_TZ, so the expected time below has to be worked out in the same zone.
[ -z "${WS_TZ:-}" ] || export TZ="$WS_TZ"
repo=$(mktemp -d); slug="wake-$(basename "$repo" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9\n' '-' | sed 's/-*$//')"
runs="$WS/runs/$slug"; conf="$WS/projects/$slug.conf"; bin="$repo/.bin"; log="$repo/.log"
trap '[ -n "${chainpid:-}" ] && kill "$chainpid" 2>/dev/null; [ -n "${api_pid:-}" ] && kill "$api_pid" 2>/dev/null; rm -rf "$repo" "$runs" "$WS/plans/$slug"; rm -f "$conf"' EXIT
fail() { echo "wake check FAILED: $1"; printf '%s\n' "${out:-}"; exit 1; }
git -C "$repo" init -q -b main
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m first
printf 'PROJECT_PATH="%s"\nPROJECT_BRANCH="main"\nTEST_CMD="true"\n' "$repo" > "$conf"
mkdir -p "$runs" "$bin" "$log"
cat > "$bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$STANDIN_LOG/systemd-run.args"
# A name-only --setenv=WS_OPENCODE_BIN is filled from this process's environment, as systemd-run fills it. Record the
# value and the unit that gets it, so a case can tell an exported config value from a shell variable.
case " $* " in
  *" --setenv=WS_OPENCODE_BIN "*)
    unit=""
    for a in "$@"; do case "$a" in --unit=*) unit="${a#--unit=}" ;; esac; done
    printf '%s\t%s\n' "$unit" "${WS_OPENCODE_BIN-<unset>}" >> "$STANDIN_LOG/setenv.selector" ;;
esac
case "$*" in *_backstop*) exit 0 ;; esac
case "$*" in *-backstop*) exit 0 ;; esac
[ "${STANDIN_RUN:-fire}" = refuse ] && { echo "Failed to start transient timer unit" >&2; exit 1; }
[ "${STANDIN_RUN:-fire}" = hold ] && exit 0
# The unit runs without the arming shell's environment: only its --setenv names and the manager environment the cases
# list in STANDIN_KEEP. A variable that must be forwarded but is in neither is absent when the unit fires, so its case
# fails rather than passing on the caller's environment.
unit_env=()
for arg in "$@"; do
  case "$arg" in
    --setenv=*=*) unit_env+=("${arg#--setenv=}") ;;
    --setenv=*) name="${arg#--setenv=}"; [ -z "${!name+x}" ] || unit_env+=("$name=${!name}") ;;
  esac
done
for name in ${STANDIN_KEEP:-}; do
  [ -z "${!name+x}" ] || unit_env+=("$name=${!name}")
done
while [ $# -gt 0 ] && [[ $1 == -* ]]; do shift; done
if [ "${STANDIN_RUN:-fire}" = detach ]; then env -i "${unit_env[@]}" "$@" >/dev/null 2>&1 & exit 0; fi
env -i "${unit_env[@]}" "$@" || true
EOF
cat > "$bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STANDIN_LOG/systemctl.args"
case "$*" in
  *is-active*) [ -f "$STANDIN_LOG/active" ] ;;
  *list-timers*) echo "Tue 2026-11-04 09:00:00 MST  8h left  n/a  ws-wake-x.timer ws-wake-x.service" ;;
esac
EOF
cat > "$bin/systemd-analyze" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$STANDIN_LOG/systemd-analyze.args"
case "${2:-}" in
  *bogus*) echo "Failed to parse calendar specification '${2}': Invalid argument" >&2; exit 1 ;;
esac
echo "Normalized form: *-*-* 00:00:00"
EOF
cat > "$bin/opencode" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STANDIN_LOG/opencode.args"
printf 'x\n' >> "$STANDIN_LOG/oc.calls"
printf '%s' "${OPENCODE_PASSWORD:-${OPENCODE_SERVER_PASSWORD:-}}" > "$STANDIN_LOG/opencode.password"
case "${STANDIN_OC:-ok}" in
  ok) echo '{"type":"step_start","sessionID":"ses_x"}' ;;
  # OpenCode 1.19.1 prints this line for a closed port as well as for an unknown session.
  down) printf '\033[91mError: \033[0mSession not found\n' >&2; exit 1 ;;
  # A server that is down for the first call and healthy after: the wake must retry, not fail.
  flaky) n=$(( $(cat "$STANDIN_LOG/oc.count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STANDIN_LOG/oc.count"
         if [ "$n" -le "${STANDIN_OC_FAILS:-1}" ]; then printf 'Error: server down\n' >&2; exit 1; fi
         echo '{"type":"step_start","sessionID":"ses_x"}' ;;
  silent) exec sleep 30 ;;
  # Delivered, but the session's turn keeps running: a client that stays attached to it is the case below. The pid is
  # written before the event, so the case can check the process itself instead of trusting the sender's own log line.
  hold) echo $$ > "$STANDIN_LOG/oc.pid"; echo '{"type":"step_start","sessionID":"ses_x"}'; exec sleep 30 ;;
  # A provider error arrives after the user message exists, so the message was delivered.
  apierror) echo '{"type":"error","sessionID":"ses_x","error":{"name":"APIError","data":{"message":"Cannot connect to API"}}}' ;;
  # A detached client stores the message as a note and starts no step; its own notice says so.
  detached) echo '{"type":"text","sessionID":"ses_x","part":{"type":"text","text":"message stored; the client is detached, so no turn starts"}}' ;;
  # The same outcome with no notice in the output: a text part with no step is a note, not a turn.
  note) echo '{"type":"text","sessionID":"ses_x","part":{"type":"text","text":"message stored"}}' ;;
esac
EOF
chmod +x "$bin/systemd-run" "$bin/systemctl" "$bin/systemd-analyze" "$bin/opencode"
# An outer shell's client selector would replace the stand-in this check resolves from PATH. The cases that exercise
# the selector set it for their own invocation and clear it after. An outer tab-record root would likewise put tab
# records where this check's runs/ files are not, and an outer tab identity would let the send choice depend on the
# caller's own tab; the cases that need either set it themselves.
unset WS_OPENCODE_BIN WS_TAB_RUNS_ROOT WS_TAB_PID
# A second stand-in records its own arguments, so a case can tell the selector's client from the PATH stub.
cat > "$bin/opencode-alt" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STANDIN_LOG/opencode-alt.args"
printf 'x\n' >> "$STANDIN_LOG/oc.calls"
case "${STANDIN_OC:-ok}" in down) printf 'Error: server down\n' >&2; exit 1 ;; esac
echo '{"type":"step_start","sessionID":"ses_x"}'
EOF
chmod +x "$bin/opencode-alt"
# The 2.x send is one HTTP request, so the stand-in is one small server per URL the cases need. Each records the
# method, path, Basic auth and body it received, and answers the status in <name>.status (200 unless a case writes
# another). One process serves them all on ephemeral ports, so no case competes for a fixed port.
cat > "$repo/api.py" <<'PY'
import http.server, json, os, sys, threading, time

base = os.environ["API_DIR"]
names = sys.argv[1:]
ports = {}

class Handler(http.server.BaseHTTPRequestHandler):
    name = ""

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length).decode()
        status = 200
        try:
            with open(os.path.join(base, self.name + ".status"), encoding="utf-8") as fh:
                status = int(fh.read().strip())
        except (OSError, ValueError):
            pass
        with open(os.path.join(base, self.name + ".log"), "a", encoding="utf-8") as fh:
            fh.write(json.dumps({
                "method": "POST",
                "path": self.path,
                "authorization": self.headers.get("Authorization", ""),
                "body": body,
            }, sort_keys=True) + "\n")
        payload = b'{"data":{}}' if status == 200 else b'{"name":"Error","message":"the stand-in refused the prompt"}'
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass

def serve(name):
    handler = type("Handler_" + name, (Handler,), {"name": name})
    server = http.server.HTTPServer(("127.0.0.1", 0), handler)
    ports[name] = server.server_address[1]
    server.serve_forever()

threads = [threading.Thread(target=serve, args=(name,), daemon=True) for name in names]
for thread in threads:
    thread.start()
while len(ports) < len(names):
    time.sleep(0.01)
with open(os.path.join(base, "ports.json"), "w", encoding="utf-8") as fh:
    json.dump(ports, fh)
threading.Event().wait()
PY
api_dir="$log/api"; mkdir -p "$api_dir"
API_DIR="$api_dir" python3 -I "$repo/api.py" main legacy service fallback current moved moved2 explicit pinned reset oldjob taba tabb tabpinned refuse &
api_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
  [ -s "$api_dir/ports.json" ] && break
  sleep 0.1
done
[ -s "$api_dir/ports.json" ] || fail "the stand-in API servers did not start"
api_port() { jq -r --arg n "$1" '.[$n]' "$api_dir/ports.json"; }
api_url() { printf 'http://127.0.0.1:%s\n' "$(api_port "$1")"; }
api_field() { jq -r "$2" "$api_dir/$1.log" 2>/dev/null | tail -n1; }
export PATH="$bin:$PATH" STANDIN_LOG="$log" WS_PROJECT="$slug" WS_OPENCODE_LINE="${WS_OPENCODE_LINE:-1}"
# The user manager's environment a real timer already has when it fires: the stand-in copies these names from the
# arming shell explicitly. They are the stand-ins' own controls and the settings the firing cases pin; WS_WAKE_SEND is
# not among them, so it reaches the unit only when wake.sh forwards it.
export STANDIN_KEEP="HOME USER LOGNAME STANDIN_LOG STANDIN_OC STANDIN_OC_FAILS WS_OPENCODE_LINE WS_CHAIN_POLL WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP WS_WAKE_RETRY_DELAY WS_WAKE_TIMEOUT"
export WS_WAKE_URL=http://127.0.0.1:1
# A 2.x wake reads the service's password from XDG_STATE_HOME; this case's own empty state directory keeps the machine's
# real service password out of the stand-in's log and the assertions below.
export XDG_STATE_HOME="$repo/state"
# retries are real but instant here; the down case disables them.
export WS_WAKE_RETRY_DELAY=0
export WS_WAKE_UNIT_DIR="$repo/systemd"; mkdir -p "$WS_WAKE_UNIT_DIR"
# The session's own 2.x server password is in a `ws oc` tab's environment; the stand-in prefers OPENCODE_PASSWORD,
# so it would read that instead of the variable this case passes. Clear all three before the cases set their own.
unset OPENCODE_SERVER_PASSWORD OPENCODE_SERVER_USERNAME OPENCODE_PASSWORD
ws() { "$WS/bin/ws" "$@"; }

# A wake delivered: the message reaches the session untouched, even one a flag parser would eat, and nothing stays behind.
msg=$'--- the chain stopped\nsecond line'
out=$(ws wake ses_abc123 "$msg" 2>&1) || fail "ws wake exited non-zero"
expected=$(printf '%s\n' run --attach http://127.0.0.1:1 --session ses_abc123 --format json -- "$msg")
[ "$(cat "$log/opencode.args" 2>/dev/null)" = "$expected" ] || fail "delivery arguments: $(cat "$log/opencode.args" 2>/dev/null)"
[ ! -f "$runs/wake.failed" ] || fail "a delivered wake left wake.failed"
[ -z "$(ls "$runs/wake" 2>/dev/null)" ] || fail "a delivered wake left files: $(ls "$runs/wake")"
grep -q 'delivered' "$runs/wake.log" || fail "no delivered line in wake.log"
grep -qx -- "--on-active=1s" "$log/systemd-run.args" || fail "no timer for a wake with no time"
grep -q -- "^--setenv=PATH=$bin:" "$log/systemd-run.args" || fail "the timer does not carry PATH"
echo "ws wake delivers one message through a transient timer ok"

# A delivered wake on 1.x lets go of the client: the turn runs on the server, so the sender kills its client once the
# message is delivered rather than leaving a process attached for the turn's full length. Detaching does not make an
# `opencode run` turn interactive (docs/opencode-orchestrator.md, "Waking an idle session"); the 2.x case above posts
# to the session API and launches no client. The stand-in's pid is checked directly: a sender that logs delivery and
# exits without killing or waiting for its client passes every other assertion here.
: > "$runs/wake.log"
rm -f "$log/oc.pid"
export STANDIN_OC=hold
started=$(date +%s)
out=$(ws wake ses_abc123 "released after delivery" 2>&1) || fail "a delivered wake that stays attached failed: $out"
attached=$(( $(date +%s) - started ))
[ "$attached" -lt 10 ] || fail "the sender stayed attached $attached s after delivery"
grep -q 'delivered to ses_abc123' "$runs/wake.log" || fail "no delivered line in wake.log: $(tail -n 2 "$runs/wake.log")"
[ ! -f "$runs/wake.failed" ] || fail "a delivered wake left wake.failed"
[ -z "$(ls "$runs/wake" 2>/dev/null)" ] || fail "a delivered wake left files: $(ls "$runs/wake")"
standin_pid=$(cat "$log/oc.pid" 2>/dev/null)
[ -n "$standin_pid" ] || fail "the stand-in client recorded no pid, so the case cannot tell whether it was left attached"
! kill -0 "$standin_pid" 2>/dev/null || fail "the sender exited but left its client (pid $standin_pid) attached"
unset STANDIN_OC
echo "a delivered wake kills its client, logs it and cleans up ok"

# The password goes by name only: not in systemd-run's arguments, not in the files, and still reaches opencode.
: > "$log/systemd-run.args"
out=$(OPENCODE_SERVER_PASSWORD=s3cret-word ws wake ses_abc123 "hello" 2>&1) || fail "wake with a password"
grep -qx -- "--setenv=OPENCODE_SERVER_PASSWORD" "$log/systemd-run.args" || fail "the password is not passed by name"
grep -q 's3cret-word' "$log/systemd-run.args" && fail "the password is on systemd-run's command line"
grep -rq 's3cret-word' "$runs" && fail "the password was written under runs/"
[ "$(cat "$log/opencode.password")" = s3cret-word ] || fail "opencode did not get the password from its environment"
echo "ws wake takes the password from the environment, by name ok"

# A timer runs with the user manager's environment, not the shell that armed it: a client selector exported here would
# be gone when the timer fires. The transient unit forwards it by name, so the value stays off the command line.
rm -f "$log/opencode-alt.args"
: > "$log/systemd-run.args"
out=$(WS_OPENCODE_BIN="$bin/opencode-alt" ws wake ses_abc123 "selector one shot" 2>&1) || fail "a wake with WS_OPENCODE_BIN exited non-zero: $out"
grep -qx -- "--setenv=WS_OPENCODE_BIN" "$log/systemd-run.args" || fail "the one-shot unit does not forward WS_OPENCODE_BIN: $(cat "$log/systemd-run.args")"
grep -qF "$bin/opencode-alt" "$log/systemd-run.args" && fail "the selector value is on systemd-run's command line"
[ -s "$log/opencode-alt.args" ] || fail "the one-shot fire did not run the client WS_OPENCODE_BIN names"
echo "a one-shot wake forwards WS_OPENCODE_BIN by name and fires that client ok"

# A selector placed in config.sh or config.local.sh is a shell variable, not an export. A unit that forwards it by name
# is filled from the arming process's environment, so lib.sh exports it. A scratch workspace (its own copied config and
# wake scripts, this checkout's stand-ins on PATH) shows the value reaching one-shot, backstop and recurring units with
# no exported variable in the calling shell.
sc="$repo/scratch-ws"
mkdir -p "$sc/projects" "$sc/scripts"
cp "$WS/config.sh" "$sc/config.sh"
cp "$WS/scripts/wake.sh" "$WS/scripts/lib.sh" "$WS/scripts/oc-service-password.sh" "$sc/scripts/"
chmod +x "$sc/scripts/wake.sh"
printf 'PROJECT_PATH="%s"\nPROJECT_BRANCH="main"\nTEST_CMD="true"\n' "$repo" > "$sc/projects/$slug.conf"
printf 'WS_OPENCODE_BIN=%s\n' "$bin/opencode-alt" > "$sc/config.local.sh"
rm -f "$log/opencode-alt.args" "$log/setenv.selector"
: > "$log/systemd-run.args"
out=$(env -u WS_OPENCODE_BIN bash "$sc/scripts/wake.sh" --project "$slug" ses_abc123 "selector from config" 2>&1) \
  || fail "a wake with a selector in config.local.sh failed: $out"
grep -qx -- "--setenv=WS_OPENCODE_BIN" "$log/systemd-run.args" \
  || fail "the one-shot unit from config.local.sh does not forward WS_OPENCODE_BIN: $(cat "$log/systemd-run.args")"
grep -qF "$bin/opencode-alt" "$log/systemd-run.args" && fail "the config selector value is on systemd-run's command line"
[ -s "$log/setenv.selector" ] \
  && awk -F '\t' -v v="$bin/opencode-alt" '$2 == v { found = 1 } END { exit !found }' "$log/setenv.selector" \
  || fail "config.local.sh's selector was not exported to systemd-run: $(cat "$log/setenv.selector" 2>/dev/null)"
[ -s "$log/opencode-alt.args" ] || fail "the one-shot fire from config.local.sh did not run the selected client"
# The backstop unit is a second systemd-run call: it must get the same exported value.
export STANDIN_OC=down WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=60
rm -f "$log/setenv.selector" "$log/opencode-alt.args"
: > "$log/systemd-run.args"
out=$(env -u WS_OPENCODE_BIN bash "$sc/scripts/wake.sh" --project "$slug" ses_abc123 "selector backstop" 2>&1) \
  || fail "a failing wake with a selector in config.local.sh failed: $out"
[ -s "$log/setenv.selector" ] \
  && awk -F '\t' -v v="$bin/opencode-alt" '$1 ~ /-backstop$/ && $2 == v { found = 1 } END { exit !found }' "$log/setenv.selector" \
  || fail "the backstop unit did not get config.local.sh's selector: $(cat "$log/setenv.selector" 2>/dev/null)"
unset STANDIN_OC WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP
# A recurring unit reads a 0600 environment file, so it carries the selector there rather than on a command line.
out=$(env -u WS_OPENCODE_BIN bash "$sc/scripts/wake.sh" --project "$slug" ses_abc123 "selector recurring" --every daily 2>&1) \
  || fail "a recurring wake with a selector in config.local.sh failed: $out"
scrid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$scrid" ] || fail "no id for the config selector's recurring wake: $out"
scpenv="$sc/runs/$slug/wake/$scrid.env"; scpunit="$WS_WAKE_UNIT_DIR/ws-wake-$slug-$scrid.service"
grep -qx "WS_OPENCODE_BIN=$bin/opencode-alt" "$scpenv" 2>/dev/null \
  || fail "the recurring environment file does not carry config.local.sh's selector: $(cat "$scpenv" 2>/dev/null)"
grep -qx "EnvironmentFile=$scpenv" "$WS_WAKE_UNIT_DIR/ws-wake-$slug-$scrid.service" \
  || fail "the recurring unit does not read the selector's environment file: $(cat "$scpunit")"
grep -qF "$bin/opencode-alt" "$scpunit" && fail "the config selector value is in the recurring unit file"
# The same value in config.sh (not only config.local.sh) is exported too.
rm -f "$sc/config.local.sh"
printf '\nWS_OPENCODE_BIN=%s\n' "$bin/opencode-alt" >> "$sc/config.sh"
rm -f "$log/opencode-alt.args" "$log/setenv.selector"
: > "$log/systemd-run.args"
out=$(env -u WS_OPENCODE_BIN bash "$sc/scripts/wake.sh" --project "$slug" ses_abc123 "selector from config.sh" 2>&1) \
  || fail "a wake with a selector in config.sh failed: $out"
[ -s "$log/setenv.selector" ] \
  && awk -F '\t' -v v="$bin/opencode-alt" '$2 == v { found = 1 } END { exit !found }' "$log/setenv.selector" \
  || fail "config.sh's selector was not exported to systemd-run: $(cat "$log/setenv.selector" 2>/dev/null)"
[ -s "$log/opencode-alt.args" ] || fail "the one-shot fire from config.sh did not run the selected client"
echo "a selector in config.sh or config.local.sh reaches one-shot, backstop and recurring units ok"

# On 2.x the same message goes through the session API with OPENCODE_PASSWORD, and opencode run is not launched. The
# stand-in records the path, the JSON body and the Basic auth, so the case can check all three.
: > "$log/systemd-run.args"; rm -f "$log/opencode.args"; : > "$api_dir/main.log"
export WS_OPENCODE_LINE=2
main_url=$(api_url main)
out=$(env WS_WAKE_URL="$main_url" OPENCODE_PASSWORD=s3cret-2x "$WS/bin/ws" wake ses_abc123 "hello 2x" 2>&1) || fail "2.x wake exited non-zero"
[ ! -f "$log/opencode.args" ] || fail "the 2.x wake launched opencode run: $(cat "$log/opencode.args")"
[ "$(api_field main '.path')" = /api/session/ses_abc123/prompt ] || fail "2.x prompt path: $(cat "$api_dir/main.log")"
[ "$(api_field main '.body | fromjson | .text')" = "hello 2x" ] || fail "2.x prompt body: $(cat "$api_dir/main.log")"
[ "$(api_field main '.authorization')" = "Basic $(printf 'opencode:s3cret-2x' | base64)" ] || fail "2.x prompt auth: $(cat "$api_dir/main.log")"
grep -qx -- "--setenv=OPENCODE_PASSWORD" "$log/systemd-run.args" || fail "the 2.x password is not passed by name"
grep -q 's3cret-2x' "$log/systemd-run.args" && fail "the 2.x password is on systemd-run's command line"
grep -rq 's3cret-2x' "$runs" && fail "the 2.x password was written under runs/"
# OPENCODE_SERVER_PASSWORD is the name the help and docs use, and 2.x still reads it; it must reach the server too.
: > "$log/systemd-run.args"; rm -f "$log/opencode.args"; : > "$api_dir/main.log"
out=$(env WS_WAKE_URL="$main_url" OPENCODE_SERVER_PASSWORD=s3cret-2x-legacy "$WS/bin/ws" wake ses_abc123 "hello 2x legacy" 2>&1) || fail "2.x wake with OPENCODE_SERVER_PASSWORD exited non-zero"
[ ! -f "$log/opencode.args" ] || fail "the 2.x legacy wake launched opencode run: $(cat "$log/opencode.args")"
[ "$(api_field main '.body | fromjson | .text')" = "hello 2x legacy" ] || fail "2.x legacy prompt body: $(cat "$api_dir/main.log")"
[ "$(api_field main '.authorization')" = "Basic $(printf 'opencode:s3cret-2x-legacy' | base64)" ] || fail "2.x legacy prompt auth: $(cat "$api_dir/main.log")"
grep -qx -- "--setenv=OPENCODE_SERVER_PASSWORD" "$log/systemd-run.args" || fail "the 2.x legacy password is not passed by name"
grep -q 's3cret-2x-legacy' "$log/systemd-run.args" && fail "the 2.x legacy password is on systemd-run's command line"
grep -rq 's3cret-2x-legacy' "$runs" && fail "the 2.x legacy password was written under runs/"
# Nothing in the environment: the service's own state file is the source, and the value stays off every command line
# and out of runs/.
mkdir -p "$XDG_STATE_HOME/opencode"
service_url=$(api_url service)
printf '{"url":"%s","password":"svc-file-pw","pid":4243}\n' "$service_url" > "$XDG_STATE_HOME/opencode/service.json"
: > "$log/systemd-run.args"; : > "$api_dir/main.log"
out=$(env WS_WAKE_URL="$main_url" "$WS/bin/ws" wake ses_abc123 "from the service file" 2>&1) || fail "a 2.x wake with the service file exited non-zero: $out"
[ "$(api_field main '.authorization')" = "Basic $(printf 'opencode:svc-file-pw' | base64)" ] || fail "the state file password did not reach the server: $(cat "$api_dir/main.log")"
grep -qx -- "--setenv=OPENCODE_PASSWORD" "$log/systemd-run.args" || fail "the resolved password is not passed by name"
grep -q 'svc-file-pw' "$log/systemd-run.args" && fail "the resolved password is on systemd-run's command line"
grep -rq 'svc-file-pw' "$runs" && fail "the resolved password was written under runs/"
# An unreadable file: today's behaviour, one note, and the wake still goes out with no password.
rm -f "$XDG_STATE_HOME/opencode/service.json"; : > "$log/systemd-run.args"; : > "$api_dir/main.log"
out=$(env WS_WAKE_URL="$main_url" "$WS/bin/ws" wake ses_abc123 "no service file" 2>&1) || fail "a 2.x wake with no service file exited non-zero: $out"
grep -q 'service\.json' <<< "$out" || fail "no note for the absent service file: $out"
[ -z "$(api_field main '.authorization')" ] || fail "a password appeared with no service file: $(cat "$api_dir/main.log")"
echo "ws wake 2.x resolves the service password from its state file and falls back with one note ok"

# A fallback value (the copy a watchdog's unit carries) never shadows the state file: the file is read first, so a wake
# scheduled after a password change authenticates with the current value, not the older copy.
printf '{"url":"%s","password":"svc-current-pw","pid":4243}\n' "$service_url" > "$XDG_STATE_HOME/opencode/service.json"
: > "$api_dir/main.log"
out=$(env WS_WAKE_URL="$main_url" WS_WAKE_FALLBACK_PASSWORD=svc-arm-pw "$WS/bin/ws" wake ses_abc123 "file over fallback" 2>&1) || fail "a 2.x wake with a fallback exited non-zero: $out"
[ "$(api_field main '.authorization')" = "Basic $(printf 'opencode:svc-current-pw' | base64)" ] || fail "the fallback shadowed the state file: $(cat "$api_dir/main.log")"
# With the file gone, the fallback authenticates and no note says the wake has to be authenticated by hand.
rm -f "$XDG_STATE_HOME/opencode/service.json"; : > "$api_dir/main.log"
out=$(env WS_WAKE_URL="$main_url" WS_WAKE_FALLBACK_PASSWORD=svc-arm-pw "$WS/bin/ws" wake ses_abc123 "fallback only" 2>&1) || fail "a 2.x wake with only a fallback exited non-zero: $out"
[ "$(api_field main '.authorization')" = "Basic $(printf 'opencode:svc-arm-pw' | base64)" ] || fail "the fallback did not reach the server: $(cat "$api_dir/main.log")"
grep -q 'service\.json' <<< "$out" && fail "a wake with a fallback in hand warned about the missing file: $out"
grep -rq 'svc-current-pw\|svc-arm-pw' "$runs" && fail "a password was written under runs/"
echo "ws wake 2.x reads the state file before a fallback, and uses the fallback when it is unreadable ok"

# Any status other than 200 is a failed delivery: it keeps wake.failed and the FAILED line, and is not logged delivered.
: > "$log/systemd-run.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"; : > "$api_dir/refuse.log"
printf '500\n' > "$api_dir/refuse.status"
export WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=0
out=$(env WS_WAKE_URL="$(api_url refuse)" "$WS/bin/ws" wake ses_abc123 "refuse this" 2>&1) || fail "scheduling the refused wake failed: $out"
grep -q 'HTTP 500' "$runs/wake.failed" || fail "no HTTP status in wake.failed: $(cat "$runs/wake.failed" 2>/dev/null)"
grep -q 'refuse this' "$runs/wake.failed" || fail "the refused message is missing: $(cat "$runs/wake.failed" 2>/dev/null)"
grep -q 'FAILED' "$runs/wake.log" || fail "no FAILED line in wake.log"
grep -q ' delivered ' "$runs/wake.log" && fail "a refused prompt logged delivered"
[ -z "$(ls "$runs/wake" 2>/dev/null)" ] || fail "a refused one-shot left files: $(ls "$runs/wake")"
unset WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP
echo "a 2.x prompt that is not 200 keeps wake.failed and is not delivered ok"

# A client that refuses the endpoint keeps the old send behind WS_WAKE_SEND=run, with one note. The unit runs with a
# clean environment, so the fire takes the run path only because wake.sh forwards the selection by name.
: > "$log/opencode.args"; : > "$log/systemd-run.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
out=$(env WS_WAKE_URL="$main_url" WS_WAKE_SEND=run "$WS/bin/ws" wake ses_abc123 "the old way" 2>&1) || fail "WS_WAKE_SEND=run failed: $out"
grep -qx -- '--setenv=WS_WAKE_SEND' "$log/systemd-run.args" || fail "the one-shot unit does not forward WS_WAKE_SEND by name: $(cat "$log/systemd-run.args")"
grep -q 'WS_WAKE_SEND=run' "$log/systemd-run.args" && fail "WS_WAKE_SEND=run is on systemd-run's command line"
grep -qx 'run' "$log/opencode.args" || fail "WS_WAKE_SEND=run did not launch opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
grep -qx -- '--server' "$log/opencode.args" || fail "WS_WAKE_SEND=run did not use the 2.x --server form: $(cat "$log/opencode.args" 2>/dev/null)"
grep -q 'WS_WAKE_SEND=run' <<< "$out" || fail "no note for the run fallback: $out"
grep -q 'delivered' "$runs/wake.log" || fail "the run fallback did not deliver"
export WS_OPENCODE_LINE=1
echo "ws wake 2.x posts to the session API, and WS_WAKE_SEND=run keeps the old send with one note ok"

# A session whose tab record names it but is no longer live is one whose client is gone: the API send would create a
# question form nothing renders and the turn would wait on it. The run send's turn cannot ask, so its one-line
# decision ends it. Arm while the tab is still open, then create a dead record naming the session and fire: this is
# how it differs from a session that never had a tab at all. The first fire fails so the job survives for a second
# fire, as a backstop or a recurring job would: that second fire must still see the record and choose run.
export WS_OPENCODE_LINE=2
out=$(STANDIN_RUN=hold env WS_WAKE_URL="$main_url" "$WS/bin/ws" wake ses_deadt "closed tab" 2>&1) || fail "arming a wake to a closed tab failed: $out"
did=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$did" ] || fail "no id for the closed-tab wake: $out"
sleep 0.01 & deadpid=$!
wait "$deadpid" 2>/dev/null
mkdir -p "$runs/tabs"
printf 'Mon Jan  1 00:00:00 2001\n' > "$runs/tab.$deadpid"
printf 'ses_deadt\n' > "$runs/tabs/$deadpid.session"
export STANDIN_OC=down WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=60
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
"$WS/scripts/wake.sh" --project "$slug" fire "$did" || fail "a fire to a closed tab failed"
[ ! -s "$api_dir/main.log" ] || fail "a fire to a closed tab still posted to the session API: $(cat "$api_dir/main.log")"
grep -qx -- '--server' "$log/opencode.args" || fail "a fire to a closed tab did not use opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
grep -qx 'ses_deadt' "$log/opencode.args" || fail "the run send did not name the session: $(cat "$log/opencode.args" 2>/dev/null)"
[ -f "$runs/tab.$deadpid" ] || fail "the fire removed the tab record a later fire needs"
export STANDIN_OC=ok
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"
"$WS/scripts/wake.sh" --project "$slug" fire "$did" || fail "a second fire to a closed tab failed"
[ ! -s "$api_dir/main.log" ] || fail "a second fire to a closed tab posted to the session API: $(cat "$api_dir/main.log")"
grep -qx -- '--server' "$log/opencode.args" || fail "a second fire to a closed tab did not use opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
grep -q 'delivered to ses_deadt via run' "$runs/wake.log" || fail "wake.log does not name the run send: $(cat "$runs/wake.log" 2>/dev/null)"
unset STANDIN_OC WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP
rm -f "$runs/tab.$deadpid" "$runs/tabs/$deadpid.session"
echo "a wake whose session's tab record is dead goes through opencode run ok"

# A default-url job with no tab identity of its own, whose dead record names the session, must choose the run send:
# the record is the only signal that the tab closed, and the url resolution has to leave it usable.
printf '{"url":"%s","password":"pw"}\n' "$main_url" > "$XDG_STATE_HOME/opencode/service.json"
out=$(unset WS_WAKE_URL; STANDIN_RUN=hold "$WS/bin/ws" wake ses_defaultdead "closed tab default url" 2>&1) || fail "arming a default-url closed-tab wake failed: $out"
ddid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$ddid" ] || fail "no id for the default-url closed-tab wake: $out"
grep -qx 'url_source=default' "$runs/wake/$ddid.job" || fail "the case did not arm a default-url job: $(cat "$runs/wake/$ddid.job")"
sleep 0.01 & dead2=$!
wait "$dead2" 2>/dev/null
printf 'Mon Jan  1 00:00:00 2001\n' > "$runs/tab.$dead2"
printf 'ses_defaultdead\n' > "$runs/tabs/$dead2.session"
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
(unset WS_WAKE_URL; "$WS/scripts/wake.sh" --project "$slug" fire "$ddid") || fail "a default-url fire to a closed tab failed"
[ ! -s "$api_dir/main.log" ] || fail "a default-url fire to a closed tab posted to the session API: $(cat "$api_dir/main.log")"
grep -qx -- '--server' "$log/opencode.args" || fail "a default-url fire to a closed tab did not use opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
grep -qx 'ses_defaultdead' "$log/opencode.args" || fail "the default-url run send did not name the session"
rm -f "$runs/tab.$dead2" "$runs/tabs/$dead2.session" "$runs/wake/$ddid.job" "$runs/wake/$ddid.msg"
echo "a default-url fire with a dead record naming the session uses the run send ok"

# A tab that exits cleanly removes both tab.<pid> and tabs/<pid>.session, so the ordinary "the tab closed" state leaves
# no record naming the session. The arming shell's WS_TAB_PID is the only identity left: the job records its pid (and
# its start time when ps can still read it), and a fire that finds that pid gone uses the run send instead of posting
# to an API no tab is listening to. The arm here names a pid that is already gone (the test's own short-lived child),
# so no record names the session.
export WS_OPENCODE_LINE=2
sleep 0.01 & gone_pid=$!
wait "$gone_pid" 2>/dev/null
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
out=$(env WS_WAKE_URL="$main_url" WS_TAB_PID="$gone_pid" "$WS/bin/ws" wake ses_gonetab "clean exit" 2>&1) \
  || fail "arming a wake from a gone tab failed: $out"
[ ! -s "$api_dir/main.log" ] || fail "a wake armed from a gone tab posted to the session API: $(cat "$api_dir/main.log")"
grep -qx -- '--server' "$log/opencode.args" || fail "a wake armed from a gone tab did not use opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
grep -qx 'ses_gonetab' "$log/opencode.args" || fail "the run send did not name the session: $(cat "$log/opencode.args" 2>/dev/null)"
grep -q 'delivered to ses_gonetab via run' "$runs/wake.log" || fail "wake.log does not name the run send: $(cat "$runs/wake.log" 2>/dev/null)"
echo "a wake armed from a tab whose pid is gone and that left no record goes through opencode run ok"

# A stand-in tab needs only WS_TAB_PID, with no tabs/<pid>.session record: the job keeps the arming tab's pid and
# start time, and a fire after that tab exits must not mistake a reused pid for the same one. Arm from a live pid
# whose start time ps can read, stop it, then fire: the run send is used.
sleep 30 & live_pid=$!
live_started=$(ps -o lstart= -p "$live_pid" 2>/dev/null | sed 's/^ *//;s/  */ /g')
[ -n "$live_started" ] || fail "ps printed no start time for the arming tab fixture"
[ ! -e "$runs/tabs/$live_pid.session" ] || fail "the stand-in tab fixture already has a session record"
out=$(STANDIN_RUN=hold env WS_WAKE_URL="$main_url" WS_TAB_PID="$live_pid" "$WS/bin/ws" wake ses_exittab "tab exits" 2>&1) \
  || fail "arming a wake from a live tab failed: $out"
xid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$xid" ] || fail "no id for the live-tab wake: $out"
grep -qx "tab_pid=$live_pid" "$runs/wake/$xid.job" || fail "the job did not record the arming tab's pid: $(cat "$runs/wake/$xid.job")"
grep -qx "tab_started=$live_started" "$runs/wake/$xid.job" || fail "the job did not record the arming tab's start time: $(cat "$runs/wake/$xid.job")"
kill "$live_pid" 2>/dev/null; wait "$live_pid" 2>/dev/null
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
"$WS/scripts/wake.sh" --project "$slug" fire "$xid" || fail "a fire after the arming tab exited failed"
[ ! -s "$api_dir/main.log" ] || fail "a fire after the arming tab exited posted to the session API: $(cat "$api_dir/main.log")"
grep -qx -- '--server' "$log/opencode.args" || fail "a fire after the arming tab exited did not use opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
echo "a job armed from a tab with only WS_TAB_PID and no record goes through opencode run after it exits ok"

# A tab on the 2.x shared-service fallback gets its identity from its own shell, and its record_tab entry remains after
# the tab exits; the cold-start plugin runs in the detached service, whose cwd is the user home, so no tabs/<pid>.session
# names the session. Arm from a live tab that has that record, leave the stale record, stop the tab, then fire: the
# job's pid and start time are enough to know it closed, so the run send is used.
sleep 30 & shared_pid=$!
shared_started=$(ps -o lstart= -p "$shared_pid" 2>/dev/null | sed 's/^ *//;s/  */ /g')
[ -n "$shared_started" ] || fail "ps printed no start time for the shared-service tab fixture"
printf '%s\n' "$shared_started" > "$runs/tab.$shared_pid"
[ ! -e "$runs/tabs/$shared_pid.session" ] || fail "the shared-service tab fixture already has a session record"
out=$(STANDIN_RUN=hold env WS_WAKE_URL="$main_url" WS_TAB_PID="$shared_pid" "$WS/bin/ws" wake ses_sharedtab "shared tab exits" 2>&1) \
  || fail "arming a wake from a shared-service tab failed: $out"
shid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$shid" ] || fail "no id for the shared-service tab wake: $out"
grep -qx "tab_pid=$shared_pid" "$runs/wake/$shid.job" || fail "the job did not record the shared-service tab's pid: $(cat "$runs/wake/$shid.job")"
grep -qx "tab_started=$shared_started" "$runs/wake/$shid.job" || fail "the job did not record the shared-service tab's start time: $(cat "$runs/wake/$shid.job")"
kill "$shared_pid" 2>/dev/null; wait "$shared_pid" 2>/dev/null
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
"$WS/scripts/wake.sh" --project "$slug" fire "$shid" || fail "a fire after the shared-service tab exited failed"
[ ! -s "$api_dir/main.log" ] || fail "a fire after the shared-service tab exited posted to the session API: $(cat "$api_dir/main.log")"
grep -qx -- '--server' "$log/opencode.args" || fail "a fire after the shared-service tab exited did not use opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
grep -qx 'ses_sharedtab' "$log/opencode.args" || fail "the run send did not name the shared-service tab's session: $(cat "$log/opencode.args" 2>/dev/null)"
rm -f "$runs/tab.$shared_pid"
echo "a wake armed from a shared-service tab whose record is stale and has no session mapping goes through opencode run ok"

# The tab records can live under WS_TAB_RUNS_ROOT while the session file is written there too. A dead record that
# names the session in that scratch root must choose the run send: a fire that reads the session file from runs/
# instead finds no record and keeps the API send.
export WS_OPENCODE_LINE=2
scratch_tabs=$(mktemp -d)
mkdir -p "$scratch_tabs/$slug"
sleep 0.01 & root_pid=$!
wait "$root_pid" 2>/dev/null
printf 'Mon Jan  1 00:00:00 2001\n' > "$scratch_tabs/$slug/tab.$root_pid"
mkdir -p "$scratch_tabs/$slug/tabs"
printf 'ses_root\n' > "$scratch_tabs/$slug/tabs/$root_pid.session"
rid="20261117T000000Z-root"
printf 'session=ses_root\nurl=%s\nurl_source=explicit\nwhen=now\nchain=false\n' "$main_url" > "$runs/wake/$rid.job"
printf '%s' "scratch root" > "$runs/wake/$rid.msg"
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
export STANDIN_OC=ok WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=0
env WS_TAB_RUNS_ROOT="$scratch_tabs" "$WS/scripts/wake.sh" --project "$slug" fire "$rid" \
  || fail "firing a wake whose records live under WS_TAB_RUNS_ROOT failed"
[ ! -s "$api_dir/main.log" ] || fail "a wake with a dead record under WS_TAB_RUNS_ROOT posted to the session API: $(cat "$api_dir/main.log")"
grep -qx -- '--server' "$log/opencode.args" || fail "a dead record under WS_TAB_RUNS_ROOT did not use opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
grep -qx 'ses_root' "$log/opencode.args" || fail "the run send did not name the scratch-root session: $(cat "$log/opencode.args" 2>/dev/null)"
unset STANDIN_OC WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP
rm -rf "$scratch_tabs"
echo "a wake reads the session file from the same WS_TAB_RUNS_ROOT as the tab record ok"

# A job written before the job file held the identity has only WS_TAB_PID in its unit environment. wake_url prunes a
# dead tab.<pid> while resolving the default url, so the fire must read that pid and its start time before the prune;
# otherwise the dead record is gone by the time fire_send looks and the API send survives.
export WS_OPENCODE_LINE=2
rm -f "$runs/oc.password" "$runs/oc.port"
printf '{"url":"%s","password":"pw"}\n' "$main_url" > "$XDG_STATE_HOME/opencode/service.json"
sleep 0.01 & old_pid=$!
wait "$old_pid" 2>/dev/null
mkdir -p "$runs/tabs"
printf 'Mon Jan  1 00:00:00 2001\n' > "$runs/tab.$old_pid"
printf 'ses_oldshape\n' > "$runs/tabs/$old_pid.session"
oid="20261117T000000Z-oldshape"
printf 'session=ses_oldshape\nurl=%s\nurl_source=default\nwhen=now\nchain=false\n' "$main_url" > "$runs/wake/$oid.job"
printf '%s' "old shape" > "$runs/wake/$oid.msg"
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
export STANDIN_OC=ok WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=0
env WS_TAB_PID="$old_pid" "$WS/scripts/wake.sh" --project "$slug" fire "$oid" || fail "firing an old-shape job failed"
[ ! -s "$api_dir/main.log" ] || fail "an old-shape job with a closed tab posted to the session API: $(cat "$api_dir/main.log")"
grep -qx -- '--server' "$log/opencode.args" || fail "an old-shape job with a closed tab did not use opencode run: $(cat "$log/opencode.args" 2>/dev/null)"
grep -qx 'ses_oldshape' "$log/opencode.args" || fail "the run send did not name the old-shape session: $(cat "$log/opencode.args" 2>/dev/null)"
[ ! -e "$runs/tab.$old_pid" ] || fail "the fire did not prune the dead tab record it read first"
unset STANDIN_OC WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP
rm -f "$runs/tab.$old_pid" "$runs/tabs/$old_pid.session" "$XDG_STATE_HOME/opencode/service.json"
echo "an old-shape job reads WS_TAB_PID before wake_url prunes its dead record and goes through opencode run ok"

# The same session id with a live tab record still posts to the API: the tab renders a question the turn asks.
out=$(STANDIN_RUN=hold env WS_WAKE_URL="$main_url" "$WS/bin/ws" wake ses_livetab "open tab" 2>&1) || fail "arming a wake to an open tab failed: $out"
lid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$lid" ] || fail "no id for the open-tab wake: $out"
tabpid=$$
tabstarted=$(ps -o lstart= -p "$tabpid" 2>/dev/null | sed 's/^ *//;s/  */ /g')
printf '%s\n' "$tabstarted" > "$runs/tab.$tabpid"
printf 'ses_livetab\n' > "$runs/tabs/$tabpid.session"
: > "$api_dir/main.log"; rm -f "$log/opencode.args"; : > "$runs/wake.log"; rm -f "$runs/wake.failed"
"$WS/scripts/wake.sh" --project "$slug" fire "$lid" || fail "a fire to an open tab failed"
[ "$(api_field main '.path')" = /api/session/ses_livetab/prompt ] || fail "a fire to an open tab did not post to the session API: $(cat "$api_dir/main.log" 2>/dev/null)"
[ ! -f "$log/opencode.args" ] || fail "a fire to an open tab launched opencode run: $(cat "$log/opencode.args")"
grep -q 'delivered to ses_livetab via api' "$runs/wake.log" || fail "wake.log does not name the API send: $(cat "$runs/wake.log" 2>/dev/null)"
rm -f "$runs/tab.$tabpid" "$runs/tabs/$tabpid.session"
export WS_OPENCODE_LINE=1
echo "a wake whose session's tab record is live still posts to the session API ok"

# A later time is one calendar timer in UTC; list shows it; a cancel stops both units, and a late firing sends nothing.
: > "$log/systemd-run.args"; rm -f "$log/opencode.args"; touch "$log/active"
export STANDIN_RUN=hold
out=$(ws wake ses_abc123 "at a time" --at "tomorrow 09:00" 2>&1) || fail "wake --at"
want=$(date -u -d "@$(date -d "tomorrow 09:00" +%s)" '+%Y-%m-%d %H:%M:%S UTC')
grep -qx -- "--on-calendar=$want" "$log/systemd-run.args" || fail "no calendar timer for $want: $(cat "$log/systemd-run.args")"
out=$(ws wake list 2>&1); id=$(grep -oE '^[0-9]{8}T[0-9]{6}Z-[0-9]+' <<< "$out" | head -1)
[ -n "$id" ] && grep -q "ses_abc123" <<< "$out" && grep -q "scheduled" <<< "$out" && grep -q "at a time" <<< "$out" || fail "wake list"
out=$(ws wake cancel "$id" 2>&1) || fail "wake cancel"
grep -q -- "stop ws-wake-$slug-$id.timer ws-wake-$slug-$id.service" "$log/systemctl.args" || fail "cancel did not stop the units: $(cat "$log/systemctl.args")"
[ ! -f "$runs/wake/$id.job" ] || fail "cancel left the job"
out=$("$WS/scripts/wake.sh" --project "$slug" fire "$id" 2>&1) || fail "a late firing of a cancelled wake failed"
[ ! -f "$log/opencode.args" ] || fail "a cancelled wake was sent"
out=$(ws wake list 2>&1); grep -q 'no wake pending' <<< "$out" || fail "list after cancel"
out=$(ws wake cancel "$id" 2>&1) && fail "a second cancel passed"
echo "ws wake --at, list and cancel ok"

# A recurring wake writes persistent units under WS_WAKE_UNIT_DIR and enables the timer;
# list shows its calendar spec, next run and end date.
: > "$log/systemctl.args"
out=$(ws wake ses_abc123 "daily report" --every daily --until 2026-11-10 2>&1) || fail "wake --every: $out"
rid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$rid" ] || fail "no id for a recurring wake: $out"
rtimer="$WS_WAKE_UNIT_DIR/ws-wake-$slug-$rid.timer"; rservice="$WS_WAKE_UNIT_DIR/ws-wake-$slug-$rid.service"
grep -qx 'OnCalendar=daily' "$rtimer" || fail "no OnCalendar=daily in the timer"
grep -qx 'Persistent=false' "$rtimer" || fail "the timer does not opt out of Persistent"
grep -q "fire $rid" "$rservice" || fail "the service does not fire the job: $(cat "$rservice")"
grep -q -- "daemon-reload" "$log/systemctl.args" || fail "no daemon-reload: $(cat "$log/systemctl.args")"
grep -q -- "enable --now ws-wake-$slug-$rid.timer" "$log/systemctl.args" || fail "the timer is not enabled"
echo "ws wake --every writes both unit files and enables the timer ok"
# A persistent unit cannot take --setenv: it reads the same 0600 environment file as the passwords, so the selector
# survives a reboot and is not in the unit file.
rm -f "$log/opencode-alt.args"
out=$(WS_OPENCODE_BIN="$bin/opencode-alt" ws wake ses_abc123 "selector recurring" --every daily 2>&1) || fail "a recurring wake with WS_OPENCODE_BIN failed: $out"
srid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$srid" ] || fail "no id for the selector wake: $out"
senv="$runs/wake/$srid.env"; sunit="$WS_WAKE_UNIT_DIR/ws-wake-$slug-$srid.service"
grep -qx "WS_OPENCODE_BIN=$bin/opencode-alt" "$senv" 2>/dev/null || fail "the recurring environment file does not carry WS_OPENCODE_BIN: $(cat "$senv" 2>/dev/null)"
grep -qx "EnvironmentFile=$senv" "$sunit" || fail "the recurring unit does not read the selector's environment file: $(cat "$sunit")"
grep -qF "$bin/opencode-alt" "$sunit" && fail "the selector value is in the unit file"
WS_OPENCODE_BIN="$bin/opencode-alt" "$WS/scripts/wake.sh" --project "$slug" fire "$srid" || fail "a recurring fire with WS_OPENCODE_BIN failed"
[ -s "$log/opencode-alt.args" ] || fail "the recurring fire did not run the client WS_OPENCODE_BIN names"
ws wake cancel "$srid" >/dev/null 2>&1 || fail "cancel the selector wake"
echo "a recurring wake carries WS_OPENCODE_BIN in its environment file and fires that client ok"
unset WS_OPENCODE_BIN
out=$(ws wake list 2>&1)
grep -q 'every daily' <<< "$out" || fail "list does not show the spec: $out"
grep -q '2026-11-04' <<< "$out" || fail "list does not show the next run: $out"
grep -q 'until 2026-11-10' <<< "$out" || fail "list does not show the end date: $out"
echo "ws wake list shows a recurring wake's spec, next run and end date ok"

# A bad calendar spec is refused with systemd-analyze's error before any file is written.
: > "$log/systemctl.args"
units_before=$(ls "$WS_WAKE_UNIT_DIR"); jobs_before=$(ls "$runs/wake" 2>/dev/null)
out=$(ws wake ses_abc123 "bad" --every 'bogus spec' 2>&1) && fail "accepted a bad calendar spec"
grep -q "Failed to parse calendar specification 'bogus spec'" <<< "$out" || fail "the refusal loses systemd-analyze's error: $out"
[ "$(ls "$WS_WAKE_UNIT_DIR")" = "$units_before" ] || fail "a bad spec wrote units"
[ "$(ls "$runs/wake" 2>/dev/null)" = "$jobs_before" ] || fail "a bad spec left a job"
grep -q 'enable' "$log/systemctl.args" && fail "a bad spec reached systemctl"
echo "ws wake --every refuses a bad spec and writes nothing ok"

# Cancel disables and deletes both unit files.
ws wake cancel "$rid" >/dev/null 2>&1 || fail "cancel a recurring wake"
[ ! -e "$rtimer" ] || fail "cancel left the timer file"
[ ! -e "$rservice" ] || fail "cancel left the service file"
[ ! -e "$runs/wake/$rid.job" ] || fail "cancel left the job"
echo "ws wake cancel removes a recurring timer and its unit files ok"

# A recurring wake with a password keeps it in a 0600 environment file the unit reads with EnvironmentFile=, so the
# timer still works after a reboot; the value is in no unit file, no systemd-run argument and no log.
: > "$log/systemctl.args"
out=$(OPENCODE_SERVER_PASSWORD=s3cret-rec ws wake ses_abc123 "pass" --every daily 2>&1) || fail "a recurring wake with a password failed: $out"
pid_id=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$pid_id" ] || fail "no id for the password wake: $out"
penv="$runs/wake/$pid_id.env"; punit="$WS_WAKE_UNIT_DIR/ws-wake-$slug-$pid_id.service"
[ -f "$penv" ] || fail "no environment file for a recurring wake with a password"
[ "$(stat -c %a "$penv")" = 600 ] || fail "the environment file is not 0600: $(stat -c %a "$penv")"
grep -qx 'OPENCODE_SERVER_PASSWORD=s3cret-rec' "$penv" || fail "the environment file does not hold the password: $(cat "$penv")"
grep -qx "EnvironmentFile=$penv" "$punit" || fail "the service does not read the environment file: $(cat "$punit")"
grep -q 'PassEnvironment' "$punit" && fail "the service still depends on the user manager's memory"
grep -q 's3cret-rec' "$punit" && fail "the password is in the unit file"
grep -q 's3cret-rec' "$log/systemctl.args" && fail "the password reached systemctl"
out=$(ws wake cancel "$pid_id" 2>&1) || fail "cancel a password wake"
[ -e "$penv" ] && fail "cancel left the environment file"
echo "ws wake --every keeps its password in a 0600 environment file the unit reads ok"

# A recurring unit starts with no arming-shell environment, so a send selection set here reaches its fires only through
# the 0600 environment file, beside the passwords and never on the unit's command line.
: > "$log/systemctl.args"
out=$(WS_WAKE_SEND=run ws wake ses_abc123 "send the old way every day" --every daily 2>&1) || fail "a recurring wake with WS_WAKE_SEND failed: $out"
send_id=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$send_id" ] || fail "no id for the recurring WS_WAKE_SEND wake: $out"
send_env="$runs/wake/$send_id.env"; send_unit="$WS_WAKE_UNIT_DIR/ws-wake-$slug-$send_id.service"
grep -qx 'WS_WAKE_SEND=run' "$send_env" 2>/dev/null || fail "the recurring environment file does not carry WS_WAKE_SEND: $(cat "$send_env" 2>/dev/null)"
grep -qx "EnvironmentFile=$send_env" "$send_unit" || fail "the service does not read the send selection's environment file: $(cat "$send_unit")"
grep -q 'WS_WAKE_SEND=run' "$send_unit" && fail "WS_WAKE_SEND=run is in the unit file"
ws wake cancel "$send_id" >/dev/null 2>&1 || fail "cancel the WS_WAKE_SEND wake"
[ -e "$send_env" ] && fail "cancel left the WS_WAKE_SEND environment file"
echo "a recurring wake carries WS_WAKE_SEND in its environment file ok"

# A value systemd would re-read differently is refused before a unit is written: the timer would otherwise start and
# fail to authenticate on every fire, with nothing in the log to say why. A backslash, a quote, a leading '#' and
# whitespace are the characters that change meaning in an EnvironmentFile; a plain value still schedules.
: > "$log/systemctl.args"
for bad in 'a\b' 'a"b' "a'b" '#leading' ' leading' 'trailing '; do
  out=$(OPENCODE_SERVER_PASSWORD="$bad" ws wake ses_abc123 "mangled" --every daily 2>&1) && fail "accepted a password systemd would mangle: $bad"
  grep -q 'nothing is scheduled' <<< "$out" || fail "no refusal reason for '$bad': $out"
  grep -q 'OPENCODE_SERVER_PASSWORD' <<< "$out" || fail "the refusal does not name the variable: $out"
done
[ -s "$log/systemctl.args" ] && fail "a refused recurring wake reached systemctl: $(cat "$log/systemctl.args")"
[ -z "$(ls "$runs/wake"/*.env 2>/dev/null)" ] || fail "a refused recurring wake left an environment file"
out=$(OPENCODE_SERVER_PASSWORD='plain-value-9x' ws wake ses_abc123 "plain" --every daily 2>&1) || fail "a plain password was refused: $out"
nid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -f "$runs/wake/$nid.env" ] || fail "a plain password wrote no environment file: $out"
ws wake cancel "$nid" >/dev/null 2>&1 || fail "cancel a plain password wake"
echo "a recurring wake refuses a value a systemd EnvironmentFile would mangle, and keeps a plain one ok"

# A fire past --until ends the job, removes its units and its password file, and logs it without sending the message.
: > "$log/opencode.args"
out=$(OPENCODE_SERVER_PASSWORD=s3cret-end ws wake ses_abc123 "stop after" --every daily --until "$(date -d yesterday +%F)" 2>&1) || fail "wake --until: $out"
eid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
etimer="$WS_WAKE_UNIT_DIR/ws-wake-$slug-$eid.timer"; eservice="$WS_WAKE_UNIT_DIR/ws-wake-$slug-$eid.service"
[ -f "$runs/wake/$eid.env" ] || fail "the ended wake's password file was never written"
"$WS/scripts/wake.sh" --project "$slug" fire "$eid" || fail "fire past --until"
[ ! -e "$runs/wake/$eid.job" ] || fail "an ended job remains"
[ ! -e "$runs/wake/$eid.env" ] || fail "an ended wake keeps its password file"
[ ! -e "$etimer" ] || fail "an ended wake keeps its timer file"
[ ! -e "$eservice" ] || fail "an ended wake keeps its service file"
grep -q "$eid ended" "$runs/wake.log" || fail "no end line in wake.log"
[ ! -s "$log/opencode.args" ] || fail "an ended wake was still sent"
echo "a recurring fire past --until removes the job, its password file and logs the end ok"

# Refused before anything is scheduled.
: > "$log/systemd-run.args"
for args in 'nosuch hello' 'ses_abc123 hello --at 2001-01-01' 'ses_abc123 hello --at not-a-time' \
  'ses_abc123 hello --when-chain-stops' 'ses_abc123 hello --at tomorrow --when-chain-stops' 'ses_abc123 hello --url ftp://x'; do
  # shellcheck disable=SC2086  # each case is its words
  out=$(ws wake $args 2>&1) && fail "accepted: $args"
done
out=$(ws wake ses_abc123 "" 2>&1) && fail "accepted an empty message"
[ ! -s "$log/systemd-run.args" ] || fail "a refused wake reached systemd-run"
out=$(STANDIN_RUN=refuse ws wake ses_abc123 "hello" 2>&1) && fail "a refused timer passed"
[ -z "$(ls "$runs/wake" 2>/dev/null)" ] || fail "a refused timer left a job"
echo "ws wake refuses a bad session, time, chain or url ok"
unset STANDIN_RUN

# --allow-orphan is accepted before --session and between it and the message. The leading case used to shift only one
# flag, so the first order read --session as the session; the second read --allow-orphan as the message.
out=$(env STANDIN_RUN=hold WS_WAKE_URL="$main_url" "$WS/bin/ws" wake --allow-orphan --session ses_order1 "leading flag" 2>&1) \
  || fail "ws wake --allow-orphan --session: $out"
grep -q '^wake ' <<< "$out" || fail "the leading --allow-orphan order did not arm: $out"
out=$(env STANDIN_RUN=hold WS_WAKE_URL="$main_url" "$WS/bin/ws" wake --session ses_order2 --allow-orphan "between flags" 2>&1) \
  || fail "ws wake --session --allow-orphan: $out"
grep -q '^wake ' <<< "$out" || fail "the --allow-orphan between session and message did not arm: $out"
for order_job in "$runs"/wake/*.job; do
  [ -f "$order_job" ] || continue
  rm -f "$order_job" "${order_job%.job}.msg"
done
echo "ws wake accepts --allow-orphan before and after the session flag ok"

# An unreachable server: the message is kept in wake.failed and cold start says so, until it is cleared.
export STANDIN_OC=down WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=0
out=$(ws wake ses_abc123 $'keep this\nmessage' 2>&1) || fail "scheduling failed"
grep -q 'ses_abc123.*Session not found.*keep this message' "$runs/wake.failed" || fail "wake.failed: $(cat "$runs/wake.failed" 2>/dev/null)"
[ -z "$(ls "$runs/wake" 2>/dev/null)" ] || fail "a failed wake left files"
out=$("$WS/scripts/cold-start.sh" --brief "$slug" 2>&1)
grep -q 'WAKE FAILED: 1 undelivered.*ses_abc123.*keep this message' <<< "$out" || fail "no cold-start line"
out=$(ws wake failed 2>&1); grep -q 'keep this message' <<< "$out" || fail "ws wake failed"
out=$(ws wake failed --clear 2>&1) || fail "clear"
[ ! -f "$runs/wake.failed" ] || fail "--clear left wake.failed"
out=$("$WS/scripts/cold-start.sh" --brief "$slug" 2>&1)
grep -q 'WAKE FAILED' <<< "$out" && fail "cold start still shows a cleared failure"
echo "an unreachable server leaves wake.failed and a cold-start line ok"
unset WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP

# A detached client stores the message but starts no turn: that is undelivered, not delivered. It is named by
# ws wake failed and cold start, and a later delivery of the same message clears the record.
export STANDIN_OC=detached WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=0
: > "$runs/wake.log"; rm -f "$runs/wake.failed" "$log/oc.calls"
out=$(ws wake ses_abc123 $'detached\nmessage' 2>&1) || fail "a detached wake exited non-zero: $out"
grep -q 'client detached' "$runs/wake.failed" || fail "no detached reason in wake.failed: $(cat "$runs/wake.failed" 2>/dev/null)"
grep -q 'detached message' "$runs/wake.failed" || fail "the detached message is missing: $(cat "$runs/wake.failed" 2>/dev/null)"
grep -q 'undelivered: client detached' "$runs/wake.log" || fail "no undelivered line in wake.log: $(tail -n 2 "$runs/wake.log")"
grep -q ' delivered to ' "$runs/wake.log" && fail "a detached wake also logged delivered: $(tail -n 2 "$runs/wake.log")"
[ "$(wc -l < "$log/oc.calls")" = 1 ] || fail "a detached wake retried: $(wc -l < "$log/oc.calls") calls"
out=$(ws wake failed 2>&1); grep -q 'detached message' <<< "$out" || fail "ws wake failed does not list it: $out"
grep -q 'resend: ws wake ses_abc123 --allow-orphan' <<< "$out" \
  || fail "ws wake failed names no re-send command carrying --allow-orphan: $out"
out=$("$WS/scripts/cold-start.sh" --brief "$slug" 2>&1)
grep -q 'WAKE FAILED: 1 undelivered' <<< "$out" || fail "cold start does not name the detached record: $out"
grep -q 'runs/' <<< "$out" && grep -q 'wake.failed' <<< "$out" || fail "cold start does not name the file: $out"
# A later successful delivery of the same message clears the record.
export STANDIN_OC=ok
out=$(ws wake ses_abc123 $'detached\nmessage' 2>&1) || fail "the re-send failed: $out"
[ ! -f "$runs/wake.failed" ] || fail "a successful re-send left wake.failed: $(cat "$runs/wake.failed" 2>/dev/null)"
grep -q 'delivered to ses_abc123' "$runs/wake.log" || fail "the re-send was not delivered"
echo "a detached wake is undelivered, named, and cleared by a later delivery of the same message ok"

# A message carrying a backslash is cleared by the re-send too: a bg watch wake puts a user regex into its message
# (`bg <name> matched '<regex>': ...`), and a comparison that lets awk process escapes would never match it.
export STANDIN_OC=detached
: > "$runs/wake.log"; rm -f "$runs/wake.failed"
out=$(ws wake ses_abc123 "bg foo matched 'ERROR\\t': line" 2>&1) || fail "a backslash wake exited non-zero: $out"
grep -q 'client detached' "$runs/wake.failed" || fail "a detached backslash message was not recorded: $(cat "$runs/wake.failed" 2>/dev/null)"
grep -qF "matched 'ERROR\\t'" "$runs/wake.failed" || fail "the record lost the backslash: $(cat "$runs/wake.failed" 2>/dev/null)"
export STANDIN_OC=ok
out=$(ws wake ses_abc123 "bg foo matched 'ERROR\\t': line" 2>&1) || fail "the re-send failed: $out"
[ ! -f "$runs/wake.failed" ] || fail "a re-sent backslash message left wake.failed: $(cat "$runs/wake.failed" 2>/dev/null)"
echo "a message carrying a backslash is cleared by a later delivery of the same message ok"

# A text part with no step is the same outcome even when the client says nothing about being detached.
export STANDIN_OC=note
: > "$runs/wake.log"; rm -f "$runs/wake.failed"
out=$(ws wake ses_abc123 "noted only" 2>&1) || fail "a note-only wake exited non-zero: $out"
grep -q 'client detached' "$runs/wake.failed" || fail "a note-only output was not recorded as detached: $(cat "$runs/wake.failed" 2>/dev/null)"
unset STANDIN_OC WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP
echo "a text part with no step counts as a detached delivery ok"

# --clear removes a detached record and names the command that re-sends it.
export STANDIN_OC=detached
out=$(ws wake ses_abc123 "clear this" 2>&1) || fail "a detached wake failed to record: $out"
[ -s "$runs/wake.failed" ] || fail "no record to clear"
out=$(ws wake failed --clear 2>&1) || fail "clear"
[ ! -f "$runs/wake.failed" ] || fail "--clear left wake.failed"
grep -q 'ws wake <session>' <<< "$out" || fail "--clear does not name the re-send command: $out"
unset STANDIN_OC
echo "ws wake failed --clear removes a detached record and names the re-send command ok"

# A server down for the first attempt and healthy after: the wake retries and lands, nothing failed.
: > "$log/opencode.args"; rm -f "$log/oc.count" "$runs/wake.failed"
export STANDIN_OC=flaky WS_WAKE_ATTEMPTS=3 WS_WAKE_BACKSTOP=0
out=$(ws wake ses_abc123 "second time lucky" 2>&1) || fail "a flaky server failed the wake: $out"
sleep 1
[ "$(cat "$log/oc.count" 2>/dev/null)" = 2 ] || fail "the wake was not retried: $(cat "$log/oc.count" 2>/dev/null) calls"
grep -q 'attempt 1 failed' "$runs/wake.log" || fail "no retry line in wake.log"
[ ! -f "$runs/wake.failed" ] || fail "a delivered retry left wake.failed"
echo "a wake retries a transient server failure and lands ok"

# A failure that outlasts the attempts schedules one backstop and keeps the job, rather than giving up. The backstop is
# a unit too: the send selection reaches it by name, so a missing forward fails here as it does for the first fire.
: > "$log/systemd-run.args"; rm -f "$runs/wake.failed"
export STANDIN_OC=down WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=60 WS_WAKE_SEND=run
out=$(ws wake ses_abc123 "backstop later" 2>&1) || fail "scheduling failed: $out"
grep -q -- '--on-active=60s' "$log/systemd-run.args" || fail "no backstop timer: $(cat "$log/systemd-run.args")"
grep -q -- '-backstop' "$log/systemd-run.args" || fail "the backstop unit is not named"
sed -n '/^--unit=.*-backstop$/,$p' "$log/systemd-run.args" | grep -qx -- '--setenv=WS_WAKE_SEND' \
  || fail "the backstop unit does not forward WS_WAKE_SEND by name: $(cat "$log/systemd-run.args")"
sed -n '/^--unit=.*-backstop$/,$p' "$log/systemd-run.args" | grep -q 'WS_WAKE_SEND=run' \
  && fail "WS_WAKE_SEND=run is on the backstop's command line"
grep -q 'backstop in 60s' "$runs/wake.log" || fail "no backstop line in wake.log"
[ -f "$runs/wake.failed" ] && fail "a backstop was scheduled but wake.failed was written too"
bid=$(basename "$(ls "$runs"/wake/*.job)" .job)
ws wake cancel "$bid" >/dev/null 2>&1 || fail "cancel the backstop wake"
unset STANDIN_OC WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP WS_WAKE_SEND
echo "a lasting failure schedules a backstop instead of giving up ok"

# A provider error after the message was created counts as delivered: retrying would duplicate the message.
: > "$log/oc.calls"; rm -f "$runs/wake.failed"
export STANDIN_OC=apierror WS_WAKE_ATTEMPTS=3 WS_WAKE_BACKSTOP=0
out=$(ws wake ses_abc123 "provider down" 2>&1) || fail "a provider error failed the wake: $out"
sleep 1
[ "$(wc -l < "$log/oc.calls")" = 1 ] || fail "a provider error was retried: $(wc -l < "$log/oc.calls") calls"
[ ! -f "$runs/wake.failed" ] || fail "a delivered message with a provider error left wake.failed"
grep -q 'delivered' "$runs/wake.log" || fail "no delivered line after a provider error"
unset STANDIN_OC WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP
echo "a provider error after delivery is not retried ok"

# No sign of the message reaching the session within the limit is a failure, not a hang.
export STANDIN_OC=silent WS_WAKE_TIMEOUT=2
out=$(ws wake ses_abc123 "nobody home" 2>&1) || fail "scheduling failed"
grep -q 'no reply in 2 s.*nobody home' "$runs/wake.failed" || fail "timeout: $(cat "$runs/wake.failed" 2>/dev/null)"
rm -f "$runs/wake.failed"; unset WS_WAKE_TIMEOUT
echo "a server that never answers fails at the limit ok"
unset STANDIN_OC

# A timer that vanished (a reboot drops transient units) is named, not silently pending.
STANDIN_RUN=hold ws wake ses_abc123 "after the reboot" --at "tomorrow 09:00" >/dev/null 2>&1
rm -f "$log/active"
out=$(ws wake list 2>&1); grep -q 'LOST' <<< "$out" || fail "list does not name a lost wake"
out=$("$WS/scripts/cold-start.sh" --brief "$slug" 2>&1)
grep -q 'WAKE LOST.*after the reboot' <<< "$out" || fail "no cold-start line for a lost wake"
ws wake cancel "$(basename "$(ls "$runs"/wake/*.job)" .job)" >/dev/null 2>&1 || fail "cancel of a lost wake"
echo "a wake whose timer is gone shows as lost ok"

# --when-chain-stops holds the message until the chain is gone, then adds its status.
export WS_CHAIN_POLL=1
sleep 30 & chainpid=$!
echo "$chainpid" > "$runs/chain.pid"; echo "stopped 12:00 step: reviewed; gated" > "$runs/chain.status"
rm -f "$log/opencode.args"
out=$(STANDIN_RUN=detach ws wake ses_abc123 "look at the chain" --when-chain-stops 2>&1) || fail "wake --when-chain-stops: $out"
sleep 2
[ ! -f "$log/opencode.args" ] || fail "the wake fired while the chain ran"
kill "$chainpid" 2>/dev/null; wait "$chainpid" 2>/dev/null; chainpid=""
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$log/opencode.args" ] && break; sleep 1; done
grep -q 'look at the chain' "$log/opencode.args" 2>/dev/null && grep -q 'status: stopped 12:00 step: reviewed; gated' "$log/opencode.args" \
  || fail "the chain wake: $(cat "$log/opencode.args" 2>/dev/null)"
echo "ws wake --when-chain-stops waits for the chain and carries its status ok"

# current: the session id the cold-start plugin recorded and the port ws oc recorded, so the session needs no flags.
# The case unsets OPENCODE_SESSION_ID, or a suite run from an OpenCode shell would resolve `current` from that instead.
rm -f "$runs/session.id" "$runs/oc.port" "$log/opencode.args"
out=$(env -u OPENCODE_SESSION_ID "$WS/bin/ws" wake current "no id yet" 2>&1) && fail "a wake to current passed with no recorded id"
grep -q "no recorded session id for $slug; start the session with ws oc $slug" <<< "$out" || fail "the missing-id message: $out"
out=$(env -u OPENCODE_SESSION_ID "$WS/bin/ws" bg run nocur --wake current -- true 2>&1) && fail "ws bg run --wake current passed with no recorded id"
grep -q "no recorded session id for $slug" <<< "$out" || fail "the bg missing-id message: $out"
echo "ses_cur123" > "$runs/session.id"; echo 47123 > "$runs/oc.port"
out=$(env -u OPENCODE_SESSION_ID WS_WAKE_URL='' "$WS/bin/ws" wake --session current "to the recorded port" 2>&1) || fail "ws wake --session current: $out"
expected=$(printf '%s\n' run --attach http://127.0.0.1:47123 --session ses_cur123 --format json -- "to the recorded port")
[ "$(cat "$log/opencode.args" 2>/dev/null)" = "$expected" ] || fail "current delivery: $(cat "$log/opencode.args" 2>/dev/null)"
out=$(env -u OPENCODE_SESSION_ID "$WS/bin/ws" wake current "set url wins" 2>&1) || fail "ws wake current with WS_WAKE_URL: $out"
grep -qx 'http://127.0.0.1:1' "$log/opencode.args" || fail "a set WS_WAKE_URL lost to the recorded port: $(cat "$log/opencode.args")"
rm -f "$log/opencode.args"
out=$(env -u OPENCODE_SESSION_ID WS_WAKE_URL='' "$WS/bin/ws" bg run curbg --wake current -- true 2>&1) || fail "ws bg run --wake current: $out"
ws bg wait curbg --timeout 20 >/dev/null 2>&1 || fail "bg curbg did not finish"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$log/opencode.args" ] && break; sleep 1; done
grep -qx 'ses_cur123' "$log/opencode.args" 2>/dev/null && grep -qx 'http://127.0.0.1:47123' "$log/opencode.args" \
  || fail "bg --wake current: $(cat "$log/opencode.args" 2>/dev/null)"
echo "ws wake current and ws bg run --wake current use the recorded id and port, and WS_WAKE_URL wins ok"

# A wake armed with the default url follows the shared service: a sibling project's `ws oc` moves the one 2.x service
# between arming and firing, so a job armed without --url records that its url is a default and fire() resolves it
# again, with the armed url kept only as the fallback. The stand-in servers record which url the prompt reached.
export WS_OPENCODE_LINE=2
unset WS_WAKE_URL OPENCODE_PASSWORD OPENCODE_SERVER_PASSWORD
mkdir -p "$XDG_STATE_HOME/opencode"
moved_url=$(api_url moved); moved2_url=$(api_url moved2)
printf '{"url":"%s","password":"pw"}\n' "$moved_url" > "$XDG_STATE_HOME/opencode/service.json"
: > "$api_dir/moved.log"; : > "$api_dir/moved2.log"
out=$(STANDIN_RUN=hold ws wake ses_abc123 "armed before the move" 2>&1) || fail "arming a default-url wake: $out"
did=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$did" ] || fail "no id for the default-url wake: $out"
jobtext=$(cat "$runs/wake/$did.job")
printf '{"url":"%s","password":"pw"}\n' "$moved2_url" > "$XDG_STATE_HOME/opencode/service.json"
"$WS/scripts/wake.sh" --project "$slug" fire "$did" || fail "firing a default-url wake failed"
[ -s "$api_dir/moved2.log" ] || fail "the wake did not reach the service's new url"
[ ! -s "$api_dir/moved.log" ] || fail "the wake kept the armed url instead of the service's new one"
grep -qx 'url_source=default' <<< "$jobtext" || fail "the job does not record a default url: $jobtext"
# A recurring job re-fires from the same file, so it has to re-resolve at each fire too: arm it while the service is on
# the first url, move the service to the second, and the fire must reach the second rather than the armed url.
: > "$api_dir/moved.log"; : > "$api_dir/moved2.log"
printf '{"url":"%s","password":"pw"}\n' "$moved_url" > "$XDG_STATE_HOME/opencode/service.json"
out=$(STANDIN_RUN=hold ws wake ses_abc123 "recurring before the move" --every daily 2>&1) || fail "arming a recurring default-url wake: $out"
rid2=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$rid2" ] || fail "no id for the recurring default-url wake: $out"
grep -qx "url=$moved_url" "$runs/wake/$rid2.job" \
  || fail "the recurring wake was not armed on the first url: $(cat "$runs/wake/$rid2.job")"
printf '{"url":"%s","password":"pw"}\n' "$moved2_url" > "$XDG_STATE_HOME/opencode/service.json"
"$WS/scripts/wake.sh" --project "$slug" fire "$rid2" || fail "firing a recurring default-url wake failed"
[ -s "$api_dir/moved2.log" ] || fail "a recurring wake did not reach the service's new url"
[ ! -s "$api_dir/moved.log" ] || fail "a recurring wake re-fired on its armed url instead of the service's new one"
[ -f "$runs/wake/$rid2.job" ] || fail "a recurring fire removed its job"
ws wake cancel "$rid2" >/dev/null 2>&1 || fail "cancel the recurring default-url wake"
echo "a wake armed with the default url goes to the service's new url after a sibling launch ok"

# An explicit url is pinned: a move of the shared service does not redirect a wake that named --url or WS_WAKE_URL.
printf '{"url":"%s","password":"pw"}\n' "$moved_url" > "$XDG_STATE_HOME/opencode/service.json"
explicit_url=$(api_url explicit)
out=$(STANDIN_RUN=hold ws wake ses_abc123 "pinned url" --url "$explicit_url" 2>&1) || fail "arming an explicit-url wake: $out"
pid_id2=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$pid_id2" ] || fail "no id for the explicit-url wake: $out"
grep -qx 'url_source=explicit' "$runs/wake/$pid_id2.job" || fail "an --url wake is not marked explicit: $(cat "$runs/wake/$pid_id2.job")"
printf '{"url":"%s","password":"pw"}\n' "$moved2_url" > "$XDG_STATE_HOME/opencode/service.json"
: > "$api_dir/explicit.log"; : > "$api_dir/moved2.log"
"$WS/scripts/wake.sh" --project "$slug" fire "$pid_id2" || fail "firing an explicit-url wake failed"
[ -s "$api_dir/explicit.log" ] || fail "an explicit --url was redirected to the service"
[ ! -s "$api_dir/moved2.log" ] || fail "an explicit --url reached the moved service"
pinned_url=$(api_url pinned)
out=$(STANDIN_RUN=hold WS_WAKE_URL="$pinned_url" ws wake ses_abc123 "pinned by the setting" 2>&1) || fail "arming a WS_WAKE_URL wake: $out"
wid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$wid" ] || fail "no id for the WS_WAKE_URL wake: $out"
grep -qx 'url_source=explicit' "$runs/wake/$wid.job" || fail "a WS_WAKE_URL wake is not marked explicit: $(cat "$runs/wake/$wid.job")"
: > "$api_dir/pinned.log"; : > "$api_dir/moved2.log"
"$WS/scripts/wake.sh" --project "$slug" fire "$wid" || fail "firing a WS_WAKE_URL wake failed"
[ -s "$api_dir/pinned.log" ] || fail "a set WS_WAKE_URL was redirected to the service"
[ ! -s "$api_dir/moved2.log" ] || fail "a set WS_WAKE_URL reached the moved service"
echo "a wake armed with --url or WS_WAKE_URL keeps that server after the service moves ok"

# A default url that cannot be resolved again falls back to the armed one, and its one attempt still reports a failed
# delivery instead of crashing. wake_url's own silences (no state file, no jq) still answer with the recorded port, so
# the resolution fails only on a recorded port that is not a port.
export WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=0
rm -f "$runs/wake.failed"
fallback_url=$(api_url fallback)
printf '{"url":"%s","password":"pw"}\n' "$fallback_url" > "$XDG_STATE_HOME/opencode/service.json"
: > "$api_dir/fallback.log"
out=$(STANDIN_RUN=hold ws wake ses_abc123 "keep the armed url" 2>&1) || fail "arming the fallback wake: $out"
fid=$(sed -n 's/^wake \([0-9A-Za-z-]*\):.*/\1/p' <<< "$out")
[ -n "$fid" ] || fail "no id for the fallback wake: $out"
rm -f "$XDG_STATE_HOME/opencode/service.json"
printf 'not-a-port\n' > "$runs/oc.port"
printf '500\n' > "$api_dir/fallback.status"
x=0; "$WS/scripts/wake.sh" --project "$slug" fire "$fid" || x=$?
[ "$x" = 1 ] || fail "a fire whose default url could not be resolved exited $x, not 1: $(cat "$runs/wake.log" 2>/dev/null)"
[ -s "$api_dir/fallback.log" ] || fail "the armed url was not the fallback"
grep -q 'keep the armed url' "$runs/wake.failed" || fail "a failed delivery was not recorded: $(cat "$runs/wake.failed" 2>/dev/null)"
echo "a default url that cannot be resolved again falls back to the armed url and records the failure ok"

# A job file written before the url_source field existed keeps its stored url: its origin is unknown, and redirecting
# a wake that named an explicit server would be worse than a stale default.
export WS_WAKE_ATTEMPTS=1 WS_WAKE_BACKSTOP=0
printf '{"url":"%s","password":"pw"}\n' "$moved2_url" > "$XDG_STATE_HOME/opencode/service.json"
oldjob_url=$(api_url oldjob)
oid="20261117T000000Z-old"
printf 'session=ses_abc123\nurl=%s\nwhen=now\nchain=false\n' "$oldjob_url" > "$runs/wake/$oid.job"
printf '%s' "written by an older wake" > "$runs/wake/$oid.msg"
: > "$api_dir/oldjob.log"
"$WS/scripts/wake.sh" --project "$slug" fire "$oid" || fail "firing a job with no url_source failed"
[ -s "$api_dir/oldjob.log" ] || fail "a job with no url_source lost its stored url"
echo "a job file with no url_source keeps the url it was armed with ok"
unset WS_WAKE_ATTEMPTS WS_WAKE_BACKSTOP
export WS_OPENCODE_LINE=1 WS_WAKE_URL=http://127.0.0.1:1

# The client exports its session id as OPENCODE_SESSION_ID into every command it runs, so `current` is the calling
# shell's own session: two sessions in one process tree each resolve to their own id, not to the last id recorded. A
# shell the client did not start carries no such variable and falls back to runs/<slug>/session.id. The stand-in
# systemd-run fires the unit at once, so the case arms no real timer.
printf 'ses_lasttab\n' > "$runs/session.id"
# One session's wake, from a shell carrying that session's id: the resolved id must be the shell's own.
own_wake() { # <session-id> <out-file> <opencode-args-file> <message>
  local sid="$1" outfile="$2" args="$3" msg="$4"
  [ "$(head -n1 "$runs/session.id")" != "$sid" ] \
    || fail "the fixture's session.id already names $sid, so the case cannot tell the two sources apart"
  : > "$args"
  env OPENCODE_SESSION_ID="$sid" "$WS/bin/ws" wake current "$msg" > "$outfile" 2>&1 \
    || fail "a wake from $sid failed: $(cat "$outfile" 2>/dev/null)"
  grep -q "^wake [^:]*: $sid, " "$outfile" || fail "a wake from $sid resolved to another session: $(cat "$outfile" 2>/dev/null)"
  grep -qx "$sid" "$args" || fail "the delivery for $sid went to another session: $(cat "$args" 2>/dev/null)"
}
own_wake ses_taba "$log/tab-a.out" "$log/opencode.args" "from tab a"
own_wake ses_tabb "$log/tab-b.out" "$log/opencode.args" "from tab b"
echo "ws wake current is the calling shell's own OPENCODE_SESSION_ID, not the last id recorded ok"

# A shell with no id in its environment (a script, cron, a plain terminal): session.id is the fallback.
: > "$log/opencode.args"
out=$(env -u OPENCODE_SESSION_ID "$WS/bin/ws" wake current "from no tab" 2>&1) || fail "a wake from no tab failed: $out"
grep -qx 'ses_lasttab' "$log/opencode.args" || fail "a shell with no session id did not fall back to session.id: $(cat "$log/opencode.args")"
rm -f "$runs/session.id"
echo "ws wake current falls back to session.id when the client set no id ok"

# A wake from tab A resolves A's own per-tab port and password while tab B's per-project records are the newest. The
# tab is checked against its recorded start time, so a pid with no live record falls back to the project files, and
# --url still overrides both.
export WS_OPENCODE_LINE=2
unset WS_WAKE_URL OPENCODE_PASSWORD OPENCODE_SERVER_PASSWORD
tabpid=$$
tabstarted=$(ps -o lstart= -p "$tabpid" 2>/dev/null | sed 's/^ *//;s/  */ /g')
mkdir -p "$runs/tabs"
printf '%s\n' "$tabstarted" > "$runs/tab.$tabpid"
printf '%s\n' "$(api_port taba)" > "$runs/tabs/$tabpid.port"
( umask 077; printf 'tab-a-pw\n' > "$runs/tabs/$tabpid.password" )
printf '%s\n' "$(api_port tabb)" > "$runs/oc.port"
printf 'tab-b-pw\n' > "$runs/oc.password"
: > "$api_dir/taba.log"; : > "$api_dir/tabb.log"
out=$(env WS_TAB_RUNS_ROOT="$WS/runs" WS_TAB_PID="$tabpid" WS_TAB_SLUG="$slug" "$WS/bin/ws" wake ses_abc123 "from tab a" 2>&1) \
  || fail "a wake from tab A failed: $out"
[ -s "$api_dir/taba.log" ] || fail "a wake from tab A did not use A's port"
[ ! -s "$api_dir/tabb.log" ] || fail "a wake from tab A reached the project port"
[ "$(api_field taba '.authorization')" = "Basic $(printf 'opencode:tab-a-pw' | base64)" ] \
  || fail "a wake from tab A did not use A's password: $(cat "$api_dir/taba.log")"
: > "$api_dir/taba.log"; : > "$api_dir/tabb.log"
# WS_WAKE_SEND=api isolates the port and password fallback from the send rule: a stale WS_TAB_PID makes a fire use the
# run send, which this case is not about.
out=$(env WS_WAKE_SEND=api WS_TAB_RUNS_ROOT="$WS/runs" WS_TAB_PID=999999 WS_TAB_SLUG="$slug" "$WS/bin/ws" wake ses_abc123 "from no live tab" 2>&1) \
  || fail "a wake with a stale tab pid failed: $out"
[ -s "$api_dir/tabb.log" ] || fail "a stale tab pid did not fall back to the project port"
[ ! -s "$api_dir/taba.log" ] || fail "a stale tab pid reached tab A's port"
[ "$(api_field tabb '.authorization')" = "Basic $(printf 'opencode:tab-b-pw' | base64)" ] \
  || fail "a stale tab pid did not fall back to the project password: $(cat "$api_dir/tabb.log")"
: > "$api_dir/tabpinned.log"
tabpinned_url=$(api_url tabpinned)
out=$(env WS_TAB_RUNS_ROOT="$WS/runs" WS_TAB_PID="$tabpid" WS_TAB_SLUG="$slug" "$WS/bin/ws" wake ses_abc123 "pinned" \
  --url "$tabpinned_url" 2>&1) || fail "a wake from tab A with --url failed: $out"
[ -s "$api_dir/tabpinned.log" ] || fail "--url did not override tab A's port"
[ "$(api_field tabpinned '.authorization')" = "Basic $(printf 'opencode:tab-a-pw' | base64)" ] \
  || fail "a pinned wake lost tab A's password: $(cat "$api_dir/tabpinned.log")"
rm -f "$runs/tab.$tabpid" "$runs/tabs/$tabpid.port" "$runs/tabs/$tabpid.password"
export WS_OPENCODE_LINE=1 WS_WAKE_URL=http://127.0.0.1:1
echo "a wake from the caller's own tab uses that tab's port and password after another tab wrote the project files ok"
