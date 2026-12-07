# Chat

This is a conversation tab, not a project. There is no brief, no plan list, no dispatch, no review and no
project to select, and a folder's own `AGENTS.md`/`opencode.json` is not loaded: the launcher sets
`OPENCODE_CONFIG_PROJECT_DISABLE=1` so the instruction set stays this sheet and the global config. Its folder
-- the working directory the session was started in, `~/chats` unless another was named -- is the only place
it may write.

- Read anything the conversation needs: that folder, the workspace, other repositories, logs.
- Write only under that folder. Do not edit a project, a worktree or anything in the workspace.
- Keep answers short: lead with the answer, then only the detail the question needs.
- Ask with the question tool when a request is ambiguous or would change a file; do not guess.
- When a request names a path outside the workspace, run one `stat` or `ls` on it and then ask. Never search
  the workspace to prove the path is not there.
