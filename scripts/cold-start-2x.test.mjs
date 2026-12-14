// Run by scripts/selftest.sh. Loads .opencode/plugins-2x/cold-start-2x.js with plain node, calls its setup with a fake
// ctx whose session.hook records the handlers, and drives the hooks with the 2.x event shapes (a `SessionContext`
// carrying `sessionID` and a writable `system` array), against a fixture memory directory and the real
// scripts/memory-settings.sh. No model and no OpenCode binary are involved.
// Usage: node cold-start-2x.test.mjs <plugin.js> <memory-settings.sh> <temp-dir>
import assert from "node:assert/strict";
import {
  chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

delete process.env.WS_RUN_EVENTS;
delete process.env.WS_PROJECT;
const [pluginArg, settingsArg, tempRoot] = process.argv.slice(2);
// The plugin spawns the settings script with the session's directory as cwd, so both paths are made absolute here.
const pluginPath = resolve(pluginArg);
const settings = resolve(settingsArg);
const { default: plugin } = await import(pathToFileURL(pluginPath).href);

assert.equal(plugin.id, "cg.cold-start", "the plugin default-exports a 2.x definition with a stable id");
assert.equal(typeof plugin.setup, "function", "the definition registers through setup");

const work = mkdtempSync(join(tempRoot, "cold-start-2x-"));
const memoryDir = join(work, "memory");
mkdirSync(memoryDir);
const memoryFile = (name, text) => writeFileSync(join(memoryDir, name), text);
const memory = (type, body) => `---\nname: fixture\ndescription: a fixture\nmetadata:\n  type: ${type}\n---\n\n${body}\n`;

memoryFile("MEMORY.md", "- [Keep answers short](short.md) - index line\n");
memoryFile("short.md", memory("feedback", "FEEDBACK-BODY-SHORT\n**Why:** reasons"));
memoryFile("project.md", memory("project", "PROJECT-BODY-SECRET"));

const counter = join(work, "brief-runs.log");
writeFileSync(counter, "");
const coldStart = join(work, "cold-start-stand-in.sh");
writeFileSync(
  coldStart,
  `#!/usr/bin/env bash\necho run >> ${JSON.stringify(counter)}\nprintf 'BRIEF-RUN-%s SESSION-%s\\n' "$(wc -l < ${JSON.stringify(counter)})" "\${WS_SESSION_ID:-none}"\n`,
);
chmodSync(coldStart, 0o755);

// A fake ctx in the 2.x shape: session.hook(name, callback) returns a registration the plugin ignores, and the
// callback later receives one mutable event.
const load = (overrides = {}) => {
  const handlers = {};
  const ctx = {
    options: { directory: work, script: overrides.script ?? coldStart, settings: overrides.settings ?? settings },
    location: { directory: work },
    session: {
      hook: async (name, callback) => {
        handlers[name] = callback;
        return { dispose: async () => {} };
      },
    },
  };
  return { ctx, handlers };
};
const setup = async (overrides) => {
  const { ctx, handlers } = load(overrides);
  await plugin.setup(ctx);
  return handlers;
};
const systemEvent = async (handlers, sessionID) => {
  const event = { sessionID, system: [] };
  await handlers.context(event);
  return event.system;
};

process.env.WS_MEMORY_DIR = memoryDir;
process.env.WS_MEMORY_CAP = "24000";

// Every request of a session gets the brief and the memory block as { type: "text", text } system parts.
const hooks = await setup();
const first = await systemEvent(hooks, "ses_one");
assert.equal(first.length, 2, "one part for the brief and one for the memory");
assert.deepEqual(first.map((part) => part.type), ["text", "text"], "each part is a text system part");
const text = first.map((part) => part.text).join("\n");
assert.match(text, /Session-start context from scripts\/cold-start\.sh --brief/, "the brief carries its header");
assert.match(text, /BRIEF-RUN-1/, "the brief's own output is present");
assert.match(text, /SESSION-ses_one/, "the brief gets the caller's session id to leave its own line out");
assert.match(text, /index line/, "the memory index is present");
assert.match(text, /FEEDBACK-BODY-SHORT/, "a feedback body is present");
assert.doesNotMatch(text, /PROJECT-BODY-SECRET/, "a project memory's body is absent");
assert.deepEqual(await systemEvent(hooks, "ses_one"), first, "the next request reuses the cached text");
assert.equal(readFileSync(counter, "utf8").split("\n").filter(Boolean).length, 1, "the brief ran once for the session");

// A compaction is the session's second start: the text is read again onto the compaction request's system parts, and
// the summary is left to the model.
const compaction = { sessionID: "ses_one", system: [], messages: [], result: undefined };
await hooks.compaction(compaction);
assert.equal(compaction.system.length, 2, "the compaction hook adds the brief and the memory");
assert.match(compaction.system[0].text, /BRIEF-RUN-2/, "the compaction hook runs cold start again");
assert.equal(compaction.result, undefined, "the compaction hook does not replace the model's summary");
assert.deepEqual(await systemEvent(hooks, "ses_one"), compaction.system, "requests after a compaction carry the fresh text");

process.env.WS_MEMORY_DIR = "";
process.env.WS_PROJECT = "fixture-slug";
const runs = join(work, "runs", "fixture-slug");
mkdirSync(runs, { recursive: true });

// The shared 2.x service carries a project pin but no WS_TAB_PID (`ws oc`'s launch_shared clears it before `service
// restart`), and a wake's `opencode run --server --session` can resume a session from another project on it. Its
// cold-start plugin must not write that session's id into the pin's record. The pair here is the one observed when a
// murderfield wake landed on crafting-guild's service: another project's session id, this project's WS_PROJECT.
delete process.env.WS_TAB_PID;
const otherRuns = join(work, "runs", "murderfield");
mkdirSync(otherRuns, { recursive: true });
writeFileSync(join(runs, "session.id"), "ses_fixture_own\n");
writeFileSync(join(otherRuns, "session.id"), "ses_murderfield\n");
await systemEvent(await setup(), "ses_murderfield");
assert.equal(readFileSync(join(runs, "session.id"), "utf8"), "ses_fixture_own\n",
  "another project's session does not replace this project's session id");
assert.equal(readFileSync(join(otherRuns, "session.id"), "utf8"), "ses_murderfield\n",
  "the other project's own record is untouched");
assert.deepEqual(readdirSync(runs).sort(), ["session.id"], "a session with no tab identity writes nothing");

// A tab's own server carries WS_TAB_PID, so the first request of its session records the id in runs/<slug>/session.id,
// once; a later session replaces it. The tab record under tabs/<pid>.session is written beside the project file.
process.env.WS_TAB_PID = "4242";
const recorder = await setup();
await systemEvent(recorder, "ses_rec1");
assert.equal(readFileSync(join(runs, "session.id"), "utf8"), "ses_rec1\n", "the session id is recorded");
assert.equal(readFileSync(join(runs, "tabs", "4242.session"), "utf8"), "ses_rec1\n", "the tab's session id is recorded");
assert.deepEqual(readdirSync(runs).sort(), ["session.id", "tabs"],
  "the project and tab records are written, and no temp file is left");
writeFileSync(join(runs, "session.id"), "ses_overwritten\n");
await systemEvent(recorder, "ses_rec1");
assert.equal(readFileSync(join(runs, "session.id"), "utf8"), "ses_overwritten\n", "a later request does not write again");
await systemEvent(recorder, "ses_rec2");
assert.equal(readFileSync(join(runs, "session.id"), "utf8"), "ses_rec2\n", "a new session records its id");
assert.equal(readFileSync(join(runs, "tabs", "4242.session"), "utf8"), "ses_rec2\n", "the tab record follows the new session");
assert.deepEqual(readdirSync(runs).sort(), ["session.id", "tabs"], "a new session still writes only the two records");

// A ws oc tab exports WS_TAB_PID, so the same id is recorded beside the project file under tabs/<pid>.session. A
// shell without the tab identity still reads the project file.
process.env.WS_TAB_PID = "4242";
const tabRecorder = await setup();
await systemEvent(tabRecorder, "ses_tab1");
assert.equal(readFileSync(join(runs, "tabs", "4242.session"), "utf8"), "ses_tab1\n", "the tab's session id is recorded");
assert.equal(readFileSync(join(runs, "session.id"), "utf8"), "ses_tab1\n", "the project session id is still written");
assert.deepEqual(readdirSync(join(runs, "tabs")).sort(), ["4242.session"], "the tab record leaves no temp file");
// A tab pid that is not digits would escape tabs/, so it writes no tab record and the session still starts.
process.env.WS_TAB_PID = "not-a-pid";
const badTab = await systemEvent(await setup(), "ses_badtab");
assert.equal(badTab.length, 1, "a bad WS_TAB_PID still gives the session its context");
assert.equal(existsSync(join(runs, "tabs", "not-a-pid.session")), false, "a bad WS_TAB_PID writes no tab record");

// A session records only for its own pin: state/current names whichever project was selected last, and a tab pinned
// elsewhere can be served by a process that carries no WS_PROJECT (the 2.x shared service). Reading that file there
// wrote the tab's id into another project's session.id, where a wake by project would then reach the wrong tab. The
// valid tab pid stays set here so the tab-record path is exercised rather than skipped for want of an identity.
process.env.WS_TAB_PID = "4242";
process.env.WS_PROJECT = "";
mkdirSync(join(work, "state"), { recursive: true });
writeFileSync(join(work, "state", "current"), "state-slug\nsecond line\n");
mkdirSync(join(work, "runs", "state-slug"), { recursive: true });
writeFileSync(join(work, "runs", "state-slug", "session.id"), "ses_owner\n");
await systemEvent(await setup(), "ses_state");
assert.equal(existsSync(join(work, "runs", "state-slug", "tabs")), false,
  "no tab record is written under a project the session is not pinned to");
assert.equal(readFileSync(join(work, "runs", "state-slug", "session.id"), "utf8"), "ses_owner\n",
  "the selected project's session id is not replaced by a session pinned elsewhere");
delete process.env.WS_TAB_PID;

// A pinned tab records its own project even while state/current names another.
process.env.WS_PROJECT = "pinned-slug";
process.env.WS_TAB_PID = "4243";
writeFileSync(join(work, "state", "current"), "state-slug\n");
mkdirSync(join(work, "runs", "pinned-slug"), { recursive: true });
await systemEvent(await setup(), "ses_pinned");
assert.equal(readFileSync(join(work, "runs", "pinned-slug", "session.id"), "utf8"), "ses_pinned\n",
  "a pinned tab records its own project");
assert.equal(readFileSync(join(work, "runs", "pinned-slug", "tabs", "4243.session"), "utf8"), "ses_pinned\n",
  "the pinned tab's own record is written too");
assert.equal(readFileSync(join(work, "runs", "state-slug", "session.id"), "utf8"), "ses_owner\n",
  "the project state/current names keeps its own session id");
delete process.env.WS_PROJECT;

// A slug that would escape runs/ writes nothing; the session still gets its brief.
process.env.WS_PROJECT = "../../evil";
const before = readdirSync(work).sort();
const evil = await systemEvent(await setup(), "ses_evil");
assert.equal(evil.length, 1, "the brief still arrives with an unusable slug");
assert.equal(existsSync(join(tempRoot, "evil")), false, "no file is written outside runs/");
assert.equal(existsSync(join(work, "runs", "..", "evil")), false, "no file is written beside runs/");
assert.deepEqual(readdirSync(work).sort(), before, "the traversal slug writes nothing");
delete process.env.WS_PROJECT;

// A chat session is briefed with the one line cold-start.sh prints for it, records under runs/chat, and gets no
// project memory block. Both ws chat paths export WS_TAB_PID, so the tab record exists there too.
process.env.WS_CHAT_DIR = join(work, "chat-dir");
process.env.WS_CHAT_WORKSPACE = work;
process.env.WS_TAB_PID = "4244";
mkdirSync(join(work, "runs", "chat"), { recursive: true });
const chat = await systemEvent(await setup(), "ses_chat");
assert.equal(chat.length, 1, "a chat session gets one text part");
assert.match(chat[0].text, /^BRIEF-RUN-\d+/, "the chat line is cold-start's own output");
assert.doesNotMatch(chat[0].text, /Session-start context|index line/, "a chat session gets no brief header or memory");
assert.equal(readFileSync(join(work, "runs", "chat", "session.id"), "utf8"), "ses_chat\n",
  "a chat session records its id under runs/chat");
assert.equal(readFileSync(join(work, "runs", "chat", "tabs", "4244.session"), "utf8"), "ses_chat\n",
  "a chat tab records its id under tabs/<pid>.session");
delete process.env.WS_CHAT_DIR;
delete process.env.WS_CHAT_WORKSPACE;
delete process.env.WS_TAB_PID;

// A failing script becomes one line and the session goes on.
const broken = join(work, "cold-start-broken.sh");
writeFileSync(broken, "#!/usr/bin/env bash\necho 'brief broke' >&2\nexit 7\n");
chmodSync(broken, 0o755);
const failed = await systemEvent(await setup({ script: broken }), "ses_fail");
assert.equal(failed.length, 1, "a failure appends a note");
assert.equal(failed[0].text.includes("\n"), false, "the failure note is one line");
assert.match(failed[0].text, /Session-start context unavailable \(cold-start exit 7: brief broke\)/);

// A builder registers nothing at all.
process.env.WS_RUN_EVENTS = join(work, "builder.events.jsonl");
const builder = load();
assert.equal(await plugin.setup(builder.ctx), undefined, "a builder's run-events file keeps the plugin out");
assert.deepEqual(Object.keys(builder.handlers), [], "a builder gets no hooks");
assert.equal(existsSync(join(work, "builder.events.jsonl")), false, "a builder leaves no file");
delete process.env.WS_RUN_EVENTS;

console.log("cold-start 2.x plugin ok");
