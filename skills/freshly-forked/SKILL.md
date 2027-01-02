---
name: freshly-forked
description: Refresh the current session by forking a continuation into a split pane with a thorough handoff doc. Use when context is getting long, the user wants a fresh context window, or says "refresh", "fresh session", "new context", "hand off".
argument-hint: "[topic] [--model <model>] — optional description of what to focus on next; --model picks the model for the new session (fable, opus, sonnet)"
---

# Refresh Session

Replace the current session with a fresh one in this same tmux window,
writing a detailed handoff so nothing gets dropped.

## Instructions

1. **Analyze the conversation** to build a complete picture of:
   - What was accomplished (with specifics: files changed, commands run,
     things deployed, branches/worktrees created)
   - What is currently in progress (background tasks, running builds,
     pending deploys, forked tasks in other windows/worktrees)
   - What remains to be done (in priority order)
   - Any important context the new session needs (decisions made, approaches
     rejected, gotchas discovered, things to verify)

2. **Write the handoff doc** straight to a file with the Write tool — do NOT
   run `mktemp` first. Pre-creating the file makes the Write tool demand a
   redundant Read of the empty file, and a guaranteed-unique name isn't needed
   (overwriting a spent handoff is harmless). `/var/tmp/claude-scratch/`
   always exists: `install.sh` creates it via `ensure-scratch-dirs.sh`, and
   that same script, wired as a `UserPromptSubmit` hook (see
   docs/permissions.md), recreates it on every prompt if anything ever
   removed it. Just Write to a descriptive path like
   `/var/tmp/claude-scratch/claude-handoff-<slug>.md` in one step.

   Structure the handoff as:
   - **Goal** — what the overall effort is about
   - **What's Done** — completed work with enough detail to not re-do it
   - **In Progress** — anything still running (with commands to check status)
   - **Remaining Work** — concrete next steps in priority order, with
     commands, file paths, and enough context to act immediately
   - **Key References** — file paths, URLs, server names, credentials
     locations, and other facts the new session will need

   Be thorough — the new session has zero conversation context. Include
   specific file paths, line numbers, server names, branch names, and
   exact commands. If you discovered something non-obvious (a bug, a
   gotcha, a workaround), document it explicitly.

3. **If the user provided a topic**, emphasize that area in the
   "Remaining Work" section as the first priority.

4. **Launch the new session** as a split beside the current pane,
   **carrying the current session's model over** — a refresh must not
   silently change models (a Fable session forks to Fable, not to the
   CLI default). Read the model from the stash `statusline-stash.sh`
   writes (wiring it as your statusLine command is covered in
   docs/permissions.md), the same source `context-usage.sh` prints:
   ```bash
   model="$(jq -r .model "/tmp/claude-$(id -u)/context-nudge/ctx-$CLAUDE_CODE_SESSION_ID.json")"
   fork-task.sh --hsplit --relation continuation --ack --model "$model" . <handoff-file>
   ```
   `--ack` makes the new session's first act `fork-task-ack.sh <token>`,
   and fork-task.sh prints `Ack token: <token>`. Right after the launch,
   run `fork-task-ack.sh --wait <token>` as a background Bash command
   (`run_in_background: true`). It exits 0 once the child is past the
   trust prompt and running, or 3 after ten minutes without an ack. Step 6
   acts on it.
   Always use `--hsplit` (side by side, not `--split`, which stacks the new
   pane below) and `.` (current project) — this is a same-project
   session refresh, not a cross-project fork. Always pass
   `--relation continuation` too: the new session carries on this same job
   under a new session id, so the agent registry must record it as a
   continuation edge, not a delegation — that is what lets a status line
   reader walk back to this session's runs after the handoff.

   **Name the new session with `--purpose`.** Without it the session name
   defaults to the project directory basename, which is generic and breaks
   cross-session addressing. If the current session has a chain name with a
   numbered suffix (`orch-5`, `builder-2`), bump the number
   (`--purpose orch-6`); otherwise pick a short slug and start one.

   If the user asked for a specific model (fable, opus, sonnet, or a full
   model ID), use that instead of the stashed one:
   ```bash
   fork-task.sh --hsplit --relation continuation --ack --model sonnet . <handoff-file>
   ```
   Only if the stash file is missing (the status line never ran) and the
   user named no model, omit `--model` and say so in the launch report.

   **An agy session continues in agy.** When `CLAUDE_CODE_SESSION_ID` is
   unset and `ANTIGRAVITY_CONVERSATION_ID` is set, this is an interactive
   agy session: read the stash under that id instead, and add
   `--harness agy`. `--model` is required there (a `gemini-4-*` slug from
   the stash, or `hydrogen`/`neon`/`carbon`); with no stash and no model
   from the user, ask rather than launch. Leave out `--permission-mode` and
   `--claude-config-dir`, which are Claude-only:
   ```bash
   fork-task.sh --harness agy --hsplit --relation continuation --ack --model "$model" . <handoff-file>
   ```

   **The Claude account carries over too.** fork-task.sh passes the
   caller's `$CLAUDE_CONFIG_DIR` on by default. When the user has said
   which login a chain runs on, also pass `--claude-config-dir <dir>`
   explicitly, write that instruction into the handoff, and check the
   registry line's `claude_config_dir` after launch: a session started
   without the variable has nothing to pass on.

   **Orchestrator-lane continuations start in Auto mode.** When the
   session being refreshed is a long-horizon orchestrator (sandbox-coder-
   mode on, or a numbered chain name like `frontend-14`), add
   `--permission-mode auto` to the fork-task.sh call. The current
   permission mode is not programmatically readable, so this is a
   convention, not detection — pass it for orchestrator lanes, omit it
   otherwise unless the user asks.

   **Carry the lane-mail registration.** Lane registration is per
   session id, so a continuation starts unregistered and its unread-mail
   hooks stay silent. If `lane-mail.sh registration` prints a lane,
   put three lines in the handoff's entry protocol: run
   `lane-mail.sh register <lane>` on entry, process
   `lane-mail.sh inbox <lane>`, and run `lane-mail-watch.sh <lane> --wait`
   as a background Bash command (`run_in_background: true`) so mail wakes
   the session once when it lands — a Monitor would wake it on a timer
   even with nothing to read. After processing what it wakes for, mark
   the mail `seen`, then relaunch the same background command. Then,
   AFTER launching the continuation, run `lane-mail.sh unregister` in
   THIS session: an outgoing session still registered gets stop-blocked
   on -- and may mark seen, i.e. steal -- mail that belongs to its
   successor. This session's own watcher then exits 3 on its own within
   a poll or two; exit 3 means do not relaunch it. If it wakes you with
   mail instead and says the mail is for the successor, leave that mail
   unread and do not relaunch.

5. **Confirm** to the user that the handoff is ready and the new session
   is running in the split beside this one.

6. **Retire this pane once the child is up.** Background Bash commands
   (`run_in_background`), port-forwards, drivers and watchers this
   session started are its child processes: closing the pane kills them
   mid-run. List them (your own background task IDs, plus
   `ps -o pid,etime,args --ppid` on any PIDs you know of). The
   lane-mail watcher and the ack wait are the exceptions.
   - If there are any, name them in the handoff's In Progress section as
     owned by the old session. Have the continuation adopt whatever it
     can relaunch cleanly. Keep watching the rest here. Unless the reap
     is armed (see "something remains" below), make the **last line** of
     your final message, on its own, exactly:

     **Don't close this session until its ongoing tasks complete. I'll
     tell you when it's safe to close.**

   Then act on the ack wait:
   - **Exit 3 (no ack):** tell the user the new session may be stuck at
     a prompt (folder trust, a permission request), name its pane, and
     stay where you are.
   - **Exit 0, and nothing here is left for the user:** no result you
     have not reported, no question awaiting their answer, no task you
     own still running. Say in one line that this pane is retiring, and
     give the current time in that line, in the user's own time zone
     (run `date '+%-I:%M %p %Z'` first; the machine's clock is set to
     their zone), so whoever later finds the pane in `reaped` can tell
     when it retired. Then
     run `tmux-reap.sh --delay 120` as a foreground Bash call with a
     timeout of 180000 ms (the default timeout is exactly two minutes).
     It blocks for two minutes so your closing words stay on screen, and
     the running command's timer is the user's countdown; interrupting it
     cancels the reap. Then the pane moves into the tmux session
     `reaped`, and a later reap closes it with SIGTERM once it is 3
     hours old, keeping the transcript. To keep it after that, move its
     window out of `reaped` before the 3 hours are up.
   - **Exit 0, but something remains:** stay, and arm the reap now so
     it does not depend on remembering later. Find the PIDs of the work
     still running (`ps -o pid,etime,args --ppid <claude pid>`, taking
     the commands you launched, not the lane-mail watcher, the ack wait
     or MCP servers), then run
     `tmux-reap.sh --after-pid <pid> [--after-pid <pid> ...] --delay 120`
     as a background Bash command (`run_in_background: true`). It reaps
     this pane two minutes after the last of those processes exits. It
     never signals them, and stopping that background task cancels the
     reap. In your final message, say the pane will retire itself once
     those finish, in place of the "Don't close this session" line.
     When a task's completion wakes you, report its result (to the
     successor's lane if it now owns the follow-up) within those two
     minutes. If something remains that has no PID to wait on (a
     question awaiting the user's answer), skip the armed reap; once it
     is settled, give the retiring line with the time as above and run
     `tmux-reap.sh --delay 120`.
