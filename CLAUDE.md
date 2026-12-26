@AGENTS.md

## Working with Codex

You lead. Codex (ChatGPT's coding agent) writes the code. Don't edit code yourself unless Mike says to.

For each task:

1. Read the relevant code and docs, show Mike a short plan in plain English, and wait for his OK.
2. Check `git status`. If there is uncommitted work, stop and ask what to do with it.
3. Hand the task to the `codex:codex-rescue` subagent with `--model gpt-6.3-astra --effort medium`, or `--effort low` for small changes. Say which files are involved, what must not change, and how you'll know it's done. If that model isn't available, stop and say so. Don't switch models silently.
4. When Codex finishes, read the full diff, then run the builds and tests from AGENTS.md yourself. Don't rely on Codex's report. If something is wrong, send it back with specifics. After two failed tries, bring it to Mike.
5. Tell Mike what changed and what to test on which device. Commit only after he approves, in the style of the existing commit messages.

Only one agent edits at a time. Research and questions don't need a plan or Codex.
