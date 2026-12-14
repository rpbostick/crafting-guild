import { spawn } from "node:child_process";
import { mkdir, readdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";

// The 2.x port of cold-start.js. OpenCode 2.x default-exports `{ id, setup }` and offers the same context as
// `ctx.session.hook("context")` and `ctx.session.hook("compaction")`; the 1.x `experimental.*` hooks do not fire.
// Types (@opencode/plugin 2.2.7 `dist/promise/session.d.ts`): both events are a `SessionContext`, which carries the
// session id as a `readonly sessionID` and the request's writable system parts as `system: Array<SystemPart>`, where
// `SystemPart` is `{ type: "text", text }` (@opencode/ai `dist/schema/messages.d.ts`). `SessionCompaction` adds
// `result?: SessionCompactionResult`; its own comment says setting it "use[s] this compaction and skip[s] the model
// request", so it replaces the summary instead of adding to it. The brief therefore goes onto `event.system` in both
// hooks and never into `event.result`.
const BRIEF_TIMEOUT_MS = 20_000;
const HEADER = "Session-start context from scripts/cold-start.sh --brief (run /cold-start to refresh it mid-session):";
const MEMORY_HEADER = "Standing memory from WS_MEMORY_DIR, read-only: the MEMORY.md index, then each feedback memory in full.";
const MEMORY_INDEX = "MEMORY.md";
const SLUG = /^[A-Za-z0-9._-]+$/;

// The one shape a 2.x system list takes: SystemPart is `{ type: "text", text }`, not the 1.x `string[]`.
function textPart(text) {
  return { type: "text", text };
}

function failureNote(reason) {
  return `Session-start context unavailable (${reason}); run /cold-start to load it.`;
}

function memoryFailureNote(reason) {
  return `Memory unavailable (${String(reason).split("\n")[0]}); this session has no standing memory.`;
}

// A session records only for the project it is pinned to: an explicit options.slug, else WS_PROJECT. state/current is
// a shared selection a `ws <slug>` can move from another tab, and reading it recorded a tab's id under whichever
// project was selected last, where a wake by project then reached the wrong tab. A pin alone is not enough on 2.x: the
// shared service carries whichever project last restarted it in WS_PROJECT, and a wake's `opencode run --server
// --session` can resume a session from another project on that service, so the pin names the service's project, not
// the session's. recordSession therefore also requires the tab identity the shared service is not given. A session
// with no pin or no tab identity records nothing: a missing record only costs the fallback (and the peer-session name,
// which scripts/lib.sh maps through runs/*/session.id), while a wrong one sends a wake to another tab.
function readSlug(pinned) {
  if (pinned) return String(pinned).trim();
  return (process.env.WS_PROJECT ?? "").trim();
}

// Only the type line and the body matter here, and a plugin carries no YAML dependency, so frontmatter is read by line.
function parseMemory(text) {
  const match = /^---\r?\n([\s\S]*?)\r?\n---[ \t]*(?:\r?\n|$)/.exec(text);
  if (!match) return null;
  const type = /^\s*type:\s*["']?([\w-]+)["']?\s*$/m.exec(match[1])?.[1];
  return { type, body: text.slice(match[0].length).trim() };
}

function fitIndex(index, cap) {
  const lines = index.split("\n");
  const kept = [];
  let used = 0;
  for (const line of lines) {
    if (used + line.length + 1 > cap) break;
    kept.push(line);
    used += line.length + 1;
  }
  const note = kept.length < lines.length ? `${MEMORY_INDEX} cut to ${kept.length} of ${lines.length} lines by WS_MEMORY_CAP.` : null;
  return { text: kept.join("\n"), used, note };
}

async function readMemory(dir, cap) {
  const index = fitIndex((await readFile(join(dir, MEMORY_INDEX), "utf8")).trim(), cap);
  const names = (await readdir(dir)).filter((name) => name.endsWith(".md") && name !== MEMORY_INDEX).sort();
  const notes = index.note ? [index.note] : [];
  const bodies = [];
  const dropped = [];
  let used = index.used;
  for (const name of names) {
    let memory;
    try {
      memory = parseMemory(await readFile(join(dir, name), "utf8"));
    } catch (error) {
      notes.push(`${name} could not be read: ${error.code ?? error.message}.`);
      continue;
    }
    if (!memory) notes.push(`${name} has no frontmatter, so it was not loaded.`);
    else if (!memory.type) notes.push(`${name} has no type, so it was not loaded.`);
    if (memory?.type !== "feedback") continue;
    const block = `## ${name}\n${memory.body}`;
    if (used + block.length + 2 > cap) {
      dropped.push(name);
      continue;
    }
    bodies.push(block);
    used += block.length + 2;
  }
  if (dropped.length) notes.push(`WS_MEMORY_CAP (${cap} characters) dropped ${dropped.join(", ")}; read them from ${dir}.`);
  return [MEMORY_HEADER, index.text, ...bodies, ...notes].join("\n\n");
}

function runScript(name, script, args, cwd, timeoutMs, extraEnv = {}) {
  return new Promise((resolve) => {
    let settled = false;
    let child;
    let stdout = "";
    let stderr = "";
    const finish = (result) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(result);
    };
    const timer = setTimeout(() => {
      if (child?.pid) {
        try {
          process.kill(-child.pid, "SIGKILL");
        } catch {
          child.kill("SIGKILL");
        }
      }
      finish({ ok: false, reason: `${name} did not finish within ${Math.round(timeoutMs / 1000)} s` });
    }, timeoutMs);
    try {
      child = spawn("bash", [script, ...args], {
        cwd,
        env: { ...process.env, ...extraEnv },
        stdio: ["ignore", "pipe", "pipe"],
        detached: true,
      });
    } catch (error) {
      finish({ ok: false, reason: `could not start ${name}: ${error.message}` });
      return;
    }
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
    });
    child.on("error", (error) => finish({ ok: false, reason: `could not start ${name}: ${error.message}` }));
    child.on("close", (code, signal) => {
      if (code === 0 && stdout.trim()) {
        finish({ ok: true, text: stdout.trim() });
        return;
      }
      const detail = code === null ? `signal ${signal}` : `exit ${code}`;
      const first = stderr.trim().split("\n")[0];
      finish({ ok: false, reason: first ? `${name} ${detail}: ${first}` : `${name} ${detail}` });
    });
  });
}

export default {
  id: "cg.cold-start",
  async setup(ctx) {
    // Deliberate: a headless builder sets WS_RUN_EVENTS for its own event plugin and must not receive the
    // orchestrator's brief or memory, so the plugin registers nothing there.
    if (process.env.WS_RUN_EVENTS) return;
    const options = ctx?.options ?? {};
    // A chat session runs in its own folder with the plugins loaded from the workspace: the chat folder is the
    // project OpenCode reads (and writes) in, while the scripts, state and runs stay in the workspace.
    const chat = (process.env.WS_CHAT_DIR ?? "").trim() !== "";
    const directory = chat
      ? (process.env.WS_CHAT_WORKSPACE ?? "").trim() || process.cwd()
      : options.directory ?? ctx?.location?.directory ?? process.cwd();
    const script = options.script ?? join(directory, "scripts", "cold-start.sh");
    const settings = options.settings ?? join(directory, "scripts", "memory-settings.sh");
    const timeoutMs = Number.isFinite(options.timeoutMs) ? options.timeoutMs : BRIEF_TIMEOUT_MS;
    const slug = chat ? "chat" : readSlug(options.slug);
    // A bad slug costs the session only the session.id record: a broken selection must not also cost it the brief.
    if (slug && !SLUG.test(slug)) {
      console.error(`cold-start: project '${slug}' is not a usable slug; the session id was not recorded`);
    }
    const usableSlug = slug && SLUG.test(slug) ? slug : "";
    const contexts = new Map();

    // The brief names the workspace's other live sessions, so it needs this session's own id to leave that line out;
    // the id goes in WS_SESSION_ID for the one spawned run only.
    const readBrief = async (sessionID) => {
      const caller = sessionID && sessionID !== "unknown" ? { WS_SESSION_ID: sessionID } : {};
      const result = await runScript("cold-start", script, ["--brief"], directory, timeoutMs, caller);
      // A chat session's start is the one line cold-start.sh prints for it, with no header and no memory block.
      if (chat) return result.ok ? result.text : failureNote(result.reason);
      return result.ok ? `${HEADER}\n${result.text}` : failureNote(result.reason);
    };

    // config.sh and config.local.sh are shell, so a script reads them; a session started without `ws oc` gets the same value.
    const readMemoryBlock = async () => {
      const result = await runScript("memory-settings", settings, [], directory, timeoutMs);
      if (!result.ok) return memoryFailureNote(result.reason);
      const dir = /^WS_MEMORY_DIR=(.*)$/m.exec(result.text)?.[1];
      const cap = Number(/^WS_MEMORY_CAP=(.*)$/m.exec(result.text)?.[1]);
      if (!dir) return null;
      if (!Number.isFinite(cap)) return memoryFailureNote("the settings script printed no number for WS_MEMORY_CAP");
      try {
        return await readMemory(dir, cap);
      } catch (error) {
        return memoryFailureNote(error.message);
      }
    };

    // `ws wake current` and `ws bg run --wake current` are the caller's own OPENCODE_SESSION_ID, which the client
    // exports into every command it runs; runs/<slug>/session.id is the fallback for a shell the client did not start
    // (cron, a systemd unit, a terminal), or one it exported no id into. Only a process that carries WS_TAB_PID
    // records: `ws oc` and `ws chat` export it to their per-session servers, while the shared 2.x service is started
    // with it cleared, so a session a wake resumes there from another project cannot write this project's record. The
    // pin still chooses the project; the tab identity proves the session belongs to it. Two tabs on one project both
    // write the file, so the last tab to record itself wins for a shell that carries no id. A tab's id is also written
    // under tabs/<pid>.session, and `ws sessions` can map that live tab to its conversation while a fire can tell a
    // closed tab from one that never had an identity. A missing project, tab identity or runs directory skips the
    // write: the session must start whatever this does. A fire loses nothing from a skipped write, because its job
    // already holds the session id; only a later `ws wake current` from a shell with no caller id loses the fallback.
    const tabPid = (process.env.WS_TAB_PID ?? "").trim();
    const usableTabPid = /^[0-9]+$/.test(tabPid) ? tabPid : "";
    if (tabPid && !usableTabPid) {
      console.error(`cold-start: WS_TAB_PID '${tabPid}' is not a process id; the per-tab session id was not recorded`);
    }
    const recorded = new Set();
    const recordSession = async (sessionID) => {
      if (!usableSlug || !usableTabPid || recorded.has(sessionID) || sessionID === "unknown") return;
      recorded.add(sessionID);
      const dir = join(directory, "runs", usableSlug);
      const writeAtomic = async (name, tempName) => {
        const temp = join(dir, tempName);
        try {
          await writeFile(temp, `${sessionID}\n`);
          await rename(temp, join(dir, name));
        } catch {
          await rm(temp, { force: true }).catch(() => {});
        }
      };
      try {
        await mkdir(join(dir, "tabs"), { recursive: true });
        await writeAtomic(`tabs/${usableTabPid}.session`, `tabs/.${usableTabPid}.session.${process.pid}`);
      } catch {
        // The project record below is what a shell without the tab identity reads; a tab record is the extra.
      }
      await writeAtomic("session.id", `.session.id.${process.pid}`);
    };

    const contextFor = (sessionID) => {
      let context = contexts.get(sessionID);
      if (context === undefined) {
        context = chat
          ? readBrief(sessionID).then((text) => [text].filter(Boolean))
          : Promise.all([readBrief(sessionID), readMemoryBlock()]).then((blocks) => blocks.filter(Boolean));
        contexts.set(sessionID, context);
      }
      return context;
    };

    // OpenCode calls the context hook for every primary request; the text is read once per session and the cached
    // text is appended on each request, because each request gets a fresh system list.
    await ctx.session.hook("context", async (event) => {
      const sessionID = event?.sessionID || "unknown";
      await recordSession(sessionID);
      try {
        if (Array.isArray(event?.system)) event.system.push(...(await contextFor(sessionID)).map(textPart));
      } catch (error) {
        const note = failureNote(`the plugin failed: ${error.message}`);
        if (Array.isArray(event?.system)) event.system.push(textPart(note));
      }
    });

    // A compaction replaces the session's history, so it is the session's second start: the context is read again and
    // goes onto the compaction request's own system parts, which is the one place this hook can add text. Setting
    // `event.result` would replace the model's summary and skip the request, so it is left alone.
    await ctx.session.hook("compaction", async (event) => {
      const sessionID = event?.sessionID || "unknown";
      await recordSession(sessionID);
      contexts.delete(sessionID);
      try {
        if (Array.isArray(event?.system)) event.system.push(...(await contextFor(sessionID)).map(textPart));
      } catch (error) {
        const note = failureNote(`the plugin failed: ${error.message}`);
        if (Array.isArray(event?.system)) event.system.push(textPart(note));
      }
    });
  },
};
