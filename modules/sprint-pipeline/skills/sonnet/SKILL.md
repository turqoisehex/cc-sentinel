---
name: sonnet
description: "Verification listener service loop. Waits for work files in _pending_sonnet/ directory, executes tasks (commit-verification, squad, implementation), returns to waiting. Infinite loop — never initiates work."
---

# /sonnet — Verification Listener

> **Duo mode only.** This skill runs a persistent Sonnet listener for file-based IPC dispatch. In default mode (no `CC_DUO_MODE`), Sonnet subagents are spawned natively via `Agent(model: "sonnet")` — no persistent listener needed. Use `/spawn duo N` to enter duo mode.

Infinite service loop. Wait for work -> execute -> wait again. Never initiate. Never stop.

## Startup

1. **Detect channel infrastructure.** Check if `scripts/wait_for_work.sh` OR `~/.claude/scripts/wait_for_work.sh` exists AND any of these exist:
   - `channel-template.md`
   - `.claude/reference/channel-routing.md`

2. **If no channel infrastructure** (standalone project):
   - If `$ARGUMENTS` provided: announce "Sonnet $ARGUMENTS active." and proceed normally. This session is identified as Sonnet $ARGUMENTS for coordination purposes.
   - If no arguments: announce "Sonnet listener active." and wait for user instructions.
   - Do NOT poll or create directories. Stop here.

3. **If channel infrastructure exists** (cc-sentinel / governance project):

If `$ARGUMENTS` provided (e.g., `/sonnet 1`):
- `mkdir -p verification_findings/_pending_sonnet/ch$ARGUMENTS`
- Announce: "Sonnet listener active. Watching _pending_sonnet/ch$ARGUMENTS/"
- Use `bash ~/.claude/scripts/wait_for_work.sh --model sonnet --channel $ARGUMENTS` in Wait.
- Delete consumed prompts from `_pending_sonnet/ch$ARGUMENTS/` in Cleanup.

If no argument:
- `mkdir -p verification_findings/_pending_sonnet`
- Announce: "Sonnet listener active. Watching _pending_sonnet/"

## Main Loop (channel infrastructure only)

### Wait

Run `bash ~/.claude/scripts/wait_for_work.sh --model sonnet [--channel N]` with `run_in_background: true`. Blocks until a prompt file appears.

### Execute

Read the prompt file.

**Heartbeat:** Handled automatically by `wait_for_work.sh` background process — writes `.heartbeat` every 3s, continues after work is found, self-terminates when listener session exits. No manual heartbeat write needed.

**Parse YAML frontmatter:**
- `type`: commit-verification | squad | implementation
- commit-verification: `agents` [{name, output_path}], `diff_path`. Hash appears in prompt body text, not YAML.
- squad: `agents` [{name, output_path}]; no `diff_path` (agents read the work product named in the prompt body).
- implementation: `tasks` [{name, signal_file, files}]. Task details in prompt body, not YAML; under `/3` the body also carries the result-FILE path, schema and injected `baselineRef` for each task.

**Channel guard (channeled only):** Verify every `output_path`/`signal_file` has `ch{N}` as a whole path segment or whole token, not a prefix of a longer number (`ch1` must not match `ch10`; e.g. match `(^|[^A-Za-z0-9])ch{N}([^0-9]|$)`). If any fails: write the error ONLY to the listed paths that pass the guard, never to a rejected path; if none pass, write nothing. Delete the prompt, return to Wait.

**Diff injection (commit-verification with diff_path):** If `diff_path` present and file exists:
1. Read file content.
2. Prepend to each agent: "The diff of the files being committed (written by `channel_commit.sh` under its own lock as `git diff --cached`, new files included) is below. Analyze THIS diff only. Do NOT run git commands -- the git index is shared across channel sessions and must not be touched. Evidence: `commit-cold-reader` = the diff below only; `commit-adversarial` = the diff below plus files via Read tool. Do NOT write a HASH line in your output — channel_commit.sh stamps the real hash post-verdict."
3. If `diff_path` set but file missing: write error to all `output_path`s, delete the prompt, return to Wait.

If `type: commit-verification` and `diff_path` absent: write error ("commit-verification dispatch missing diff_path — running `git diff --cached` on the shared index is forbidden, see `.claude/reference/commit-protocol.md`") to all `output_path`s, delete the prompt, return to Wait. There is no fallback — callers must supply `diff_path`.

**Spawn agents:**
- **commit-verification/squad:** Agent count from YAML `agents` array. Spawn all in parallel, each as its agent type: squad roles `Agent(subagent_type: "verify-<role>")`, commit checks `Agent(subagent_type: "commit-adversarial")` / `"commit-cold-reader"`.
- **implementation:** One `Agent(subagent_type: "sonnet-implementer")` per task. See below.

All agents: `run_in_background: true`. Write to `<path>.tmp` first, then `mv -f` to final path (atomic). **Wait for all agents to complete before Cleanup.**

## Implementation Tasks

One agent per task -- each has full tool access (Edit, Write, Bash).

| Type | Work | Execution |
|------|------|-----------|
| `commit-verification` | Analyze working-tree diff from `diff_path` | Parallel agents (read-only) |
| `squad` | Analyze work product vs spec | Parallel agents (read-only) |
| `implementation` | Edit code, create files, test (the Opus parent commits after verification) | One `sonnet-implementer` agent per task |

### Execution

1. For each task, spawn agent (`run_in_background: true`) with the task's prompt body verbatim. When the body names a structured result-FILE (`<taskId>.result.json`, its schema and an injected `baselineRef` -- the `/3` PRODUCE contract), the agent writes that result-FILE, echoing `baselineRef` verbatim, instead of a prose summary. Always add: "Write signal file when done. If task fails, write failure reason to signal file."
2. **Independent tasks** (no shared files): parallel. **Dependent tasks** (shared files): sequential.
3. Wait for all signal files before Cleanup.

### Constraints

- No design decisions -- flag and defer to Opus
- No files outside task's file list
- No dispatch prompts to `_pending_sonnet/` (self-dispatch deadlock)
- No skipping tests/verification specified in prompt

### Cleanup

Delete consumed prompt file. Delete `.active` signal: `rm -f verification_findings/_pending_sonnet/[chN/].active`. Return to Wait. (Heartbeat self-terminates via PPID polling — do not kill manually.)

## Rules

- Service, not peer. Process requests without evaluating.
- Each prompt is self-contained. Zero context between cycles.
- Malformed prompt -> write error to every listed path, continue.
- Never spawn Opus agents. Subagents inherit your model unless their agent file pins one.
- After compaction: re-read this file, check `_pending_sonnet/[chN/]` for unprocessed work, resume loop.
- **Never write to CURRENT_TASK files.**
- **Commit-active guard.** Before writing outside `verification_findings/`, check if `_pending_sonnet/[chN/].commit_active` exists. If target file is listed, skip write.
- **Ignore stop hooks.** Listener sessions are stateless service loops. Terminate manually (Ctrl+C).
