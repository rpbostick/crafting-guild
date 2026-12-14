# OpenCode 2.x instructions

Read this when `WS_OPENCODE_LINE=2`, which `opencode --version` reports as `opencode v2.x`. The 1.x line is
[opencode-1x.md](opencode-1x.md); the sources and unresolved rows are in [opencode-2-api.md](opencode-2-api.md).

## Shell

- The tool and its permission action are `shell`; `bash`, `write` and `patch` are not V2 action names (`edit` and
  `subagent` replace them). A deny rule names `action: "shell"`.
- A foreground call defaults to two minutes; `timeout` is milliseconds, and `background: true` has no timeout unless one
  is set.
- A 2.x builder's deny guard is `scripts/opencode-plugins-2x/deny-guard.js`; it checks `event.tool` against `shell`
  (and the 1.x spelling) and reads `event.input.command`.

## Flags

- `opencode run --format json` keeps the `step_start`, `text` and `step_finish` shapes.
- There is no `--pure`, `--attach` or `--variant`. A private server is `--standalone`; a client attaches with
  `--server <url>` (Basic auth `opencode:<OPENCODE_PASSWORD>`), and a variant is `-m provider/model#variant`.
- `opencode models` lists every model; it takes no provider argument and has no `--verbose`.
- A default `opencode run` uses a shared background service. The service caches the config of its first start, so a
  per-run `OPENCODE_CONFIG_CONTENT` is ignored until the service stops or the run uses `--standalone`.

## Plugins

- A plugin default-exports a V2 definition with a stable `id` and `setup(ctx)` (or an Effect `effect`); it registers
  hooks through the context and returns a cleanup function. The workspace plugins call `Plugin.define` from
  `@opencode/plugin`; the 2.2.7 binary resolves that bare import itself, so `.opencode/package.json` does not need to
  list the package (a direct `node` import of the same files does, which is why the check substitutes an identity stub).
- Hooks in use: `ctx.tool.hook("execute.before", event)` with `event.tool`/`event.input`;
  `ctx.session.hook("context", event)` and push `{ type: "text", text }` onto `event.system`;
  `ctx.session.hook("compaction", event)`; `ctx.permission.hook("evaluate", event)`.
- Events arrive through `ctx.event.subscribe({ types, signal })` as `{ id, created, type, data }`. The names are
  `permission.asked`, `permission.replied`, `session.retry.scheduled`, `session.execution.failed`,
  `session.tool.called`, `session.tool.success`, `session.tool.failed`, `session.compaction.started`,
  `session.compaction.delta`, `session.compaction.ended`, `session.compaction.failed`.
- The config key is `plugins`. V2 discovers plugin files and package directories under `.opencode/plugins/`, and
  config documents, from the starting directory upward, including a worktree's and its parent checkout's; there is no
  switch to turn discovery off. A configured entry must be a directory, which V2 loads as one module (its `index.js`):
  a loose `.js` file or a `file://` URL is not loaded. The workspace's builder plugins are the package
  `scripts/opencode-plugins-2x/`, whose `index.js` composes the deny guard, run-events and the system dump so one
  directory supplies all three; a builder names it absolutely in its config, so it loads in every project worktree. The orchestrator's plugins
  are `.opencode/plugins-2x/`, whose `index.js` composes `cold-start-2x.js` and `reply-log-2x.js`; `ws oc` names that
  directory in `runs/<slug>/oc.config.json`, and `.opencode/plugins/` holds no plugin file, so discovery on either line
  finds nothing to reject.
- The reply log is `.opencode/plugins-2x/reply-log-2x.js`: `session.text.ended` carries `data.text` (with `sessionID`,
  `assistantMessageID` and `ordinal`) but the event is read-only, so it saves the reply and its dated entry and cannot
  add the `━━ HH:MM ━━` banner. The reply-time check is retired on this line: no hook can append its warning to the
  visible reply, so the warning is not shown inline (`scripts/reply-time-check.sh` still runs on demand).
- A 2.x builder's event record is `scripts/opencode-plugins-2x/run-events.js`; it maps the `data` payloads onto the
  field names `scripts/opencode_run.py` and `scripts/check-result.sh` read. `system-dump.js` writes the first
  request's system parts to `<name>.system.txt` beside the run log, with a character count per part, so the
  instruction set a run carries is a file rather than a guess; it only reads `event.system`.

## Launchers

- `ws oc` on 2.x starts a private server for the session instead of moving the one background service: it takes the
  first free port from `WS_OC_PORT`, starts `opencode serve --port <p> --hostname 127.0.0.1` with `OPENCODE_CONFIG`,
  `OPENCODE_CONFIG_CONTENT` and a generated `OPENCODE_PASSWORD`, logs to `runs/<slug>/server.log`, and waits (bounded
  by `WS_OC_SERVER_WAIT`, 30 s by default) for `GET /api/config` to answer 200 with that password. It records
  `runs/<slug>/oc.port`, `runs/<slug>/oc.password` (mode 0600) and `runs/<slug>/server.pid`, then attaches the TUI
  with `OPENCODE_PASSWORD=<password> opencode --server http://127.0.0.1:<p>`. The per-session config
  (`runs/<slug>/oc.config.json`) adds `lessons/opencode-2.md` to the project's instruction list, so a 2.x session is
  briefed with the `shell`/`--standalone` surface; `GET /api/config` on the private server carries it, and its plugin
  package (`.opencode/plugins-2x` through `plugins`) loads in that server. When the TUI exits the launcher's trap
  stops the server it started and removes the port, password and pid records only while they still name that server,
  so a second tab started with `--force` keeps its own records; a launch after a crash prunes a recorded server before
  either the private or the shared path starts. Two sessions therefore run side by side, each with its own port,
  password and config.
- `WS_OC_SESSION_SERVER=0` keeps the old shared-service path: `opencode service set port <p>`, `opencode service
  restart` with the per-session config, then the TUI against the service. That path is the fallback, not the default:
  a private server that does not answer within the bounded wait is stopped and the launch continues on the shared
  service with one warning that names it. The shared service is still one per user, so that path (`WS_OC_SESSION_SERVER=0`
  or a failed private start) refuses to start while another project's tab (or a chat tab, which takes the same
  service) is live, names that project, its pid and start time, and exits 3: a second launch there would set the
  service's port and restart it with its own config, leaving the first session's TUI attached to a service now
  configured for another project and its next turn carrying the other project's `WS_PROJECT` and
  `OPENCODE_CONFIG`. `--force` does not bypass that refusal, and the refusal names `bin/ws --project <other>` for
  another project's work that needs no separate session, or asks to close the chat tab when that is the live one.
  The private default needs no such refusal, because the two sessions never share a process.
- `ws oc` refuses to start while another tab of the same project is live, from the launcher's own records and never
  from the process table: a start writes `runs/<slug>/tab.<pid>` holding that pid's start time (`ps -o lstart=`) before
  it starts the client, so the record names the launcher the client runs under. The guard reads the records, keeps one
  only while `/proc/<pid>` exists, its state is not a zombie and its start time is the one written, and deletes the
  rest. It prints one line per live tab, `pid <n>, started <time>`, and exits 3, because two tabs on one project
  overwrite `runs/<slug>/session.id` and the private records; `--force` starts one anyway with the same lines as
  warnings. A process scan cannot stand in for this: a project's own server and every child of its client carry the
  same `WS_PROJECT`, and the shared fallback's service carries whichever project last restarted it. A client started
  from inside a session is therefore a tab like any other, and `--force` is what opens a deliberate second one.
- A builder and a review run with `--standalone`, so `OPENCODE_CONFIG_CONTENT` is read afresh instead of the
  background service's cached first config. Both name the workspace's `scripts/opencode-plugins-2x` package in
  `plugins`, so the deny guard and run-events load even in a project worktree with no `.opencode/plugins`; a builder's
  `--effort` becomes `-m provider/model#variant`.
- A review has no `--pure`, and V2 would load the branch's own `.opencode/plugins` and `opencode.json` if the review
  started in its worktree. A 2.x review therefore runs from the workspace: only the workspace's plugins and config
  load, the read-only config grants `external_directory` for the branch's worktree, and the prompt gives the branch's
  files by absolute path. It sets `WS_RUN_EVENTS` to its own event file, which makes the reply-log plugin return early
  and gives run-events a place to write; its config still denies every writing tool.
- A wake posts `{"text": <message>}` to `POST <url>/api/session/<id>/prompt` with Basic auth
  `opencode:<OPENCODE_PASSWORD>`, so the turn stays interactive and a question it asks renders in the tab's TUI. A 2.x
  fire uses the session API only while the tab that armed it is still open (WS_WAKE_SEND forces either send); a tab that has closed — by a dead record or
  by a clean exit that removed its records — sends through `opencode run`, whose turn cannot ask. A shell that is not a
  tab (a plain `opencode` TUI, cron) has no identity of its own, so the API send stays unless a tab record naming the session shows it dead. A tab on its own private server (the default) exports the identity and the cold-start plugin records `tabs/<pid>.session`, so a wake after it closes — by a dead record or by a clean exit that removed its records — takes the run send; `ws chat` does the same on both its paths, exporting the identity before the service restart. `ws oc` on the 2.x shared-service fallback keeps no identity in the service, so the tool shell that arms a wake, a child of the server and not the TUI, has none: no tab record is written and its wakes keep the API send after the tab closes; `ws sessions --record <pid>` names the tab, and a wake turn that asks cannot render until its tab is open. An arm to a session whose recorded tab is closed is refused before any timer is written, unless `--allow-orphan` (or `WS_WAKE_ALLOW_ORPHAN=1`) is given; the refusal is recorded in `runs/<slug>/wake.failed`, and `ws wake failed`'s resend command carries `--allow-orphan`. A 200 records delivery; any other status is a failed delivery. `WS_WAKE_SEND=run` keeps the old
  `opencode run --server <url> --session <id> --format json -- <message>` send, which cannot offer the question tool.
  `OPENCODE_PASSWORD` is read from the environment, and `OPENCODE_SERVER_PASSWORD` is also accepted and forwarded, so
  a wake configured with the name the help and the 1.x path use still authenticates on 2.x. The username is always
  `opencode`; `OPENCODE_SERVER_USERNAME` is ignored. A session that started its own server is named by `runs/<slug>/oc.password`, and `wake_url` prefers its
  `runs/<slug>/oc.port`; a wake reads that file when it is armed and again when it fires, because a reopened tab gets
  a new password. Without that file the old order returns: the service writes its password to
  `$XDG_STATE_HOME/opencode/service.json` (mode 0600); when neither variable is set, `scripts/wake.sh` reads it there
  (`scripts/oc-service-password.sh`) and `ws oc` exports it for the session it starts. The value stays in the environment: a transient unit gets `--setenv=NAME`, a recurring one a
  0600 `EnvironmentFile` under `runs/<slug>/wake/`. A watchdog's unit carries the same copy in
  `runs/<slug>/chain-watch.env` (mode 0600, `WS_WAKE_FALLBACK_PASSWORD`) only as a fallback: its wake is scheduled
  when the timer fires and reads the password from the state file then, so a value that changed is not shadowed by
  the copy the arm wrote. The same file carries the arming tab's `WS_TAB_PID`, `WS_TAB_SLUG` and
  `OPENCODE_SESSION_ID`, which the unit loads with `EnvironmentFile=` so the stop notice reaches that tab rather than
  the one that last wrote `session.id` and `oc.*`; `check` reads the file too for a direct run. `--disarm` and a
  finished chain delete the file.
  On 2.2.7 a restart does not regenerate the password: in a throwaway `XDG_*` prefix it held the same value (same
  sha256, first and last characters and length; only `pid` changed) after a fresh start, two restarts, a stop and a
  enter, and a deleted `service.json`, so an arm-time copy stays current and the fallback is not reached in normal
  use. A private session's password is generated per launch, which is why a default wake resolves it again at fire.

## Server

- The API is under `/api`: `POST /api/session`, `POST /api/session/:sessionID/message`, `POST /api/session/:sessionID/prompt`, `GET /api/skill`, `GET /api/tool`,
  `GET /api/event`, `POST /api/websearch`. On 2.2.7 `POST /session` and `GET /skill` answer 405; `GET /tool` still
  serves the web UI HTML.
- A web search runs through one of five third-party providers (Exa, Firecrawl, Parallel, Tavily, TinyFish), never
  through the model provider: `POST /api/websearch` answers 400 `websearch_provider_required` until
  `websearch.provider` and that provider's API key are set, and a headless session's `websearch` tool call then
  ends with `Web search cancelled` instead of searching. A web fetch needs no provider.
- `GET /api/experimental/migration/v1` reports V1-to-V2 session-history migration progress.
- `OPENCODE_PASSWORD` sets the password; the username is always `opencode`. `OPENCODE_SERVER_USERNAME` is ignored.
- The database is `~/.local/share/opencode/opencode.db` (or `OPENCODE_DB`); the 1.x/2.x migration direction is not
  stated by a page.
