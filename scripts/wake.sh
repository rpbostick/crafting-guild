#!/usr/bin/env bash
# Send one message into an OpenCode session later, from a systemd user timer: an idle session has nothing else that
# wakes it (the shell tool of OpenCode 1.19.1 has no background notice). One-shots are transient; --every writes
# persistent units so a recurring wake survives a reboot.
# Usage: wake.sh [--project slug] [--session] <session|current> "<message>" [--at <time>|--when-chain-stops] [--every <OnCalendar>] [--until YYYY-MM-DD] [--url <server>] [WS_WAKE_SEND=run keeps the 1.x send and is forwarded to the timer]
#        wake.sh [--project slug] list | cancel <id> | failed [--clear] | status-lines | fire <id>
# State: runs/<slug>/wake/<id>.job and .msg while pending, wake.log for what was sent, wake.failed for what was not.
# A recurring wake writes persistent units under WS_WAKE_UNIT_DIR, since transient units do not survive a reboot.
# A password reaches a recurring service through a 0600 environment file under runs/<slug>/wake/, named by
# EnvironmentFile= and removed when the wake is cancelled or ends: the user manager's own memory does not survive a
# reboot, so PassEnvironment= would leave a timer that fails every fire after one. A one-shot transient unit gets it
# with --setenv instead.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
slug=""; if [ "${1:-}" = --project ]; then slug="${2:?--project needs a slug}"; shift 2; fi
load_project "$slug"
WAKE_DIR="$RUNS/wake"; FAILED="$RUNS/wake.failed"; WAKE_LOG="$RUNS/wake.log"
WAKE_UNIT_DIR="${WS_WAKE_UNIT_DIR:-$HOME/.config/systemd/user}"
usage() { die "usage: ws wake [--session] <session|current> \"<message>\" [--at <time>|--when-chain-stops] [--every <OnCalendar>] [--until YYYY-MM-DD] [--url <server>] [--allow-orphan] [WS_WAKE_SEND=run keeps the 1.x send] | ws wake list | ws wake cancel <id> | ws wake failed [--clear]"; }
unit_of() { echo "ws-wake-$SLUG-$1"; }
one_line() { printf '%s' "$1" | tr '\n\r\t' '   '; }
# The password variables the line's client reads: 2.x takes OPENCODE_PASSWORD for the fixed `opencode` user and still
# reads OPENCODE_SERVER_PASSWORD; 1.x takes the OPENCODE_SERVER_* pair. Forward whichever is set, so naming the
# variable the help and docs name reaches the server on either line. They reach a recurring unit through a 0600
# environment file under runs/<slug>/wake/ and a transient one through --setenv, never on a command line.
password_vars() {
  if [ "$(opencode_line)" = 2 ]; then printf 'OPENCODE_PASSWORD\nOPENCODE_SERVER_PASSWORD\n'; else printf 'OPENCODE_SERVER_PASSWORD\nOPENCODE_SERVER_USERNAME\n'; fi
}
# The variables a timer must copy from the arming shell: the line's password variables, the client selector when one
# is set, the send selection, whose fallback fire() reads, and the arming tab's pid and recorded start time, which let
# a fire resolve that tab's own server while it is live and recognise the tab once its pid has closed or been reused.
# None is secret, but forwarding them by name in a transient unit keeps their values off the command line; a
# persistent unit gets them from the same 0600 environment file the passwords use. WS_TAB_STARTED is space-free
# (tab_started_to_env), so a systemd environment file can hold it.
forward_vars() {
  password_vars
  [ -z "${WS_OPENCODE_BIN:-}" ] || printf '%s\n' WS_OPENCODE_BIN
  [ -z "${WS_WAKE_SEND:-}" ] || printf '%s\n' WS_WAKE_SEND
  [ -z "${WS_TAB_PID:-}" ] || printf '%s\n' WS_TAB_PID
  [ -z "${WS_TAB_STARTED:-}" ] || printf '%s\n' WS_TAB_STARTED
}
local_date() { if [ -n "${WS_TZ:-}" ]; then TZ="$WS_TZ" date "$@"; else date "$@"; fi; }
chain_running() { pid_file_alive "$RUNS/chain.pid"; }

wake_state() { # <id>: what the timer's units say about a pending wake
  local unit; unit=$(unit_of "$1")
  if systemctl --user is-active --quiet "$unit.timer"; then echo scheduled
  elif systemctl --user is-active --quiet "$unit.service"; then echo sending
  else echo LOST; fi
}

next_run() { # <id>: the next elapse of a persistent timer, as systemctl --user list-timers prints it
  systemctl --user list-timers --all --no-legend --no-pager "$(unit_of "$1").timer" 2>/dev/null \
    | awk 'NR==1 {print $1, $2, $3; exit}'
}

remove_units() { # <id> [running]: disable and delete a recurring wake's persistent units
  local unit; unit=$(unit_of "$1")
  systemctl --user disable --now "$unit.timer" >/dev/null 2>&1 || true
  # A service calling this is the one firing now; stopping it would wait on its own script.
  [ "${2:-}" = running ] || systemctl --user stop "$unit.service" >/dev/null 2>&1 || true
  rm -f "$WAKE_UNIT_DIR/$unit.timer" "$WAKE_UNIT_DIR/$unit.service"
  systemctl --user daemon-reload >/dev/null 2>&1 || true
}

write_units() { # <id> <oncalendar spec> <env file>: the persistent timer and service that fire the existing job
  local id="$1" spec="$2" env_file="$3" unit
  unit=$(unit_of "$id")
  cat > "$WAKE_UNIT_DIR/$unit.timer" <<EOF
[Unit]
Description=ws wake $SLUG recurring

[Timer]
OnCalendar=$spec
Persistent=false
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
  {
    echo "[Unit]"
    echo "Description=ws wake $SLUG recurring"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "WorkingDirectory=$WS"
    printf 'Environment="PATH=%s"\n' "$PATH"
    [ -z "$env_file" ] || echo "EnvironmentFile=$env_file"
    echo "ExecStart=$WS/scripts/wake.sh --project $SLUG fire $id"
  } > "$WAKE_UNIT_DIR/$unit.service"
}

schedule() {
  local allow_orphan=false session message
  # --session and --wake name the session as a flag, the spelling ws bg run uses. --allow-orphan is accepted here too,
  # before the session or between it and the message, so neither flag order is read as the session or the message.
  while [ $# -gt 0 ]; do case "$1" in
    --session|--wake) shift ;;
    --allow-orphan) allow_orphan=true; shift ;;
    *) break ;;
  esac; done
  local at="" chain=false every="" until="" url="" when="now" epoch id unit calendar env_file="" svc_password="" var ocbin
  local url_source="default" tab_pid="" armed_tab_pid="" armed_tab_started=""
  local -a fvars
  mapfile -t fvars < <(forward_vars)
  [ $# -ge 2 ] || usage
  session="${1:-}"
  shift
  while [ $# -gt 0 ]; do case "$1" in
    --allow-orphan) allow_orphan=true; shift ;;
    *) break ;;
  esac; done
  message="${1:-}"
  [ $# -eq 0 ] || shift
  session=$(wake_session "$session") || exit 1
  while [ $# -gt 0 ]; do case "$1" in
    --at) at="${2:?--at needs a time}"; shift 2 ;;
    --when-chain-stops) chain=true; shift ;;
    --every) every="${2:?--every needs an OnCalendar spec}"; shift 2 ;;
    --until) until="${2:?--until needs a date}"; shift 2 ;;
    --url) url="${2:?--url needs a server}"; shift 2 ;;
    --allow-orphan) allow_orphan=true; shift ;;
    *) die "unknown flag $1" ;;
  esac; done
  [[ $session =~ ^ses_[A-Za-z0-9]+$ ]] || die "not a session id: $session (OpenCode's look like ses_...)"
  [ -n "$message" ] || die "the message is empty"
  # A target whose tab record says that tab closed would fire into a conversation no client renders. The records are
  # the whole signal, so this refusal works with the client and the server down. It runs before wake_url and the
  # caller's tab lookup, whose stale-record pruning would otherwise erase the record this refusal names. A deferred
  # caller's message is recorded in wake.failed, since those callers discard this exit. A clean exit removes the record,
  # so it is not refused here; only a recorded closed tab is.
  # --allow-orphan arms it anyway, as does WS_WAKE_ALLOW_ORPHAN, which a bg run exports to carry the choice into its
  # own exit wake.
  if ! $allow_orphan && [ "${WS_WAKE_ALLOW_ORPHAN:-}" != 1 ]; then refuse_closed_wake_target "$SLUG" "$session" "$message"; fi
  # A url the caller named is pinned to this job; anything wake_url derives is only a default, resolved again at each
  # fire, because a sibling project's `ws oc` moves the one shared 2.x service between arming and firing.
  if [ -n "$url" ] || [ -n "${WS_WAKE_URL:-}" ]; then url_source="explicit"; fi
  if [ -z "$url" ]; then url=$(wake_url) || exit 1; fi
  # The caller's own live tab: its per-tab files are the first choice for the password below, and the identity goes
  # into the timer so a fire resolves that tab rather than whichever tab last wrote the per-project records.
  tab_pid=$(oc_caller_tab_pid "$SLUG" 2>/dev/null) || tab_pid=""
  # The job also keeps the arming tab's identity even when no live record remains: a clean exit removes tab.<pid> and
  # tabs/<pid>.session, so the fire needs the pid from the job to know the tab that armed it has closed. The start time
  # recorded when the tab was armed is what tells a reused pid from the original; only a caller with no recorded value
  # falls back to ps, which cannot see that the pid now belongs to another process.
  armed_tab_pid="${WS_TAB_PID:-}"
  if [ -n "$armed_tab_pid" ]; then
    if [ -n "${WS_TAB_STARTED:-}" ]; then
      armed_tab_started=$(tab_started_from_env "$WS_TAB_STARTED")
    else
      armed_tab_started=$(ps -o lstart= -p "$armed_tab_pid" 2>/dev/null | sed 's/^ *//;s/  */ /g')
    fi
  fi
  [[ $url =~ ^https?:// ]] || die "not an http(s) server: $url"
  [ -z "$at" ] || ! $chain || die "--at and --when-chain-stops exclude each other"
  if [ -n "$every" ] && $chain; then die "--every and --when-chain-stops exclude each other"; fi
  if [ -n "$every" ] && [ -n "$at" ]; then die "--every and --at exclude each other"; fi
  [ -n "$every" ] || [ -z "$until" ] || die "--until needs --every"
  if [ -n "$every" ]; then
    command -v systemd-analyze >/dev/null || die "systemd-analyze not found on PATH"
    calendar=$(systemd-analyze calendar "$every" 2>&1) || die "systemd-analyze refused the calendar spec: $(one_line "$calendar")"
  fi
  if [ -n "$until" ]; then
    [[ $until =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "not a date: $until (YYYY-MM-DD)"
    [ "$(local_date -d "$until" +%F 2>/dev/null)" = "$until" ] || die "not a date: $until (YYYY-MM-DD)"
  fi
  ocbin=$(opencode_bin) || exit 1
  command -v "$ocbin" >/dev/null || die "$ocbin not found on PATH"
  local timer=(--on-active=1s)
  if [ -n "$every" ]; then
    when="every $every"
    [ -z "$until" ] || when+=" until $until"
  elif [ -n "$at" ]; then
    epoch=$(local_date -d "$at" +%s 2>/dev/null) || die "cannot read the time: $at"
    [ "$epoch" -gt "$(date +%s)" ] || die "that time has passed: $at"
    # In UTC, so the calendar spec means the same instant whatever zone the user manager runs in.
    timer=("--on-calendar=$(date -u -d "@$epoch" '+%Y-%m-%d %H:%M:%S UTC')")
    when=$(local_date -d "@$epoch" '+%Y-%m-%d %H:%M %Z')
  elif $chain; then
    chain_running || die "no chain is running for $SLUG"
    when="when the chain stops"
  fi
  # A 2.x client has to authenticate to the server the session started, and nothing in the environment names its
  # password: the caller's own tab writes it to runs/<slug>/tabs/<pid>.password, a private session writes the
  # per-project copy to runs/<slug>/oc.password, and a session on the shared service writes it to the service's own
  # state file. The files win in that order because wake_url prefers the same servers. It is read here, when the wake
  # is scheduled (a watchdog schedules its wake as its timer fires), so a value that changed since a unit was armed is
  # picked up rather than shadowed by an older copy. Keep it in the environment only, so systemd-run imports it by
  # name below and no command line records it. An unreadable file uses WS_WAKE_FALLBACK_PASSWORD, the copy a
  # persistent watchdog's unit carries; with neither, the old behaviour stays: one note, and the wake still goes out.
  if [ "$(opencode_line)" = 2 ] && [ -z "${OPENCODE_PASSWORD:-}" ] && [ -z "${OPENCODE_SERVER_PASSWORD:-}" ]; then
    if [ -n "$tab_pid" ] && [ -s "$RUNS/tabs/$tab_pid.password" ]; then
      OPENCODE_PASSWORD=$(head -n 1 "$RUNS/tabs/$tab_pid.password")
      export OPENCODE_PASSWORD
    elif [ -s "$RUNS/oc.password" ]; then
      OPENCODE_PASSWORD=$(head -n 1 "$RUNS/oc.password")
      export OPENCODE_PASSWORD
    elif [ -n "${WS_WAKE_FALLBACK_PASSWORD:-}" ]; then
      svc_password=$("$WS/scripts/oc-service-password.sh" 2>/dev/null) || svc_password=""
    else
      svc_password=$("$WS/scripts/oc-service-password.sh" --note) || svc_password=""
    fi
    if [ -n "$svc_password" ]; then
      export OPENCODE_PASSWORD="$svc_password"
    elif [ -n "${WS_WAKE_FALLBACK_PASSWORD:-}" ] && [ -z "${OPENCODE_PASSWORD:-}" ]; then
      export OPENCODE_PASSWORD="$WS_WAKE_FALLBACK_PASSWORD"
    fi
  fi
  mkdir -p "$WAKE_DIR"
  id="$(date -u +%Y%m%dT%H%M%SZ)-$$"; unit=$(unit_of "$id")
  # A recurring unit cannot take a value from a command line and the user manager's memory does not survive a
  # reboot, so the forwarded variables go into a 0600 file the unit reads; cancel and an ended wake remove it.
  if [ -n "$every" ]; then
    for var in "${fvars[@]}"; do
      [ -n "${!var:-}" ] || continue
      if [ -z "$env_file" ]; then
        env_file="$WAKE_DIR/$id.env"
        ( umask 077; : > "$env_file" ) || die "cannot write $env_file"
        chmod 600 "$env_file" || die "cannot restrict $env_file to its owner"
      fi
      # systemd re-parses the environment file, so a value it would read differently is refused before it is written:
      # an unquoted `#` starts a comment, a backslash or quote is an escape, and whitespace is stripped or splits the
      # value. Refusing loudly beats a timer that fails to authenticate on every fire with nothing in the log to say why.
      case "${!var}" in
        *$'\n'*) rm -f "$env_file"; die "the value of $var has a newline, which a systemd EnvironmentFile cannot hold; nothing is scheduled" ;;
        *\\*|*\"*|*\'*) rm -f "$env_file"; die "the value of $var has a backslash or quote, which a systemd EnvironmentFile would read differently; nothing is scheduled" ;;
        '#'*) rm -f "$env_file"; die "the value of $var starts with '#', which a systemd EnvironmentFile reads as a comment; nothing is scheduled" ;;
        *[[:space:]]*) rm -f "$env_file"; die "the value of $var has whitespace, which a systemd EnvironmentFile would not read as written; nothing is scheduled" ;;
      esac
      printf '%s=%s\n' "$var" "${!var}" >> "$env_file" || die "cannot write $env_file"
    done
  fi
  printf '%s' "$message" > "$WAKE_DIR/$id.msg"
  { echo "session=$session"; echo "url=$url"; echo "url_source=$url_source"; echo "when=$when"; echo "chain=$chain"
    [ -z "$armed_tab_pid" ] || echo "tab_pid=$armed_tab_pid"
    [ -z "$armed_tab_started" ] || echo "tab_started=$armed_tab_started"
    if [ -n "$every" ]; then echo "recurring=true"; echo "every=$every"; fi
    [ -z "$until" ] || echo "until=$until"; } > "$WAKE_DIR/$id.job"
  if [ -n "$every" ]; then
    mkdir -p "$WAKE_UNIT_DIR"
    write_units "$id" "$every" "$env_file"
    if ! systemctl --user daemon-reload || ! systemctl --user enable --now "$unit.timer"; then
      rm -f "$WAKE_UNIT_DIR/$unit.timer" "$WAKE_UNIT_DIR/$unit.service"
      systemctl --user daemon-reload >/dev/null 2>&1 || true
      rm -f "$WAKE_DIR/$id.job" "$WAKE_DIR/$id.msg" "$env_file"
      die "systemctl could not write and enable the timer; nothing is scheduled"
    fi
    echo "wake $id: $session, $when (ws wake list; ws wake cancel $id)"
    return 0
  fi
  # The user manager's PATH lacks ~/.local/bin, where opencode lives.
  local env_args=("--setenv=PATH=$PATH") var
  # Deliberate: name only, so systemd-run copies the value from its own environment and it stays off every command line.
  for var in "${fvars[@]}"; do
    if [ -n "${!var:-}" ]; then env_args+=("--setenv=$var"); fi
  done
  if ! systemd-run --user --quiet --collect --unit="$unit" --description="ws wake $SLUG $id" --working-directory="$WS" \
    --timer-property=AccuracySec=1s "${timer[@]}" "${env_args[@]}" "$WS/scripts/wake.sh" --project "$SLUG" fire "$id"; then
    rm -f "$WAKE_DIR/$id.job" "$WAKE_DIR/$id.msg" "$WAKE_DIR/$id.env"
    die "systemd-run could not start the timer; nothing is scheduled"
  fi
  echo "wake $id: $session, $when (ws wake list; ws wake cancel $id)"
}

fail_delivery() { # <id> <recurring> <session> <url> <reason> <message>
  # A failure and a later delivery of the same message can touch wake.failed at once, so both take the same lock.
  (
    flock 9
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(now_local)" "$1" "$3" "$4" "$(one_line "$5")" "$(one_line "$6")" >> "$FAILED"
  ) 9>"$FAILED.lock"
  # A recurring job keeps its files so the timer fires again; only a one-shot is finished by a failure.
  if [ "$2" != true ]; then rm -f "$WAKE_DIR/$1.job" "$WAKE_DIR/$1.msg" "$WAKE_DIR/$1.backstop" "$WAKE_DIR/$1.env"; fi
}

# A successful delivery of the same message clears the record an earlier detached or failed delivery left, so the
# cold-start count stops naming a message the session has since taken. It takes fail_delivery's lock.
clear_failed_matching() { # <session> <message>
  local tmp="$FAILED.tmp.$$"
  [ -s "$FAILED" ] || return 0
  (
    flock 9
    [ -s "$FAILED" ] || exit 0
    # Compare through the environment, not `-v`: awk processes backslash escapes in a -v value, and a bg watch wake
    # carries a user regex in its message (`bg <name> matched '<regex>': ...`), so -v turned `\t` into a tab and the
    # recorded line never matched. ENVIRON values are compared as they are.
    WS_WAKE_SESSION="$1" WS_WAKE_MSG="$(one_line "$2")" \
      awk -F'\t' '$3 != ENVIRON["WS_WAKE_SESSION"] || $6 != ENVIRON["WS_WAKE_MSG"]' "$FAILED" > "$tmp" || { rm -f "$tmp"; exit 1; }
    if [ -s "$tmp" ]; then mv "$tmp" "$FAILED"; else rm -f "$tmp" "$FAILED"; fi
  ) 9>"$FAILED.lock"
}

# One more delivery on a timer after the in-process attempts run out, so a failure that outlasts them (a server
# restart) still lands. The .backstop marker keeps a failed backstop from scheduling another.
schedule_backstop() { # <id>
  local id="$1" unit env_args=("--setenv=PATH=$PATH") var
  local -a fvars
  mapfile -t fvars < <(forward_vars)
  unit="$(unit_of "$id")-backstop"
  for var in "${fvars[@]}"; do
    if [ -n "${!var:-}" ]; then env_args+=("--setenv=$var"); fi
  done
  systemd-run --user --quiet --collect --unit="$unit" --description="ws wake $SLUG $id retry" \
    --working-directory="$WS" --timer-property=AccuracySec=1s --on-active="${WS_WAKE_BACKSTOP}s" \
    "${env_args[@]}" "$WS/scripts/wake.sh" --project "$SLUG" fire "$id" >/dev/null 2>&1
}

# The 2.x send: POST one prompt to the session's API. The server starts the turn in the background and answers at once,
# so this sender never waits for it; the TUI attached to the session renders a question the turn asks, which an
# `opencode run` client refuses. A 200 is delivery. The body goes in a 0600 file and the password reaches curl as a
# config line on stdin, so neither is on a command line; the file is removed before returning.
# Prints the HTTP status; returns the sender's exit code.
api_prompt() { # <url> <session> <message> <response file>
  local url="$1" session="$2" message="$3" response="$4" req="$4.req" password status code
  password="${OPENCODE_PASSWORD:-${OPENCODE_SERVER_PASSWORD:-}}"
  ( umask 077; jq -cn --arg text "$message" '{text: $text}' > "$req" ) \
    || { printf 'cannot encode the prompt as JSON\n' > "$response"; return 1; }
  if [ -n "$password" ]; then
    status=$(curl -sS --max-time "${WS_WAKE_API_TIMEOUT:-30}" -K - -X POST -H 'Content-Type: application/json' \
      --data-binary "@$req" -o "$response" -w '%{http_code}' "$url/api/session/$session/prompt" \
      2>>"$response" <<< "user = \"opencode:$password\"")
  else
    status=$(curl -sS --max-time "${WS_WAKE_API_TIMEOUT:-30}" -X POST -H 'Content-Type: application/json' \
      --data-binary "@$req" -o "$response" -w '%{http_code}' "$url/api/session/$session/prompt" 2>>"$response")
  fi
  code=$?
  rm -f "$req"
  printf '%s' "$status"
  return "$code"
}

# True while <pid> is a live tab whose start time is <recorded>: /proc/<pid> exists, its state is not a zombie or
# dead, and ps prints the recorded start time now. A missing or unknown recorded time counts as live, as oc_live_tabs
# treats it. This mirrors that check but never deletes a record: a fire that pruned a stale one would leave the next
# backstop or recurring fire with nothing naming the session, and that fire would fall back to the API send.
tab_live_with_start() { # <pid> <recorded start time>
  local pid="$1" recorded="$2" state started
  [ -d "/proc/$pid" ] || return 1
  state=$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' \n')
  case "$state" in
    '') [ -n "$recorded" ] || return 1; return 0 ;;
    Z*|X*) return 1 ;;
  esac
  started=$(ps -o lstart= -p "$pid" 2>/dev/null | sed 's/^ *//;s/  */ /g')
  [ -z "$recorded" ] || [ "$recorded" = unknown ] || [ -z "$started" ] || [ "$recorded" = "$started" ]
}

tab_record_live() { # <file> <pid>
  tab_live_with_start "$2" "$(head -n1 "$1" 2>/dev/null)"
}

# The send a 2.x fire uses: the session API only while the tab that armed the wake is still open. When the job carries
# the arming tab's pid and start time, a pid that is gone, or that now belongs to a different process, means that tab
# has closed. A tab record that names the session but is not live is the same outcome for a job armed before the
# identity was recorded. Either way a closed tab with a recorded identity sends through opencode run, whose turn cannot
# ask and ends with its one-line decision. A shell that is not a tab (a plain `opencode` TUI, cron) has no identity and
# keeps the API send, since
# nothing says its client is gone. A tab on its own private server (the default) exports the identity and the cold-start
# plugin records tabs/<pid>.session, so a wake after it closes — by a dead record or by a clean exit that removed its
# records — takes the run send; ws chat does the same on both its paths, exporting the identity before the service
# restart. ws oc on the 2.x shared-service fallback keeps no identity in the service, so the tool shell that arms a
# wake, a child of the server and not the TUI, has none: no tab record is written and its wakes keep the API send after
# the tab closes; ws sessions --record <pid> names the tab, and a wake turn that asks cannot render until its tab is
# open. Prints api or run.
fire_send() { # <session> <tab pid> <tab start time>
  local session="$1" tab_pid="$2" tab_started="$3" file pid root="${WS_TAB_RUNS_ROOT:-$WS/runs}" named=false
  # A missing start time means the pid was not a live tab when the job was armed, or ps could not read it then, so a
  # pid reused since cannot be told from the original: the run send is the safe choice.
  if [ -n "$tab_pid" ] && { [ -z "$tab_started" ] || ! tab_live_with_start "$tab_pid" "$tab_started"; }; then
    printf 'run\n'; return 0
  fi
  for file in "$root/$SLUG"/tab.*; do
    [ -f "$file" ] || continue
    pid="${file##*/tab.}"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ "$(head -n1 "$root/$SLUG/tabs/$pid.session" 2>/dev/null)" = "$session" ] || continue
    named=true
    if tab_record_live "$file" "$pid"; then printf 'api\n'; return 0; fi
  done
  if $named; then printf 'run\n'; else printf 'api\n'; fi
}

fire() {
  local id="$1" job="$WAKE_DIR/$1.job" output="$WAKE_DIR/$1.out" session url message status recurring until line tab_pid armed_tab_pid armed_tab_started bin send
  line=$(opencode_line)
  bin=$(opencode_bin) || exit 1
  # Gone means cancelled after the timer had already started this unit.
  [ -f "$job" ] || exit 0
  recurring=$(hold_field "$job" recurring); until=$(hold_field "$job" until)
  if [ "$recurring" = true ] && [ -n "$until" ] && [[ "$(local_date +%F)" > "$until" ]]; then
    remove_units "$id" running
    echo "$(now_local) $id ended: the recurring wake passed $until; its timer and units are removed" >> "$WAKE_LOG"
    rm -f "$job" "$WAKE_DIR/$id.msg" "$WAKE_DIR/$id.env" "$output"
    exit 0
  fi
  session=$(hold_field "$job" session); url=$(hold_field "$job" url); message=$(cat "$WAKE_DIR/$id.msg")
  # The job's own copy of the arming tab's identity: a fire reads it like the other fields, so a tab that removed its
  # records on a clean exit is still known to have closed. A job armed before the file recorded the identity has only
  # the unit's WS_TAB_PID; read that pid and the start time its tab record holds before wake_url prunes a dead record,
  # so the closed tab still reaches fire_send. Restoring the pid into the environment also lets the default url below
  # resolve that tab's server, even when the unit lost the forwarded variable.
  armed_tab_pid=$(hold_field "$job" tab_pid); armed_tab_started=$(hold_field "$job" tab_started)
  if [ -z "$armed_tab_pid" ] && [ -n "${WS_TAB_PID:-}" ]; then
    armed_tab_pid="$WS_TAB_PID"
    if [ -n "${WS_TAB_STARTED:-}" ]; then
      armed_tab_started=$(tab_started_from_env "$WS_TAB_STARTED")
    else
      armed_tab_started=$(head -n1 "${WS_TAB_RUNS_ROOT:-$WS/runs}/$SLUG/tab.$armed_tab_pid" 2>/dev/null)
    fi
  fi
  [ -z "$armed_tab_pid" ] || [ -n "${WS_TAB_PID:-}" ] || export WS_TAB_PID="$armed_tab_pid"
  # 2.x delivers through the session API only while the tab that armed the wake is still open, so a question the turn
  # asks has a client to render it. A tab that has closed, by a dead record or by a clean exit that removed its records,
  # or whose pid now belongs to another process, uses opencode run: its turn cannot ask and ends with its one-line
  # decision rather than creating a form nothing renders. A shell with no tab identity of its own (a plain `opencode`
  # TUI, cron) keeps the API send unless a record naming the session shows its tab is dead. Deliberate:
  # WS_WAKE_SEND=api or run forces the choice, because a client can refuse an endpoint. The choice is made after the
  # chain wait below, so a tab that closes during that wait is seen.
  # A default url is resolved again here, not only when the wake was armed: a sibling project's `ws oc` moves the one
  # shared 2.x service between arming and firing, so the armed url is only the fallback for a resolution that fails.
  # An explicit --url or WS_WAKE_URL is pinned, and a job written before url_source existed keeps its armed url, since
  # its origin is unknown and redirecting a wake that named a server would be worse than a stale default.
  if [ "$(hold_field "$job" url_source)" = default ]; then
    fresh=$(wake_url) && [ -n "$fresh" ] && url="$fresh"
    # A default wake follows the caller's own server when it has one. Its password is written afresh on every launch,
    # unlike the shared service's, so an arm-time copy would be stale after a reopened tab; the tab's copy wins over
    # the per-project one, exactly as wake_url's url does. An explicit --url keeps the password the arm captured.
    tab_pid=$(oc_caller_tab_pid "$SLUG" 2>/dev/null) || tab_pid=""
    if [ "$line" = 2 ] && [ -n "$tab_pid" ] && [ -s "$RUNS/tabs/$tab_pid.password" ]; then
      OPENCODE_PASSWORD=$(head -n 1 "$RUNS/tabs/$tab_pid.password")
      export OPENCODE_PASSWORD
    elif [ "$line" = 2 ] && [ -s "$RUNS/oc.password" ]; then
      OPENCODE_PASSWORD=$(head -n 1 "$RUNS/oc.password")
      export OPENCODE_PASSWORD
    fi
  fi
  if [ "$(hold_field "$job" chain)" = true ]; then
    status=$("$WS/bin/ws" --project "$SLUG" chain-wait 2>&1 | grep '^status: ')
    [ -f "$job" ] || exit 0
    message+=$'\n\nThe chain for '"$SLUG stopped. ${status:-status: none recorded}"
  fi
  if [ "$line" = 2 ]; then
    case "${WS_WAKE_SEND:-}" in
      api|run) send="$WS_WAKE_SEND" ;;
      '') send=$(fire_send "$session" "$armed_tab_pid" "$armed_tab_started") ;;
      *) die "WS_WAKE_SEND takes api or run, not '$WS_WAKE_SEND'" ;;
    esac
  else
    send=run
  fi
  if [ "$line" = 2 ] && [ "$send" = run ] && [ "${WS_WAKE_SEND:-}" = run ]; then
    note "WS_WAKE_SEND=run: sending through opencode run, which cannot offer the question tool"
  fi
  if [ "$line" = 2 ] && [ "$send" = api ]; then
    local api_status api_code api_reason api_attempt=1
    while :; do
      : > "$output"
      api_status=$(api_prompt "$url" "$session" "$message" "$output"); api_code=$?
      if [ "$api_code" = 0 ] && [ "$api_status" = 200 ]; then
        if [ "$recurring" != true ]; then rm -f "$job" "$WAKE_DIR/$id.msg" "$WAKE_DIR/$id.backstop" "$WAKE_DIR/$id.env"; fi
        clear_failed_matching "$session" "$message"
        echo "$(now_local) $id delivered to $session via $send" >> "$WAKE_LOG"
        rm -f "$output"
        exit 0
      fi
      if [ "$api_code" = 0 ]; then
        api_reason="POST /api/session/$session/prompt returned HTTP $api_status: $(grep . "$output" 2>/dev/null | tail -n1 | cut -c1-200) (server down, or the session is unknown to it)"
      else
        api_reason="curl exit $api_code posting to /api/session/$session/prompt: $(grep . "$output" 2>/dev/null | tail -n1 | cut -c1-200) (server down, or the session is unknown to it)"
      fi
      if [ "$api_attempt" -lt "${WS_WAKE_ATTEMPTS:-1}" ]; then
        echo "$(now_local) $id attempt $api_attempt failed via $send: $api_reason; retrying in ${WS_WAKE_RETRY_DELAY:-20}s" >> "$WAKE_LOG"
        sleep "${WS_WAKE_RETRY_DELAY:-20}"
        api_attempt=$((api_attempt + 1))
        continue
      fi
      break
    done
    if [ "$recurring" != true ] && [ "${WS_WAKE_BACKSTOP:-0}" -gt 0 ] && [ ! -f "$WAKE_DIR/$id.backstop" ]; then
      if schedule_backstop "$id"; then
        : > "$WAKE_DIR/$id.backstop"
        echo "$(now_local) $id FAILED via $send after $api_attempt attempt(s), backstop in ${WS_WAKE_BACKSTOP}s: $api_reason" >> "$WAKE_LOG"
        rm -f "$output"
        exit 0
      fi
    fi
    fail_delivery "$id" "$recurring" "$session" "$url" "$api_reason" "$message"
    echo "$(now_local) $id FAILED via $send: $api_reason" >> "$WAKE_LOG"
    rm -f "$output" "$WAKE_DIR/$id.backstop"
    exit 1
  fi
  local attempt=1 reason code timed_out delivered detached pid deadline
  # A provider error (APIError) comes after the user message is created, so the session has it: retrying would
  # duplicate the message. A server error (UnknownError, e.g. a locked database) or a client error means it did not.
  # A text part on its own is the session storing the message as a note: no client was attached to start a step, so
  # it is not delivery.
  turn_started() {
    grep -qE '^\{"type":"(step_start|step_finish|tool_use|tool_result)"' "$output" && return 0
    grep -qE '^\{"type":"error"' "$output" && grep -qE '"name":"APIError"' "$output" && return 0
    return 1
  }
  # The client's own notice that the session is detached, so no turn will start. Checked while it runs: a detached
  # client is not worth waiting on for the whole timeout.
  client_says_detached() {
    grep -qiE 'client (is )?detached|no (attached )?client' "$output"
  }
  # Either the notice, or a message written as a note with no step: both mean the session has the message but no turn
  # will run until a client attaches. Evaluated only once the client has exited, so a text part that a step follows
  # is not mistaken for a note.
  client_detached() {
    client_says_detached && return 0
    grep -qE '^\{"type":"text"' "$output" && ! grep -qE '^\{"type":"(step_start|step_finish|tool_use|tool_result)"' "$output"
  }
  while :; do
    : > "$output"
    # `--` keeps a message that starts with a dash from being read as a flag.
    if [ "$line" = 2 ]; then
      "$bin" run --server "$url" --session "$session" --format json -- "$message" > "$output" 2>&1 < /dev/null &
    else
      "$bin" run --attach "$url" --session "$session" --format json -- "$message" > "$output" 2>&1 < /dev/null &
    fi
    pid=$!; deadline=$(( $(date +%s) + WS_WAKE_TIMEOUT )); delivered=false; detached=false; timed_out=false
    # pid is this shell's own background opencode child ($!), not a pid read from a file.
    while kill -0 "$pid" 2>/dev/null; do
      if client_says_detached; then detached=true; kill "$pid" 2>/dev/null; break; fi
      if turn_started; then delivered=true; break; fi
      if [ "$(date +%s)" -ge "$deadline" ]; then timed_out=true; kill "$pid" 2>/dev/null; break; fi
      sleep 1
    done
    if ! $delivered && ! $timed_out && turn_started; then delivered=true; fi
    if ! $delivered && ! $timed_out && client_detached; then detached=true; fi
    if $delivered; then
      if [ "$recurring" != true ]; then rm -f "$job" "$WAKE_DIR/$id.msg" "$WAKE_DIR/$id.backstop" "$WAKE_DIR/$id.env"; fi
      # The turn runs on the server, not in this client: on 2.2.7 the assistant message completed on the server after
      # the client was killed before it had written an event. This is the 1.x and run-send path; detaching does not
      # make its turn interactive: a turn submitted by `opencode run` is either not offered the question tool (a
      # throwaway 2.2.7 server) or offered it and refused (this workspace). The API send above is chosen only while the
      # session's tab is open, so its turn can ask (docs/opencode-orchestrator.md, "Waking an idle session"). SIGKILL,
      # not TERM, so a client's own shutdown cannot ask the server to cancel the turn.
      kill -KILL "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      clear_failed_matching "$session" "$message"
      echo "$(now_local) $id delivered to $session via $send" >> "$WAKE_LOG"
      rm -f "$output"
      exit 0
    fi
    wait "$pid" 2>/dev/null; code=$?
    # A detached client stored the message but no turn will start; a retry or a backstop would only store it again.
    if $detached; then
      reason="client detached: the session stored the message but started no turn"
      fail_delivery "$id" "$recurring" "$session" "$url" "$reason" "$message"
      echo "$(now_local) $id undelivered: client detached; send $send" >> "$WAKE_LOG"
      rm -f "$output" "$WAKE_DIR/$id.backstop"
      exit 1
    fi
    if $timed_out; then
      reason="no reply in $WS_WAKE_TIMEOUT s; a busy session may still have it queued"
    else
      # OpenCode prints "Session not found" for a closed port too, so the reason keeps both readings.
      reason="opencode run exit $code: $(sed 's/\x1b\[[0-9;]*m//g' "$output" | grep . | tail -n1 | cut -c1-200) (server down, or the session is unknown to it)"
    fi
    # A timeout is not retried: the message may be queued in the session, and a second copy would repeat it.
    if ! $timed_out && [ "$attempt" -lt "${WS_WAKE_ATTEMPTS:-1}" ]; then
      echo "$(now_local) $id attempt $attempt failed via $send: $reason; retrying in ${WS_WAKE_RETRY_DELAY:-20}s" >> "$WAKE_LOG"
      sleep "${WS_WAKE_RETRY_DELAY:-20}"
      attempt=$((attempt + 1))
      continue
    fi
    break
  done
  # One more try on a timer, so a failure that outlasts the in-process attempts (a server restart) is not lost.
  if ! $timed_out && [ "$recurring" != true ] && [ "${WS_WAKE_BACKSTOP:-0}" -gt 0 ] && [ ! -f "$WAKE_DIR/$id.backstop" ]; then
    if schedule_backstop "$id"; then
      : > "$WAKE_DIR/$id.backstop"
      echo "$(now_local) $id FAILED via $send after $attempt attempt(s), backstop in ${WS_WAKE_BACKSTOP}s: $reason" >> "$WAKE_LOG"
      rm -f "$output"
      exit 0
    fi
  fi
  fail_delivery "$id" "$recurring" "$session" "$url" "$reason" "$message"
  echo "$(now_local) $id FAILED via $send: $reason" >> "$WAKE_LOG"
  rm -f "$output" "$WAKE_DIR/$id.backstop"
  exit 1
}

list_wakes() {
  local job id any=false recurring next until
  for job in "$WAKE_DIR"/*.job; do
    [ -f "$job" ] || continue
    id=$(basename "$job" .job); any=true
    recurring=$(hold_field "$job" recurring)
    if [ "$recurring" = true ]; then
      next=$(next_run "$id"); until=$(hold_field "$job" until)
      printf '%s  %s  %s  every %s%s%s: %s\n' "$id" "$(wake_state "$id")" "$(hold_field "$job" session)" \
        "$(hold_field "$job" every)" "${next:+ (next $next)}" "${until:+ (until $until)}" \
        "$(one_line "$(cut -c1-70 "$WAKE_DIR/$id.msg")")"
    else
      printf '%s  %s  %s  %s: %s\n' "$id" "$(wake_state "$id")" "$(hold_field "$job" session)" "$(hold_field "$job" when)" "$(one_line "$(cut -c1-70 "$WAKE_DIR/$id.msg")")"
    fi
  done
  $any || echo "no wake pending for $SLUG"
  if [ -s "$FAILED" ]; then echo "$(wc -l < "$FAILED") undelivered: ws wake failed"; fi
}

cancel_wake() {
  local id="${1:-}" unit recurring
  [ -n "$id" ] || usage
  [[ $id =~ ^[0-9A-Za-z-]+$ ]] && [ -f "$WAKE_DIR/$id.job" ] || die "no wake $id"
  unit=$(unit_of "$id"); recurring=$(hold_field "$WAKE_DIR/$id.job" recurring)
  if [ "$recurring" = true ]; then
    # A persistent timer and its unit files, unlike a transient one, outlive a stop.
    remove_units "$id"
  else
    # Either unit may be gone already: a fired timer, or a reboot.
    systemctl --user stop "$unit.timer" "$unit.service" 2>/dev/null || true
  fi
  systemctl --user stop "$(unit_of "$id")-backstop" >/dev/null 2>&1 || true
  rm -f "$WAKE_DIR/$id.job" "$WAKE_DIR/$id.msg" "$WAKE_DIR/$id.out" "$WAKE_DIR/$id.backstop" "$WAKE_DIR/$id.env"
  echo "wake $id cancelled"
}

show_failed() {
  if [ "${1:-}" = --clear ]; then
    ( flock 9; rm -f "$FAILED" ) 9>"$FAILED.lock"
    echo "wake.failed cleared; re-send one with: ws wake <session> \"<message>\""
    return
  fi
  if [ -s "$FAILED" ]; then
    awk -F'\t' '{printf "%s %s to %s at %s\n  why: %s\n  message: %s\n  resend: ws wake %s --allow-orphan \"%s\"\n", $1, $2, $3, $4, $5, $6, $3, $6}' "$FAILED"
  else echo "no undelivered wake for $SLUG"; fi
}

# Printed by cold start: a wake that did not arrive is a message nobody has read.
status_lines() {
  local job id
  if [ -s "$FAILED" ]; then
    awk -F'\t' -v n="$(wc -l < "$FAILED")" -v slug="$SLUG" 'END {printf "  WAKE FAILED: %d undelivered, newest %s to %s: %s (runs/%s/wake.failed; ws wake failed shows them, --clear after resending)\n", n, $1, $3, substr($6, 1, 70), slug}' "$FAILED"
  fi
  for job in "$WAKE_DIR"/*.job; do
    [ -f "$job" ] || continue
    id=$(basename "$job" .job)
    if [ "$(wake_state "$id")" = LOST ]; then
      echo "  WAKE LOST: $id to $(hold_field "$job" session), its timer is gone: $(one_line "$(cut -c1-70 "$WAKE_DIR/$id.msg")") (ws wake cancel $id)"
    fi
  done
}

case "${1:-}" in
  list) list_wakes ;;
  cancel) shift; cancel_wake "$@" ;;
  failed) shift; show_failed "$@" ;;
  status-lines) status_lines ;;
  fire) shift; fire "${1:?fire needs an id}" ;;
  "") usage ;;
  *) schedule "$@" ;;
esac
