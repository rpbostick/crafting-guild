import { writeFileSync } from "node:fs";
import { Plugin } from "@opencode/plugin";

// The first request's system prompt, saved once per run as plain text: what an instruction set costs is otherwise
// inferred from token counts. The hook only reads `event.system`, it never changes what the model receives.
// Deliberate: the file name comes from WS_RUN_SYSTEM (scripts/opencode-builder.sh points it beside the run log); with
// no name the plugin registers nothing, so an orchestrator session never writes one.
export default Plugin.define({
  id: "cg.system-dump",
  async setup(ctx) {
    const file = ctx.options?.systemFile ?? process.env.WS_RUN_SYSTEM;
    if (!file) return;
    // A client without the 2.x context hook cannot see the system list; the dump is then absent, never fatal.
    if (typeof ctx?.session?.hook !== "function") return;
    let written = false;
    await ctx.session.hook("context", (event) => {
      if (written) return;
      const parts = (Array.isArray(event?.system) ? event.system : []).map((part) => {
        const text = typeof part === "string" ? part : String(part?.text ?? "");
        return { chars: text.length, text };
      });
      const total = parts.reduce((sum, part) => sum + part.chars, 0);
      const body = parts.map((part, index) => `# part ${index + 1}: chars=${part.chars}\n${part.text}`).join("\n");
      try {
        writeFileSync(file, `# system prompt of the first request: session=${event?.sessionID ?? ""} `
          + `parts=${parts.length} chars=${total}\n${body}\n`);
        written = true;
      } catch (error) {
        console.error(`system-dump: cannot write ${file}: ${error.message}`);
      }
    });
  },
});
