#!/usr/bin/env bash
# List the OpenCode conversations the workspace project's server knows, and prune the old ones that no live tab, wake
# or background job names. The list comes from GET /api/session, because that object carries time.busy and
# time.updated; `opencode session list` does not carry all of them. A delete is backed up with the client's own
# `session export` first, so `session import` can restore the same id.
# Usage: sessions-list.sh [--project <slug>] [--slug <slug>] [--prune [--yes] [--older-than <days>]] [--brief]
#        sessions-list.sh [--project <slug>] --record <pid> [<session-id>]
set -uo pipefail
. "$(dirname "$0")/lib.sh"

usage() {
  cat <<'USAGE'
ws sessions [--slug <slug>] [--prune [--yes] [--older-than <days>]]
  List the OpenCode conversations in the workspace project: open when a live tab's tabs/<pid>.session names one
  or a turn is running (time.busy with no later time.idle), orphan otherwise. A live tab with no record shows as a
  tab line. --prune needs --slug and deletes only orphans whose directory is under that project's PROJECT_PATH, that
  are older than --older-than days (default 7), and that no live tab, armed wake, running ws bg job or keep-sessions
  file names; each is exported to runs/<slug>/deleted-sessions/<id>.json before the delete (the export holds that
  session; the client removes its child sessions with it, and the children are not exported). --yes deletes;
  without it the candidates are printed and nothing is deleted.
ws sessions --record <pid> [<session-id>]
  Write runs/<slug>/tabs/<pid>.session for a live tab: the caller's OPENCODE_SESSION_ID, or an id another shell knows.
  A chat tab's pid selects runs/chat/tabs/<pid>.session (--project chat names it too). This is the remedy for a 2.x
  project tab on the shared-service fallback, whose plugin runs in the service with the user home and cannot write the
  record itself.
USAGE
}

project=""; slug=""; prune=false; yes=false; older="7"; brief=false
record=false; record_pid=""; record_id=""; record_id_set=false
while [ $# -gt 0 ]; do
  case "$1" in
    --project) project="${2:?--project needs a slug}"; shift 2 ;;
    --slug) slug="${2:?--slug needs a slug}"; shift 2 ;;
    --prune) prune=true; shift ;;
    --yes) yes=true; shift ;;
    --older-than) older="${2:?--older-than needs days}"; shift 2 ;;
    --brief) brief=true; shift ;;
    --record) record=true; record_pid="${2:?--record needs a tab pid}"; shift 2
              if [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; then record_id="$1"; record_id_set=true; shift; fi ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown flag $1 (ws sessions --help)" ;;
  esac
done
case "$older" in ''|*[!0-9]*) die "--older-than takes a whole number of days, not '$older'" ;; esac
older=$((10#$older))
$prune && [ -z "$slug" ] && die "--prune needs --slug <slug>; a cleanup touches one project's conversations"
$record && $prune && die "--record and --prune exclude each other; record first, then prune"

# A caller may point RUNS at a scratch directory: load_project would overwrite it, so this reads the conf directly and
# keeps the override. The selected project supplies the server, password and export directory; --slug selects the
# project whose PROJECT_PATH bounds a prune.
runs_override="${RUNS:-}"
# A chat tab has no project conf and its records live in runs/chat, the directory ws chat writes. --record selects
# chat when it names --project chat, or when no project is named and the pid is a live chat tab; every other command
# still resolves a registered project.
record_chat=false
if $record; then
  case "$record_pid" in ''|*[!0-9]*) die "--record takes a tab pid, not '$record_pid'" ;; esac
  named="${slug:-$project}"
  if [ "$named" = chat ]; then
    record_chat=true
  elif [ -z "$named" ] && oc_tab_live chat "$record_pid"; then
    record_chat=true
  fi
fi
if $record_chat; then
  SLUG=chat
  PROJECT_PATH=""
  RUNS="${runs_override:-$WS/runs/chat}"
else
  SLUG=$(resolve_slug "${slug:-$project}") || exit 1
  [ -f "$WS/projects/$SLUG.conf" ] || die "unknown project '$SLUG' (see projects/)"
  PROJECT_PATH=""
  # shellcheck source=/dev/null
  . "$WS/projects/$SLUG.conf"
  PROJECT_PATH="${PROJECT_PATH%/}"
  [ -n "$PROJECT_PATH" ] || die "projects/$SLUG.conf has no PROJECT_PATH"
  RUNS="${runs_override:-$WS/runs/$SLUG}"
fi

# The workspace project is one per git repository, so the main checkout and every worktree are in scope even though a
# session keeps the directory it was created in. --slug narrows a prune to that project's checkout.
workspace_scope() {
  local common
  common=$(git -C "$WS" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || { printf '%s\n' "$WS"; return; }
  dirname "$common"
}
if [ -n "$slug" ]; then scope="$PROJECT_PATH"; else scope=$(workspace_scope); fi
scope="${scope%/}"

# The server's password, in the order wake_url resolves the server: the caller's own tab, the project's private server,
# then the shared service. The environment wins so a shared-service tab (whose password is exported) never reads a
# different file. The value stays in the environment, never on a command line.
sessions_password() {
  local tab file
  tab=$(oc_caller_tab_pid "$SLUG" 2>/dev/null) || tab=""
  if [ -n "$tab" ]; then
    for file in "$WS_TAB_RUNS_ROOT/$SLUG/tabs/$tab.password" "$RUNS/tabs/$tab.password"; do
      if [ -s "$file" ]; then head -n 1 "$file"; return 0; fi
    done
  fi
  if [ -n "${OPENCODE_PASSWORD:-}" ]; then printf '%s\n' "$OPENCODE_PASSWORD"; return 0; fi
  if [ -n "${OPENCODE_SERVER_PASSWORD:-}" ]; then printf '%s\n' "$OPENCODE_SERVER_PASSWORD"; return 0; fi
  if [ -s "$RUNS/oc.password" ]; then head -n 1 "$RUNS/oc.password"; return 0; fi
  "$WS/scripts/oc-service-password.sh" 2>/dev/null || true
}

# GET /api/session returns only one page unless ?limit=N is given. Ask for more than the workspace store holds, and
# report a count at the ceiling as possibly truncated rather than as the whole store.
sessions_limit="${WS_SESSIONS_LIMIT:-10000}"
case "$sessions_limit" in ''|*[!0-9]*) die "WS_SESSIONS_LIMIT takes a whole number, not '$sessions_limit'" ;; esac
sessions_limit=$((10#$sessions_limit))

# GET /api/session?limit=N. Curl's `-K -` keeps the password off the command line, the same shape
# oc_start_session_server uses. A failed request is not an empty list: it prints the reason and returns 1 so the caller
# can fail loud.
fetch_sessions() { # <list-url> <password> <timeout-seconds>
  local list_url="$1" password="$2" timeout="$3" body
  if [ -n "$password" ]; then
    body=$(printf 'user = "opencode:%s"\n' "$password" \
      | curl -fsS --max-time "$timeout" -K - "$list_url") \
      || { echo "GET $list_url failed (server down, or the password was refused)" >&2; return 1; }
  else
    body=$(curl -fsS --max-time "$timeout" "$list_url") \
      || { echo "GET $list_url failed (server down)" >&2; return 1; }
  fi
  printf '%s' "$body"
}

# One tab-separated row per session: id, title, directory, time.updated (ms), busy. A time.updated that is missing or
# not a number is an error, not a session with age zero. A busy marker is time.busy set with no later time.idle.
parse_sessions() { # <json>
  printf '%s' "$1" | jq -r '
    (if type == "array" then .
     elif (type == "object" and (.data | type) == "array") then .data
     else error("GET /api/session did not return an array") end)
    | .[] as $session
    | [ ($session.id | if type == "string" then . else error("a session has no id") end),
        ($session.title // "" | tostring | gsub("[\t\r\n]"; " ")),
        (($session.location.directory // $session.directory)
          | if type == "string" then (if length > 1 then sub("/+$"; "") else . end)
            else error("session \($session.id) has no directory") end),
        (($session.time.updated // error("session \($session.id) has no time.updated"))
          | if type == "number" then floor else error("session \($session.id) has no numeric time.updated") end),
        (if (($session.time.busy // null) != null and (($session.time.idle // 0) <= $session.time.busy)) then "busy" else "" end)
      ] | @tsv'
}

# One line per live tab recorded in any project: project, pid, started. oc_live_tabs deletes a stale record.
live_tabs() {
  local dir project tabs pid started
  for dir in "$WS_TAB_RUNS_ROOT"/*/; do
    [ -d "$dir" ] || continue
    project="${dir%/}"; project="${project##*/}"
    tabs=$(oc_live_tabs "$project")
    [ -n "$tabs" ] || continue
    while IFS=$'\t' read -r pid started; do
      [ -n "$pid" ] || continue
      printf '%s\t%s\t%s\n' "$project" "$pid" "$started"
    done <<< "$tabs"
  done
}

# Session ids named by an armed wake, a running ws bg job or a keep-sessions file, in every project. A wake job exists
# while it is armed (a cancelled or delivered one-shot is removed), and a bg job's own command line carries its
# --wake id, so both are read from the records rather than guessed.
protected_ids() {
  local job pid args file id
  for job in "$WS_TAB_RUNS_ROOT"/*/wake/*.job; do
    [ -f "$job" ] || continue
    id=$(sed -n 's/^session=//p' "$job" | head -n 1)
    case "$id" in ses_*) printf '%s\n' "$id" ;; esac
  done
  for file in "$WS_TAB_RUNS_ROOT"/*/bg/*.pid; do
    [ -f "$file" ] || continue
    pid_file_alive "$file" || continue
    pid=$(cut -d' ' -f1 "$file")
    args=$(ps -o args= -p "$pid" 2>/dev/null) || continue
    printf '%s\n' "$args" | grep -oE 'ses_[A-Za-z0-9]+' || true
    if [ -s "${file%.pid}.wake" ]; then
      id=$(head -n 1 "${file%.pid}.wake")
      case "$id" in ses_*) printf '%s\n' "$id" ;; esac
    fi
  done
  for file in "$WS_TAB_RUNS_ROOT"/*/keep-sessions "$RUNS/keep-sessions"; do
    [ -f "$file" ] || continue
    awk 'NF && $1 !~ /^#/ {print $1}' "$file"
  done
}

# The path a refusal names: relative to the workspace when it is there, absolute otherwise.
display_path() {
  case "$1" in "$WS"/*) printf '%s\n' "${1#"$WS"/}" ;; *) printf '%s\n' "$1" ;; esac
}

# Record a conversation for a live tab, in a project or in the chat tab. The caller's own id is the normal source; the
# explicit form is for a tab whose conversation another shell knows, so that shell needs no OPENCODE_SESSION_ID. The
# record is replaced atomically and only a live tab of the selected project (or chat) is accepted, the same
# oc_live_tabs test the listing and the guard read.
if $record; then
  if $record_id_set; then
    sid="$record_id"
  else
    [ -n "${OPENCODE_SESSION_ID:-}" ] \
      || die "ws sessions --record needs OPENCODE_SESSION_ID in the caller, or <pid> <session-id> when another shell knows it"
    sid="$OPENCODE_SESSION_ID"
  fi
  [[ $sid =~ ^ses_[A-Za-z0-9]+$ ]] || die "not a session id: '$sid' (OpenCode's look like ses_...)"
  oc_tab_live "$SLUG" "$record_pid" || die "pid $record_pid is not a live tab of $SLUG; nothing recorded"
  record_dir="$RUNS/tabs"; record_file="$record_dir/$record_pid.session"; record_tmp="$record_file.tmp.$$"
  mkdir -p "$record_dir" || die "cannot create $record_dir"
  ( umask 077; printf '%s\n' "$sid" > "$record_tmp" ) \
    || { rm -f "$record_tmp"; die "cannot write $record_tmp"; }
  chmod 600 "$record_tmp" || { rm -f "$record_tmp"; die "cannot restrict $record_tmp to its owner"; }
  mv -f "$record_tmp" "$record_file" || { rm -f "$record_tmp"; die "cannot move $record_tmp into place"; }
  printf 'recorded %s for tab pid %s; %s now maps to it\n' "$sid" "$record_pid" "$(display_path "$record_file")"
  exit 0
fi

# Read the API once, then build the tab map. A live tab whose session record is missing (a shared, chat or 1.x tab) is
# kept in tab_rows; the prune refuses while any of them exists because nothing can tell which conversation it shows.
url=$(wake_url) || exit 1
password=$(sessions_password) || password=""
sessions_json=$(fetch_sessions "$url/api/session?limit=$sessions_limit" "$password" "${WS_SESSIONS_TIMEOUT:-5}") || {
  if $brief; then echo "sessions: unknown (ws sessions --prune --slug $SLUG)"; exit 0; fi
  die "cannot read the session list from the project server"
}
parsed=$(parse_sessions "$sessions_json") || die "cannot parse GET /api/session"
session_rows=()
while IFS= read -r line; do [ -n "$line" ] && session_rows+=("$line"); done <<< "$parsed"
sessions_seen=${#session_rows[@]}
if [ "$sessions_seen" -ge "$sessions_limit" ]; then
  echo "sessions: $sessions_seen session(s) received at the limit of $sessions_limit; the list may be truncated, raise WS_SESSIONS_LIMIT" >&2
fi

declare -A mapped_pid=() mapped_port=() mapped_project=() seen=()
tab_rows=()
while IFS=$'\t' read -r tab_project tab_pid tab_started; do
  [ -n "$tab_pid" ] || continue
  session_file="$WS_TAB_RUNS_ROOT/$tab_project/tabs/$tab_pid.session"
  port_file="$WS_TAB_RUNS_ROOT/$tab_project/tabs/$tab_pid.port"
  port=""
  if [ -s "$port_file" ]; then port=$(head -n 1 "$port_file")
  elif [ -s "$WS_TAB_RUNS_ROOT/$tab_project/oc.port" ]; then port=$(head -n 1 "$WS_TAB_RUNS_ROOT/$tab_project/oc.port")
  fi
  tab_session=""
  if [ -s "$session_file" ]; then
    tab_session=$(head -n 1 "$session_file")
    case "$tab_session" in ses_[A-Za-z0-9]*) ;; *) tab_session="" ;; esac
  fi
  if [ -n "$tab_session" ]; then
    mapped_pid[$tab_session]="$tab_pid"
    mapped_port[$tab_session]="$port"
    mapped_project[$tab_session]="$tab_project"
  else
    tab_rows+=("$tab_project"$'\t'"$tab_pid"$'\t'"$port"$'\t'"$session_file"$'\t'"$tab_started")
  fi
done < <(live_tabs)

# Count the orphans under the scope for the cold-start line. A mapped or busy session is open; a session from another
# project is not this project's business.
orphans=0
for row in ${session_rows[@]+"${session_rows[@]}"}; do
  IFS=$'\t' read -r sid title dir updated busy <<< "$row"
  [ -n "${mapped_pid[$sid]:-}" ] && continue
  [ "$busy" = busy ] && continue
  case "$dir/" in "$scope"/*) ;; *) continue ;; esac
  orphans=$((orphans + 1))
done
if $brief; then
  open_tabs=${#tab_rows[@]}
  open_tabs=$((open_tabs + ${#mapped_pid[@]}))
  [ "$open_tabs" -gt 0 ] || [ "$orphans" -gt 0 ] || exit 0
  printf 'sessions: %d session(s) seen, %d open tab(s), %d orphan(s) (ws sessions --prune --slug %s)\n' \
    "$sessions_seen" "$open_tabs" "$orphans" "$SLUG"
  exit 0
fi

# Print the list in the server's order (newest first). A mapped session shows its pid and port; a running turn adds
# `(busy)`. A live tab with no record prints as a tab line naming the file whose id would make it map.
for row in ${session_rows[@]+"${session_rows[@]}"}; do
  IFS=$'\t' read -r sid title dir updated busy <<< "$row"
  case "$dir/" in "$scope"/*) ;; *) continue ;; esac
  when=$(date -d "@$(( updated / 1000 ))" '+%Y-%m-%d %H:%M' 2>/dev/null) || when="$updated"
  if [ -n "${mapped_pid[$sid]:-}" ]; then
    if [ "$busy" = busy ]; then label="open (busy)"; else label="open"; fi
    printf '%-12s %s  pid %s port %s  "%s"  %s  updated %s\n' \
      "$label" "$sid" "${mapped_pid[$sid]}" "${mapped_port[$sid]:-?}" "$title" "$dir" "$when"
    seen[$sid]=1
  elif [ "$busy" = busy ]; then
    printf '%-12s %s  "%s"  %s  updated %s\n' "open (busy)" "$sid" "$title" "$dir" "$when"
    seen[$sid]=1
  else
    printf '%-12s %s  "%s"  %s  updated %s\n' "orphan" "$sid" "$title" "$dir" "$when"
    seen[$sid]=1
  fi
done
# A live tab can name a session this server does not list (another server, or a session just deleted). It is still
# open, so name it rather than hiding it.
for sid in "${!mapped_pid[@]}"; do
  [ -n "${seen[$sid]:-}" ] && continue
  [ "${mapped_project[$sid]}" = "$SLUG" ] || continue
  printf '%-12s %s  pid %s port %s  (not in this server list)\n' \
    "open" "$sid" "${mapped_pid[$sid]}" "${mapped_port[$sid]:-?}"
done
for row in ${tab_rows[@]+"${tab_rows[@]}"}; do
  IFS=$'\t' read -r tab_project tab_pid port session_file tab_started <<< "$row"
  printf 'tab          pid %s port %s  no session record; write %s (started %s)\n' \
    "$tab_pid" "${port:-?}" "$(display_path "$session_file")" "${tab_started:-unknown}"
done

$prune || exit 0

if [ ${#tab_rows[@]} -gt 0 ]; then
  for row in "${tab_rows[@]}"; do
    IFS=$'\t' read -r tab_project tab_pid port session_file tab_started <<< "$row"
    echo "prune refused: live tab pid $tab_pid ($tab_project) has no recorded session; on a 2.x or chat tab run ws sessions --record $tab_pid, or write $(display_path "$session_file") with that conversation's id" >&2
  done
  echo "prune refused: nothing was deleted. A delete is exported to ${RUNS#"$WS"/}/deleted-sessions/<id>.json first; that export holds the session itself, and its child sessions go with it." >&2
  exit 1
fi

declare -A protected=()
while IFS= read -r id; do
  [ -n "$id" ] && protected[$id]=1
done < <(protected_ids)

now_ms=$(date +%s%3N)
cutoff_ms=$(( now_ms - older * 86400000 ))
candidates=()
for row in ${session_rows[@]+"${session_rows[@]}"}; do
  IFS=$'\t' read -r sid title dir updated busy <<< "$row"
  [ -n "${mapped_pid[$sid]:-}" ] && continue
  [ "$busy" = busy ] && continue
  case "$dir/" in "$scope"/*) ;; *) continue ;; esac
  [ "$updated" -lt "$cutoff_ms" ] || continue
  [ -n "${protected[$sid]:-}" ] && continue
  candidates+=("$row")
done

echo "prune: ${#candidates[@]} of $sessions_seen session(s) seen under $scope older than $older day(s)"
for row in ${candidates[@]+"${candidates[@]}"}; do
  IFS=$'\t' read -r sid title dir updated busy <<< "$row"
  echo "  would delete $sid  \"$title\"  $dir  updated $(date -d "@$(( updated / 1000 ))" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$updated")"
done
if ! $yes; then
  echo "prune: dry run; nothing deleted (add --yes to delete)"
  exit 0
fi

mkdir -p "$RUNS/deleted-sessions" || die "cannot create $RUNS/deleted-sessions"
rc=0; deleted=0
if [ -n "$password" ]; then
  export OPENCODE_PASSWORD="$password"
  if [ -z "${OPENCODE_SERVER_PASSWORD:-}" ]; then export OPENCODE_SERVER_PASSWORD="$password"; fi
  if [ -z "${OPENCODE_SERVER_USERNAME:-}" ]; then export OPENCODE_SERVER_USERNAME=opencode; fi
fi
for row in ${candidates[@]+"${candidates[@]}"}; do
  IFS=$'\t' read -r sid title dir updated busy <<< "$row"
  export_file="$RUNS/deleted-sessions/$sid.json"
  tmp="$export_file.tmp.$$"
  if ! ( cd "$WS" && opencode session export --server "$url" "$sid" ) > "$tmp" 2> "$export_file.err"; then
    rm -f "$tmp"
    echo "prune: export failed for $sid; it was not deleted (see $(display_path "$export_file.err"))" >&2
    rc=1; continue
  fi
  if ! jq -e . "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    echo "prune: export for $sid is not JSON; it was not deleted (see $(display_path "$export_file.err"))" >&2
    rc=1; continue
  fi
  mv -f "$tmp" "$export_file" || { echo "prune: cannot save $export_file; $sid was not deleted" >&2; rc=1; continue; }
  rm -f "$export_file.err"
  if ! ( cd "$WS" && opencode session delete --server "$url" "$sid" ) >/dev/null 2> "$export_file.delete.err"; then
    echo "prune: delete failed for $sid; its export is $(display_path "$export_file")" >&2
    rc=1; continue
  fi
  rm -f "$export_file.delete.err"
  echo "deleted $sid (export: $(display_path "$export_file"))"
  deleted=$((deleted + 1))
done
echo "prune: deleted $deleted of ${#candidates[@]} candidate(s); exports under $(display_path "$RUNS/deleted-sessions")"
exit "$rc"
