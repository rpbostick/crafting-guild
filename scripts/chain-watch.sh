#!/usr/bin/env bash
# Wake the orchestrator when a chain stops with no live turn. The checker is a shell script on a persistent
# systemd timer: a running chain costs no model call, and a notice missed during a suspend or reboot is repeated.
# Usage: chain-watch.sh [--project slug] [--arm|--disarm|--status]
# State: runs/<slug>/chain.notified holds "<mtime>\t<status line>" already announced, so a stop with the same text
# but a newer status file wakes again (a chain that stops, resumes and stops for the same reason).
# runs/<slug>/chain-watch.env carries the arming tab's identity (WS_TAB_PID, WS_TAB_STARTED, WS_TAB_SLUG,
# OPENCODE_SESSION_ID) so the fired wake reaches that tab instead of whichever tab last wrote the project's session.id
# and oc.* files, and so a reused pid is not mistaken for it; it also
# carries a 2.x service password as a fallback. The unit reads it through EnvironmentFile=, and check reads it too so
# a direct run behaves like the timer's service. The password is a fallback, not the source: the fired wake resolves
# the service's current password from its state file, and only an unreadable state path uses this copy. A variable
# imported with import-environment is not there for the service that fires after a reboot. --disarm removes the file.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
slug=""; if [ "${1:-}" = --project ]; then slug="${2:?--project needs a slug}"; shift 2; fi
action=check
case "${1:-}" in --arm) action=arm ;; --disarm) action=disarm ;; --status) action=status ;; "") ;; *) die "unknown argument $1" ;; esac
# A watchdog armed for a slug with no project conf would fire every five minutes for runs that no longer exist, so
# refuse instead of leaving a unit nothing can find again. The effective slug is resolved as load_project does, so
# WS_PROJECT or state/current names the project when --project is absent; only a genuinely unregistered slug refuses.
if [ "$action" = arm ]; then
  resolved=$(resolve_slug "$slug" 2>/dev/null) \
    || die "no registered project '${slug:-${WS_PROJECT:-}}' (projects/${slug:-${WS_PROJECT:-}}.conf is missing); the watchdog is not armed"
  slug="$resolved"
fi
load_project "$slug"
unit_dir="${WS_WAKE_UNIT_DIR:-}"
# A selftest path can lose WS_WAKE_UNIT_DIR (a focused case, or a child that drops it). It must then name the suite's
# scratch directory, so a test can never arm a unit in the real user unit directory.
if [ -z "$unit_dir" ] && [ -n "${WS_SELFTEST:-}" ]; then
  [ -n "${WS_SELFTEST_WAKE_UNIT_DIR:-}" ] \
    || die "selftest: WS_WAKE_UNIT_DIR or WS_SELFTEST_WAKE_UNIT_DIR must name the scratch unit directory"
  unit_dir="$WS_SELFTEST_WAKE_UNIT_DIR"
fi
unit_dir="${unit_dir:-$HOME/.config/systemd/user}"
unit="ws-chain-watch-$SLUG"
timer="$unit_dir/$unit.timer"; service="$unit_dir/$unit.service"
env_file="$RUNS/chain-watch.env"

disarm() {
  systemctl --user disable --now "$unit.timer" >/dev/null 2>&1 || true
  rm -f "$timer" "$service" "$env_file"
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  rm -f "$RUNS/chain.notified"
}

# The password variables the line's client reads, named as wake.sh names them: 2.x takes OPENCODE_PASSWORD for the
# fixed `opencode` user and still reads OPENCODE_SERVER_PASSWORD; 1.x takes the OPENCODE_SERVER_* pair. On 2.x they name
# the value the arm copies into the fallback, so the fired wake has one when the service state file is unreachable.
password_vars() {
  if [ "$(opencode_line)" = 2 ]; then printf 'OPENCODE_PASSWORD\nOPENCODE_SERVER_PASSWORD\n'; else printf 'OPENCODE_SERVER_PASSWORD\nOPENCODE_SERVER_USERNAME\n'; fi
}

# Append one variable to the unit's environment file, refusing a value systemd would re-read differently: a file it
# reads wrong makes the timer fail to authenticate on every fire with nothing in the log to say why.
env_write() { # <var> <value>
  local var="$1" value="$2"
  case "$value" in
    *$'\n'*) echo "chain-watch: the value of $var has a newline, which a systemd EnvironmentFile cannot hold; the watchdog is not armed" >&2; return 1 ;;
    *\\*|*\"*|*\'*) echo "chain-watch: the value of $var has a backslash or quote, which a systemd EnvironmentFile would read differently; the watchdog is not armed" >&2; return 1 ;;
    '#'*) echo "chain-watch: the value of $var starts with '#', which a systemd EnvironmentFile reads as a comment; the watchdog is not armed" >&2; return 1 ;;
    *[[:space:]]*) echo "chain-watch: the value of $var has whitespace, which a systemd EnvironmentFile would not read as written; the watchdog is not armed" >&2; return 1 ;;
  esac
  if [ ! -f "$env_file" ]; then
    ( umask 077; : > "$env_file" ) \
      || { echo "chain-watch: cannot write $env_file; the watchdog is not armed" >&2; return 1; }
    chmod 600 "$env_file" \
      || { echo "chain-watch: cannot restrict $env_file to its owner; the watchdog is not armed" >&2; return 1; }
  fi
  printf '%s=%s\n' "$var" "$value" >> "$env_file" \
    || { echo "chain-watch: cannot write $env_file; the watchdog is not armed" >&2; return 1; }
}

# Write the arming shell's tab identity into the environment file, so the fired check wakes that tab rather than the
# one that last wrote runs/<slug>/session.id and oc.port. A shell with no live tab record and no session id writes
# nothing; check then keeps its per-project fallback. WS_TAB_SLUG names the tab's project beside its pid, and
# WS_TAB_STARTED carries the start time tab.<pid> recorded at arm time: the fire compares it with ps, so a pid the
# system reused after the record was pruned cannot pass as the tab that armed the watchdog.
write_tab_env() {
  local tab_pid tab_started
  tab_pid=$(oc_caller_tab_pid "$SLUG" 2>/dev/null) || tab_pid=""
  if [ -n "$tab_pid" ]; then
    env_write WS_TAB_PID "$tab_pid" || return 1
    tab_started=$(head -n1 "${WS_TAB_RUNS_ROOT:-$WS/runs}/$SLUG/tab.$tab_pid" 2>/dev/null)
    [ -z "$tab_started" ] || env_write WS_TAB_STARTED "$(tab_started_to_env "$tab_started")" || return 1
    env_write WS_TAB_SLUG "${WS_TAB_SLUG:-$SLUG}" || return 1
  fi
  [ -z "${OPENCODE_SESSION_ID:-}" ] || env_write OPENCODE_SESSION_ID "$OPENCODE_SESSION_ID" || return 1
}

# Write the 2.x service fallback into the environment file. The file holds the arm-time value under
# WS_WAKE_FALLBACK_PASSWORD: a fired wake resolves the password from the service state file itself, so this copy is used
# only when that path is unreachable. A password in the environment is carried as it stands; with neither variable set,
# the service's own state file is the source, since nothing in the environment names its password. No password at all
# leaves no password line and no error: the watchdog still runs, and that wake may authenticate by hand.
write_password_file() {
  local value="" var
  local -a pvars
  mapfile -t pvars < <(password_vars)
  for var in "${pvars[@]}"; do
    [ -n "${!var:-}" ] || continue
    value="${!var}"; break
  done
  if [ -z "$value" ]; then value=$("$WS/scripts/oc-service-password.sh" 2>/dev/null) || value=""; fi
  [ -n "$value" ] || return 0
  env_write WS_WAKE_FALLBACK_PASSWORD "$value"
}

# Read the environment file into this process the way systemd's EnvironmentFile= does for the unit, without shell
# expansion: values can hold `$` or other characters a sourced file would change. A missing file is not an error; the
# fire then uses the per-project fallback. Only the variables this script writes are accepted.
# The recorded identity is exported whether that tab is live or gone. A live tab uses it as before, so wake_session and
# wake_url reach its own session and server. A closed tab's stale record is pruned first, so the wake does not refuse
# the stop notice as a closed target; the exported pid and its arm-time start time still reach the wake's own job,
# where fire_send sees a gone pid, or a reused one whose start time differs, and sends through opencode run to that
# tab's session, not an API no client renders.
# Deliberate: a missing or unreadable tab record counts as gone for the same reason it cannot name a live tab.
load_arm_env() {
  local key value tab_pid="" tab_slug="" tab_started="" session_id="" fallback_password=""
  [ -r "$env_file" ] || return 0
  while IFS='=' read -r key value; do
    case "$key" in
      WS_TAB_PID) tab_pid="$value" ;;
      WS_TAB_SLUG) tab_slug="$value" ;;
      WS_TAB_STARTED) tab_started="$value" ;;
      OPENCODE_SESSION_ID) session_id="$value" ;;
      WS_WAKE_FALLBACK_PASSWORD) fallback_password="$value" ;;
      *) continue ;;
    esac
  done < "$env_file"
  # systemd has already put any EnvironmentFile values in this process's environment, so a stale one must be cleared
  # as well as not assigned.
  unset WS_TAB_PID WS_TAB_SLUG WS_TAB_STARTED OPENCODE_SESSION_ID
  # Read the record's start time before the liveness read below can prune it: an environment file from before this
  # variable existed still has only the pid, and the record is the one place its start time survives. The value stays
  # space-free for the fired wake's environment.
  if [ -n "$tab_pid" ]; then
    [ -n "$tab_started" ] || tab_started=$(head -n1 "${WS_TAB_RUNS_ROOT:-$WS/runs}/$SLUG/tab.$tab_pid" 2>/dev/null)
    [ -z "$tab_started" ] || tab_started=$(tab_started_to_env "$tab_started")
    # Prune a closed tab's record before the wake reads it, then export the identity either way. The wake's job records
    # the pid and start time, so a gone tab, or a pid since reused, reaches fire_send's run send rather than the API.
    oc_tab_live "$SLUG" "$tab_pid" || true
  fi
  [ -z "$tab_pid" ] || export WS_TAB_PID="$tab_pid"
  [ -z "$tab_started" ] || export WS_TAB_STARTED="$tab_started"
  [ -z "$tab_slug" ] || export WS_TAB_SLUG="$tab_slug"
  [ -z "$session_id" ] || export OPENCODE_SESSION_ID="$session_id"
  [ -z "$fallback_password" ] || export WS_WAKE_FALLBACK_PASSWORD="$fallback_password"
}

# The client selector is not a secret, but a persistent unit cannot inherit the arming shell's environment and the user
# manager's memory does not survive a reboot. Write it into the same 0600 environment file the unit reads, so the wake
# this watchdog schedules launches the client the workspace names rather than `opencode` from PATH.
write_selector() {
  [ -n "${WS_OPENCODE_BIN:-}" ] || return 0
  env_write WS_OPENCODE_BIN "$WS_OPENCODE_BIN"
}

arm() {
  local pass="" var
  local -a pvars
  mkdir -p "$unit_dir"
  mapfile -t pvars < <(password_vars)
  rm -f "$env_file"
  if ! write_tab_env; then rm -f "$env_file"; return 1; fi
  if [ "$(opencode_line)" = 2 ]; then
    if ! write_password_file; then rm -f "$env_file"; return 1; fi
  else
    # 1.x has no service state file to read, so no password is written: a password in the environment is imported by
    # name, as before. The tab identity written above is still there for the unit's EnvironmentFile=.
    for var in "${pvars[@]}"; do
      if [ -n "${!var:-}" ]; then
        pass+="$var "
        systemctl --user import-environment "$var" >/dev/null 2>&1 \
          || { echo "chain-watch: import-environment $var failed; the watchdog is not armed" >&2; return 1; }
      fi
    done
  fi
  if ! write_selector; then rm -f "$env_file"; return 1; fi
  {
    echo "[Unit]"
    echo "Description=ws chain watchdog $SLUG"
    echo
    echo "[Timer]"
    echo "OnCalendar=*:0/5"
    # Persistent=true replays one missed fire after a suspend or reboot, which is exactly the stall it is for.
    echo "Persistent=true"
    echo "AccuracySec=1s"
    echo
    echo "[Install]"
    echo "WantedBy=timers.target"
  } > "$timer"
  {
    echo "[Unit]"
    echo "Description=ws chain watchdog $SLUG"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "WorkingDirectory=$WS"
    printf 'Environment="PATH=%s"\n' "$PATH"
    [ -z "$pass" ] || echo "PassEnvironment=$pass"
    [ ! -f "$env_file" ] || echo "EnvironmentFile=$env_file"
    echo "ExecStart=$WS/scripts/chain-watch.sh --project $SLUG"
  } > "$service"
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  if ! systemctl --user enable --now "$unit.timer" >/dev/null 2>&1; then
    rm -f "$timer" "$service" "$env_file"
    systemctl --user daemon-reload >/dev/null 2>&1 || true
    echo "chain-watch: could not enable the timer; the watchdog is not armed" >&2
    return 1
  fi
}

check() {
  # A live chain needs no notice. No status yet means the chain has not reported far enough to act on.
  pid_file_alive "$RUNS/chain.pid" && return 0
  [ -f "$RUNS/chain.status" ] || return 0
  local state mtime notified_mtime="" notified_state=""
  state=$(cat "$RUNS/chain.status")
  mtime=$(stat -c %Y "$RUNS/chain.status")
  # A finished chain has nobody to wake any more.
  case "$state" in done*) disarm; return 0 ;; esac
  # The same stop at the same mtime was announced already; the shell check stays quiet, so a handled stop costs
  # nothing. A newer status file with the same text is a new stop, so it wakes again.
  if [ -f "$RUNS/chain.notified" ]; then
    IFS=$'\t' read -r notified_mtime notified_state < "$RUNS/chain.notified" || true
  fi
  [ "$notified_mtime" = "$mtime" ] && [ "$notified_state" = "$state" ] && return 0
  # The timer's service gets these from EnvironmentFile=; a direct check has no systemd, so it reads the same file.
  # A missing file leaves the per-project fallback in place.
  load_arm_env
  "$WS/bin/ws" --project "$SLUG" wake current "Chain watchdog: $state
Read runs/$SLUG/chain.status and the end of runs/$SLUG/chain.log, then act." >/dev/null || return 1
  printf '%s\t%s' "$mtime" "$state" > "$RUNS/chain.notified"
}

case "$action" in
  arm) arm ;;
  disarm) disarm ;;
  status)
    if systemctl --user is-active --quiet "$unit.timer"; then
      echo "armed: $(cat "$RUNS/chain.status" 2>/dev/null || echo "no chain status")"
    else
      echo "not armed"
    fi ;;
  check) check ;;
esac
