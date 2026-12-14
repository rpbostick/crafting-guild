# Crafting Guild

Crafting Guild Agentic Workspace: build software with a small team of coding agents from one folder, on projects that live in other folders.

You open one orchestrator session here (Claude Code, or OpenCode with `ws oc <slug>`) and point it at a project. That session is the orchestrator: it plans, dispatches headless builders into git worktrees of the project, checks what they claim, reviews each branch once, and merges with the project's tests as the gate. Plans live in files that survive context compaction, and a cold start that takes seconds runs at every session start and after every compaction, so a resumed session never guesses.

No daemon, database or service to run: 35,288 lines of shell and JavaScript in `bin/ws` and the top-level shell/JS files under `scripts/`, 20 Python helpers of 6,626 lines, and a few pages of prose, with a self-test that runs the loop against throwaway repositories. An OpenCode orchestrator may load an optional browser MCP, and an OpenCode 2.x client keeps its own background service ([Requirements](#requirements)); the units the tool installs itself are the optional ones `ws autostart` turns on, a `ws-chain-watch-<slug>.timer` armed while a chain runs, and a `ws-wake-<slug>-<id>.timer` that `ws wake --every` repeats until its `--until` date or until it is cancelled.

## Why use it

A coding agent on its own is capable; Crafting Guild adds the layer above it for building a whole app:

- **A fresh context per step:** each task runs in its own builder and worktree, so the orchestrator never fills up and compacts.
- **A gate before main:** one review per branch, then a merge at the reviewed commit with your tests run on the merged tree; red undoes it.
- **Claims checked, limits per run:** commits and test logs are checked against the branch, then `ws teeth` proves the branch's new tests fail without its change, `ws precheck` and `ws evidence-claims` hand the reviewer the mechanical findings and the done-when claims with no evidence behind them, and the review summary repeats every evidence-claim flag, so no flag is dropped silently; `ws review` does not review a branch whose tests still pass without its change; every builder has a budget, a timeout and a memory cap.
- **Work that outlives the session:** queued steps run detached and resume after a restart, and what they did can be checked afterwards: `ws merge` runs `ws verify` on the merge it is making before the push, and `ws verify` re-reads every older merge's review, test run and reasons, while `ws orchestrator-record` totals what was committed, where a chain stopped and what was looked at.

It costs immediacy (a change is minutes, not seconds) and it is shell for one person at a terminal. Use a plain agent session, Claude Code or OpenCode, for quick fixes and line-by-line review, and the Agent SDK for services and products. [COMPARISON.md](COMPARISON.md) has the evidence and a table against Claude Code in a terminal, in VS Code, and the Agent SDK.

## How a new session picks up where the last one stopped

Nothing is kept in the model. A `SessionStart` hook runs a cold start at every session start and after every compaction. In a few seconds it prints the project's git state, the builder worktrees and runs, any running chain and previews, the last results, and the plan's **In flight right now** block, which the orchestrator rewrites at every dispatch, merge and decision. Plans, task files and lessons are files in git; results are files under `runs/`. [CONTINUITY.md](CONTINUITY.md) lists every file involved, what cold start prints, and how to keep it working.

## Requirements

- Linux or macOS with bash 4+, git with a commit identity (`user.name` and `user.email` set), `jq`, GNU `timeout` and `python3`
  - **Windows:** WSL 2 is the supported route; [docs/windows.md](docs/windows.md) covers why, and what a native port would need.
- **[OpenCode](https://opencode.ai) 2.4.5 or later, on the 2.x line, with a credential, and/or [Claude Code](https://code.claude.com) CLI 2.1.257 or later, signed in.** Either client runs builders, reviews and the orchestrator, and one is enough: `ws doctor` requires the client every configured role uses, and passes with no `claude` on PATH when `WS_AGENT=opencode` and `WS_REVIEW_AGENT` is empty. With both installed, a review picks OpenCode for a documentation-only branch and Claude for anything else; set either variable only to force a client.
- **The two OpenCode lines sit side by side.** `WS_OPENCODE_LINE` reads the major from the installed client (or takes `1` or `2` from `config.sh`). The builder and the reviewer take that line's lessons and flags; the builder also loads that line's plugins, and a review does only on 2.x, because a 1.x review passes `--pure`. `ws oc` takes that line's plugin set and, on 2.x, its lesson. `ws ask` takes that line's flags and a read-only config, with no lesson and its plugins only on 2.x. Moving a line, and what to prove before switching, is in [docs/version-upgrade.md](docs/version-upgrade.md). On 2.x `ws oc` starts a private server for each session, so two project tabs run side by side; `WS_OC_SESSION_SERVER=0` keeps the old one-shared-service path, which serves one 2.x session at a time and falls back with one warning when a private server cannot start.
- Builders (`WS_AGENT`) and reviews (`WS_REVIEW_AGENT`) each name a client. The public config leaves `WS_AGENT=claude`; `WS_AGENT=opencode` runs builders through `opencode run` and needs no Claude CLI, with `WS_OPENCODE_MODEL` choosing the model. With `WS_REVIEW_AGENT` empty, reviews use the only installed client, or choose from the branch's changed files when both are: documentation on OpenCode, anything else on Claude. `WS_REVIEW_SHADOW=opencode` adds an OpenCode shadow review. The orchestrator follows the command: `ws <slug>` starts Claude Code, `ws oc <slug>` starts OpenCode.
- Optional: systemd user scopes (Linux), so builders and previews run under a memory cap (`WS_BUILDER_MEM`, `WS_SERVE_MEM`) and a chain survives the session that started it
- Optional: `gh`, for `ws release` to attach a build to a GitHub release; `rsync`, for `ws site`

## Install

You need git with `user.name` and `user.email` set (`git config --global user.name <name>` and `git config --global user.email <id>+<login>@users.noreply.github.com`), bash 4+, `jq`, `python3`, and one client: OpenCode (`opencode --version`) or Claude Code (`claude --version`). The public config runs builders on Claude Code; an OpenCode-only install sets `WS_AGENT=opencode` as below. [Requirements](#requirements) has the full list.

```bash
git clone <this repository's URL> ~/crafting-guild
mkdir -p ~/.local/bin
ln -s ~/crafting-guild/bin/ws ~/.local/bin/ws          # or add bin/ to your PATH
bash ~/crafting-guild/scripts/selftest.sh              # checks the scripts against a throwaway repo
ws doctor                                              # checks this machine; says what to fix
```

### Run builders on OpenCode

With only OpenCode installed, put this in `~/crafting-guild/config.local.sh` (optional, sourced after `config.sh`):

```bash
WS_AGENT="opencode"                                 # builders run through `opencode run`
WS_OPENCODE_MODEL="opencode-go/deepseek-v4.1-flash" # provider/model; --model overrides it
```

`WS_REVIEW_AGENT` stays empty, so reviews run on the only installed client. The model must be listed in `WS_OPENCODE_MODEL_NAMES` with the name its privacy page uses, or the launcher refuses the run: before anything starts, `scripts/zdr-check.sh` reads that page for a 0-day retention row.

### Check a setup: `ws doctor`

`ws doctor` changes nothing in the workspace: it reads, and `--parity` works in a throwaway directory. It also runs on its own: cold start prints its failures and warnings at every session start, and `ws chain` refuses to start while a required check fails. It checks three things and prints `ok`, `warn` or `FAIL`, with a `fix:` line under each problem. It exits 1 only when something required fails, so a script can run it first.

| Checks | Required | Optional (a `warn` says what you lose without it) |
|---|---|---|
| This machine | bash 4+, git with a commit identity, jq, GNU `timeout`, python3, and Claude Code or OpenCode at or above its minimum version and signed in (a credential for OpenCode): at least one, and every configured role's client | the client no role uses; systemd user scopes (memory caps, chains that outlive the session), `gh` signed in (release assets), `rsync` (`ws site`), `shellcheck` (the selftest's lint), the `WS_BROWSER_CMD` browser |
| The workspace | the `SessionStart` hook that runs the cold start | `ws` on your PATH, lessons files under their line cap |
| The selected project (or `--project <slug>`) | its conf exists, the path is a git repository, the branch exists (a repository with no commits is named as such) | a test command (without one, merges are not gated), an `origin` remote (without one, merges stay local), `.worktrees` excluded from the project's git, a preview command |

Run it:

- **After installing**, before the first `ws init`: it finds a missing tool or an old client before a builder does.
- **On a new machine, or after an OS or client update:** a missing `jq` or a macOS `timeout` would otherwise break dispatches midway.
- **Before an unattended chain or an overnight run:** if systemd scopes are unavailable, the chain ends with the session and builders run without a memory cap. Better to know before you walk away.
- **When a run fails strangely:** the cold start missing from new sessions, merges that never push, or builders without memory caps each map to one of its lines.
- **After registering or moving a project:** it confirms the conf's path, branch, test command and remote, which `ws init` guessed.

### Install a specific version

`main` is always the newest release. This release is tagged `v2026.11.26` and has a page under Releases with its notes; earlier releases keep their SemVer tags (`v2.9.5`, `v2.4.2`), which are never moved. A branch per era (`v2`) follows the newest release of that era, so you get its fixes without its breaking changes:

```bash
git clone --branch v2026.11.26 <this repository's URL> ~/crafting-guild   # one exact release
git clone --branch v2 <this repository's URL> ~/crafting-guild            # the newest release of era 2
git -C ~/crafting-guild fetch --tags && git -C ~/crafting-guild checkout v2026.11.26   # switch an existing copy
```

### Bring your own model

Crafting Guild runs on the agent client you already pay for: a current OpenCode, or Claude Code with your own Claude subscription. The builders, the reviews and the orchestrator session all run on that client's model.

| Release | Last tested with (model, date) | Client requirement |
|---|---|---|
| 2026.11.26 | DeepSeek V4.1 Flash, 2026-11-26 | OpenCode 2.4.5 or later (2.x line), or Claude Code 2.1.257 or later (`WS_MIN_OPENCODE` in `config.sh`, `min_claude` in `scripts/doctor.sh`) |
| 2026.12.07 | DeepSeek V4.1 Flash, 2026-12-07 | OpenCode 2.4.5 or later (2.x line), or Claude Code 2.1.257 or later |
| 2026.12.14 | DeepSeek V4.1 Flash, 2026-12-14 | OpenCode 2.4.5 or later (2.x line), or Claude Code 2.1.257 or later |

The table is the record of what each release was last tested with; a new row is added at release time. On GitHub, each release page carries that release's changelog section. Claude Code is optional: an OpenCode-only install passes `ws doctor` and runs every builder, review and orchestrator session on OpenCode.

## Register a project

```bash
ws init ~/code/my-app                       # guesses the test command and tool grants
$EDITOR ~/crafting-guild/projects/my-app.conf     # check TEST_CMD, EXTRA_TOOLS, PREVIEW_CMD
ws my-app                                   # opens Claude Code here with the project attached
```

`projects/example.conf.sample` shows every key a conf can hold. A project without tests can be registered; its merges run without a gate until `TEST_CMD` is set. Then tell the orchestrator what you want built: `CLAUDE.md` and the cold-start context give it everything it needs. If you skip `ws init`, it asks which repository to work on and registers it.

## The loop

```
you:    add a hat slot to the avatar editor, with its own colour
agent:  writes plans/my-app/hats.md: three steps, each a task file
agent:  ws dispatch hats-1 plans/my-app/hats-1.md      (a builder in .worktrees/hats-1, $10 cap)
agent:  ws wait hats-1                                  (in the background; you can keep talking)
        ...
agent:  result: done, 2 commits, tests passed, log present, no denied calls
agent:  ws serve hats-1 -> http://127.0.0.1:8801/  "have a look"
you:    looks right, merge
agent:  ws review hats-1  -> merge, no blocking findings, 2 suggestions carried forward
agent:  ws merge hats-1 3f2a9c1  -> tests passed, pushed, worktree removed
```

1. **Plan** in `plans/<slug>/`: small independent steps, each a task file a builder can run cold, each with a done-when.
2. **Dispatch** one builder per step into its own worktree and branch, with a dollar budget, a wall-clock cap and a grant of exactly the commands it needs.
3. **Wait**, then read the checked result: claimed commits must exist on the branch, a claimed test log must be where it says, and denied calls are listed whether or not the builder mentions them. The builder reports each done-when item as met, partial or open, and whether it ran something to show it (observed) or reasoned it (inferred); a `done` with an item open fails the check, and observed evidence must exist in the worktree.
4. **Preview** a visible change from the worktree.
5. **Review** the whole branch once against `checklist.md`, after `ws teeth` (a branch whose tests pass without its change is not reviewed) and a mechanical precheck. `ws teeth` answers `teeth: n/a the branch changes test setup, not a test case` for a branch that edits setup files without adding a case, and `teeth: n/a the branch changes only dependency manifests or lockfiles` when every non-test change is a manifest or lockfile and no test case came with it, so neither is judged toothless. Blocking findings go back to the builder; suggestions carry forward.
6. **Merge** the reviewed SHA: the project's tests run on the merged tree, then `ws verify` checks the merge's own record; a red suite or a failed check undoes the merge, a green one pushes.
7. **Chain** sequential steps (`ws chain <queue>`), which runs 2, 3, 5 and 6 unattended and stops only for what needs a person.

Builders never push and never touch the main checkout.

Builders run on either client. `ws dispatch --agent opencode` (or `WS_AGENT="opencode"` in `config.sh`) runs `opencode run` with a `provider/model` ID, by default `WS_OPENCODE_MODEL` (`opencode-go/deepseek-v4.1-flash`). Only zero-retention models run: before anything starts, `scripts/zdr-check.sh` reads the model's Go or Zen privacy page and refuses a model whose row is not 0 days' retention, whose training cell (where the page still carries one) says anything but "Not used", or whose dated retention agreement has lapsed; a model missing from `WS_OPENCODE_MODEL_NAMES` is refused as unreadable. The same grants become OpenCode permissions (nothing left at "ask"), the budget is enforced from each step's cost, and the run ends with the same checked result, so wait, chain, review and merge work as they do for Claude.

Reviews use the only installed client, or choose OpenCode for a docs-only branch and Claude otherwise when both are installed. On an OpenCode-only install every review runs on OpenCode; set `WS_REVIEW_PASSES=2` there for two independent OpenCode passes whose blocking findings are unioned (`ws review --passes 2` does the same for one branch), though a branch whose changed files are all Markdown reviews once unless `--passes` is given. `ws review --agent opencode` (or `WS_REVIEW_AGENT="opencode"` in `config.sh`) forces the reviewer on OpenCode and gives it a read-only permission config — reads, `git diff/log/show/status`, `cat` and `ls`, nothing that writes or reaches the network — checks its JSON against the same schema, and writes the same review files merge reads. `ws review-compare <name>...` runs that review beside the Claude review on record for each branch and prints the two verdicts, their blocking counts, and how many Claude findings OpenCode names within five lines; it never merges.

The orchestrator runs on either client: `ws oc <slug>` starts OpenCode in this folder, pinned to the project and with the session's own config; on 2.x it starts a private server for the session (with `WS_OC_SESSION_SERVER=0` keeping the old shared-service path), so two project tabs run side by side. OpenCode reads `AGENTS.md`, and `opencode.json` loads the private preferences and the orchestrator lessons by reference, with session sharing disabled. Type `/cold-start` first: it prints the same session-start context Claude Code's hook injects. `bin/ws wait` and `bin/ws chain` run in the foreground with an explicit shell timeout rather than as background tasks; `docs/opencode-orchestrator.md` maps the rest and names the OpenCode page behind each choice.

## Commands

`ws help` prints them all. The main ones:

| Command | What it does |
|---|---|
| `ws <slug>` | open an orchestrator session for a registered project |
| `ws oc <slug> [args]` | open an OpenCode orchestrator session, pinned to the project (`--print` shows the command) |
| `ws chat [<dir>] [--print]` | open a conversation session with the normal tools, not a project: `agents/chat.md` is its instruction file, `OPENCODE_CONFIG_PROJECT_DISABLE=1` drops the folder's own `AGENTS.md`/`opencode.json` (the global config still applies), the edit tool is confined to the folder it was started in, and shell commands keep their normal permissions; `~/chats` by default, refused inside a registered project or its worktree |
| `ws init <path> [--tests CMD] [--branch B] [--yes] [--dry-run] [--force]` | register a project; `--dry-run` shows the conf and changes first; an existing conf is replaced only with `--force`, after a backup, keeping keys init does not write |
| `ws doctor [--parity]` | check this machine and the selected project, with a fix for each failure; `--parity` runs one schema job per agent, then several OpenCode probes (web fetch, web search, browser MCP, skill list and skill call) |
| `ws list`, `ws status [slug]`, `ws brief [--write] [--since <file>]`, `ws version` | registered projects; cold-start by hand; the status page across projects; the version |
| `ws dispatch [--budget N] [--timeout T] [--model M] [--effort E] [--temperature T] [--top-p P] [--research] [--agent claude\|opencode] [--allow RULE]... <name> <task-file>` | run a builder (`--dry-run` or `--print-prompt` to see what it would get); `--research` grants that run the client's web tools and subagents, with `agents/researcher.md` in its prompt |
| `ws wait <name>`, `ws tail <name>`, `ws runs`, `ws stop <name>` | wait for, watch, list, stop runs |
| `ws watch [--interval N] [--once] [--serve PORT]` | the live picture: builders, reviews, merges, chains, bg commands and previews with phase, elapsed, spend and last activity; what is queued and what waits on you (a page on a port with `--serve`) |
| `ws serve <name\|main> [port]`, `ws serve stop [name\|main]`, `ws serve list` | preview server from a worktree or the main checkout |
| `ws review [--agent claude\|opencode] <name>`, `ws precheck <name>` | run `ws teeth` and then review the branch (prints the verdict and the SHA to merge); the mechanical checks alone |
| `ws evidence-claims <name>` | the done-when evidence claims a script can check (the evidence-claim input to `ws review`) |
| `ws review-compare <name>...` | run an OpenCode review beside the recorded Claude one: verdicts, blocking counts, matched findings; never merges |
| `ws merge [--no-review "<reason>"] [--no-look "<reason>"] [--keep-evidence-all] <name> <sha>` | merge a reviewed branch, run the tests, verify the merge's record, push on green, clean up; the builder's `.ws-evidence/` is archived without reproducible bulk or any file over `WS_EVIDENCE_MAX_MB` (`skipped.tsv` names each, `--keep-evidence-all` copies everything) |
| `ws chain <queue>`, `ws chain-wait` | run a queue of steps unattended; wait on a running chain (exit 5 when a running status has no live chain) |
| `ws wake <session> "<message>" [--at <time>\|--when-chain-stops\|--every <OnCalendar> [--until YYYY-MM-DD]]` | send one message into an idle OpenCode session |
| `ws audit [days]` | what builders keep doing by hand, from the run logs |
| `ws release [--dry-run] [--notes T] [--no-asset]` | publish main (or its `RELEASE_PATHS`) as one audited commit on a public repository |
| `ws rollback [--dry-run] [vYYYY.MM.DD]` | put the published files back to a public release, as one new commit (files outside `RELEASE_PATHS` untouched); without a version, list the releases |
| `ws site [--dry-run]` | copy a project's published files into a site project, test, push, wait until live |
| `ws --project <slug> <command> ...` | act on a registered project other than the selected one |

## Configuration

- `config.sh`: budgets, timeouts (45m for a task marked `Track: light`, 120m otherwise), models, memory caps, timezone, preview ports, the browser command `ws serve` suggests, and `WS_ATTRIBUTION_RE` (names a merge refuses to add to a repository).
- `config.local.sh` (optional): sourced after `config.sh`, for values you keep private, such as your own names in `WS_ATTRIBUTION_RE`.
- `projects/<slug>.conf`: one per registered project (path, branch, `TEST_CMD`, `EXTRA_TOOLS`, `PREVIEW_CMD`, `POST_MERGE_CMD`, release and site settings).
- `checklist.md`, `agents/*.md`, `lessons/*.md`: the review rules, the five role sheets (builder, chat, planner, researcher, reviewer) and the lessons pasted into every prompt.

## What stays private by design

The workspace keeps your working material beside the tool, and none of it is meant to be published:

- `plans/`: plans and task files, kept here so product repositories carry only product
- `runs/`, `state/`: logs, results, reviews, builders' evidence, the selected project (gitignored)
- `projects/*.conf`: your projects' paths and settings
- `*.local.md`: `CLAUDE.local.md` (your preferences for the orchestrator) and `lessons/<role>.local.md` (lessons that name your projects, people or dates), loaded after the shared files when present
- `config.local.sh`: your private settings

`.gitignore` ignores `runs/`, `state/`, logs (`*.log`), `__pycache__/` and the generated brief files under `reports/`, so a private copy of the workspace can track the rest; add `*.local.md`, `config.local.sh`, `plans/` and `projects/*.conf` to it if you keep a public fork.

## Changing the tool

[docs/make-it-yours.md](docs/make-it-yours.md) maps what you want to change — the model, the client, the reviewer, the builders, budgets, projects, results, the bench, a release — to the files that do it and the check that proves it. [MODIFYING.md](MODIFYING.md) explains every file. After a change, `bash scripts/selftest.sh`.

## License

MIT. See [LICENSE](LICENSE).
