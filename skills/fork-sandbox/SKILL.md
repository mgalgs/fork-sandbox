---
name: fork-sandbox
description: Fork a task to an unattended Claude Code session in a sandboxed clone of the repo. Headless, so it needs no keypress, exits on its own, fetches its branch back, and logs every event to a file this session can watch. A running session can still be steered with fork-sandbox say, which sends it an operator addendum. Use when work should run without babysitting — a refactor, a test sweep, a long build.
argument-hint: "[--branch <name>] [--checkout <ref>] [--review-only] [--review-base <ref>] [--model <model>] [--harness <harness>[/<model>]] [--review-loop <N>] [--review-model <model>] [--maintainer-loop <N>] [--maintainer-model <model>] [--maintainer-harness <harness>[/<model>]] [--preset <name>] [--refresh-at <fraction|tokens>] [--refresh-max <n>] [--require-services] [--sandbox-args \"...\"] [--outbox-max <size>] [--k8s [--timeout <seconds>] [--keep] [--endpoint <name>] [--checkout <ref>]] <project-path> — path to the target project (omit or use \".\" for the current repo). Use --branch to name the branch the session commits on. Use --model to pick the model (fable, opus, sonnet) or append it to the harness. Use --harness pi to run pi against OpenRouter, which then requires a model; --harness pi --network sealed to run pi against a self-hosted endpoint in a sandbox with no network at all, which costs nothing; or --harness codex to run OpenAI codex on your ChatGPT sign-in. Use --review-loop N to have a fresh session review the run's commits and a third session fix what it found, up to N times; --review-model selects a different model for review legs only. Use --maintainer-loop N (with a required --maintainer-model — its verdict is the run's last word on the branch, so it has no default) to run the tier that decides whether the branch lands, after the review loop when both are given: a fresh session reviews the branch the way a maintainer judging a pull request would — the surrounding code, not just the diff — and a fix session commits what it finds, up to N times; --maintainer-harness takes the same claude/pi/codex choices as --review-harness. --refresh-at (default 0.5, claude only) nudges a session to hand off to a fresh one when its context fills up rather than degrade into compaction; 0 disables it, and --refresh-max caps how many continuations may chain (default 6). Use --preset <name> to load the whole pipeline shape — who codes, who reviews and maintains, who fixes what each finds (fix_agent), and how many passes a coding agent repeats (repeat) — from ~/.config/fork-sandbox/presets/<name>.yaml instead of spelling it in flags; explicit flags override the preset key by key, and fix seats and repeat are preset-only (see docs/presets.md). Use --sandbox-args \"--unpin-egress\" only when the task must reach the tailnet, a VPN, or a libvirt/docker bridge. Use --outbox-max SIZE to raise the outbox cap above its default 64 MiB (bare digits for bytes, or a K/M/G suffix — no upper ceiling); applies whether or not --k8s is given. Use --k8s to run in a Kubernetes cluster instead of the local sandbox — defaults to --harness pi, also accepts --harness claude, and --harness codex runs as a one-step composed run (one codex code step, --model passed verbatim); --model is required on pi and claude, except a pi run on an install with named endpoints, where --endpoint <name> stands in for it and the pod discovers its model (a pi run without --model but with --endpoint is the one shape the launcher accepts) — and refuses most other flags by name. A composed --preset/--pipeline (anything past the fixed code/review/maintain skeleton) now runs on --k8s too, through the same shared runner a local composed run uses, with every seat's own harness/model checked at launch instead of one blanket refusal; see \"Kubernetes runs\" below."
---

# Fork Sandbox

Run one Claude Code session in a throwaway clone of the repo, inside
`claude-sandboxed`, with every permission check bypassed. The session is
**headless**: it takes no keypress, it exits when the work is done, and its
branch is fetched back into the real repo on its own.

This is `fork-task --sandboxed` made unattended. Use `fork-task` instead when
you want an interactive session someone will sit with.

## When to use it

- Work that should run while the user does something else.
- Work the user does not want to approve tool-by-tool.
- Work that is safe to hand to an agent with no secrets and no network
  credentials: a refactor, a test sweep, a doc pass, a self-contained feature.

Do **not** use it when the task needs uncommitted state, an `.env` file,
ssh keys, a push, the tailnet, or the user's global `~/.claude`. None of
those reach the sandbox. (`node_modules` and the project's pinned node DO
reach it — see "What it gives up". So can other repos, private ones
included, staged read-only — see "Other repos, private ones included".)

## Instructions

1. **Pick a branch name.** Short kebab-case from the task, 2-4 words, prefixed
   `sbx-` — for example `sbx-truncate-slug`. It must not already exist in the
   repo; the script refuses if it does.

2. **Write the handoff doc.** `mktemp /var/tmp/claude-scratch/claude-handoff-XXXXXX.md`.
   The document is the session's entire prompt, so it must stand on its own.
   Include:
   - **Goal** — what to accomplish.
   - **Context** — why, and what the caller expects.
   - **Current state** — what already works, what does not.
   - **Details** — the files, APIs and contracts involved.
   - **Acceptance criteria** — how the session knows it is done. When you
     ask for verification, say what it must show and roughly how much effort
     it deserves, and leave the run to pick the cheapest method that would
     convince a reviewer. Do not specify a harness for it to build: an
     unattended run treats a long list of measurements as a mandate and can
     spend hours on tooling for a small change.
   - **Commit the work.** Say this explicitly. Uncommitted work has nothing to
     fetch back and is lost when the clone is deleted.
   - **Report** — ask for two or three sentences on what it did, whether tests
     pass, and anything it was unsure about. That text becomes the result you
     report to the user.

   Remember what is missing when you write it. There is no global CLAUDE.md,
   no global skills and no global scripts, so do not refer to them. Name the
   test command in full.

3. **Launch it.**
   ```bash
   fork-sandbox run --branch "<branch>" "<project-path>" "<handoff-file>"
   ```
   Extra flags, all optional:
   ```bash
   fork-sandbox run --model sonnet --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --dry-run --harness codex/sol "<path>" "<handoff>"
   fork-sandbox run --sandbox-args "--unpin-egress" --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --claude-args "--effort high" --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --task-meta '{"kind":"implement","difficulty":3,"size":"m"}' --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --review-loop 2 --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --review-loop 2 --review-model opus --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --maintainer-loop 1 --maintainer-model opus --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --review-loop 2 --maintainer-loop 1 --maintainer-model opus \
       --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --refresh-at 0 --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --refresh-at 0.3 --refresh-max 3 --branch "<branch>" "<path>" "<handoff>"
   fork-sandbox run --preset deep --branch "<branch>" "<path>" "<handoff>"
   ```
   Pass `--sandbox-args "--unpin-egress"` only when the task must reach the
   tailnet, a VPN, or a libvirt/docker bridge. It removes a restriction.

   ### Small tasks: one leg, on your own model

   A small, self-contained task — one function and its tests, a fixture
   fix, anything you will read in full when it returns — runs as a single
   code leg on the harness and model this session runs on
   (`--harness claude --model <your model id>`; a codex orchestrator
   passes `--harness codex/<its model>`), with no review or maintainer
   loop and no preset. Your own read of the diff is the review. Do not
   route it to a cheaper model to save quota: every extra leg is a fresh
   agent that rereads the repo and reruns the tests, and that overhead
   turns a fifteen-minute change into an hour.

   ### `--review-loop N` — let the run review its own work

   With the flag, the run does not end when the coding session does. A
   **fresh** session reviews the commits it made, following the
   `code-review-portable` skill, and writes a verdict whose first line is
   `APPROVED` or `FINDINGS` (an approval is asked to follow that line with a
   `Checked:` paragraph — what was read, run and could not be refuted — and a
   five-paragraph `## Report` for the orchestrator (files, observed tests,
   non-obvious decisions, open work, and uncertainties). The report is what
   `--result` shows first; only the verdict body reaches a fix leg. On
   `FINDINGS`, another fresh session is handed
   those findings and commits fixes. That pair repeats up to N times, and the
   loop stops on the first of: the review approves, N iterations have run, a
   fix session commits nothing (`no-progress`), or a leg fails outright
   (`harness-error`). The review never sits inside the coding session's own
   conversation — an author defends its work, a stranger reads it.

   **Reach for it when** the branch will be integrated with little scrutiny,
   when the model is a cheap or local one whose first draft usually needs a
   second pass, or when a defect would be expensive and quiet — a migration,
   a security-adjacent change, anything touching money or auth. **Skip it**
   for a small mechanical diff you will read yourself anyway, and for
   exploratory work where there is no settled definition of correct for a
   reviewer to hold the branch to.

   **It costs sessions.** Every iteration is up to two more sessions at the
   selected models' prices, so `--review-loop 2` can cost
   three to five times a plain run. Note the asymmetry: a review that
   approves costs one extra session, a review that finds something costs
   two. On a sealed run with no `--review-harness` (or a sealed one given
   explicitly) the price is zero either way, which is where a large N is
   free to try — but naming a networked `--review-harness` turns that back
   into N paid sessions on whichever model it names, even though the
   implement leg stays sealed.

   Pass `--review-model <model>` to use another model for review legs only.
   Fix legs keep using the implementation model selected by `--model`.

   ### `--maintainer-loop N` — the tier that decides whether the branch lands

   The review loop reads the diff; this tier reads what the diff does to
   the code around it. After the coding leg — and after a `--review-loop`,
   when both are given — a **fresh** session reviews the branch the way a
   maintainer judging a pull request would: the callers of what the change
   touches, the conventions the touched files follow, the invariants the
   area holds, and how the change interacts with what already exists. Its
   verdict's first line is `APPROVED` or `FINDINGS` (an approval is asked
   to carry a `Checked:` paragraph and a five-paragraph `## Report`, the
   way the review loop's does); on `FINDINGS`, another fresh session
   commits the fixes, and the pair repeats up to N times, stopping on the
   same conditions as `--review-loop`: approval, the count, a fix session
   that commits nothing (`no-progress`), or a leg that fails
   (`harness-error`). The maintainer's verdict is the run's last word on
   the branch, so `--result` and the monitor marker report it ahead of the
   review's.

   **It names its own model, and only its own.** Unlike `--review-model`,
   which falls back to the coding model, `--maintainer-loop` requires
   `--maintainer-model` (or the combined `--maintainer-harness pi/<id>`
   form): the verdict is the run's last word, so the launcher refuses to
   default the model that says it. `--maintainer-harness` takes the same
   `claude`/`pi`/`codex` choices as `--review-harness`; without
   it the legs run on the implement harness, with `--maintainer-model`
   substituting for the implement model. A sealed implement leg with
   a networked `--maintainer-harness` warns by name, exactly as
   `--review-harness` does.

   **It is stateful between iterations.** Each iteration's prompt embeds
   what the run already knows: every addendum an earlier leg archived, the
   review loop's final verdict when one ran, and — from the second
   iteration on — the previous maintainer iteration's own verdict, so a
   later pass starts from what its fix leg just committed instead of a
   prompt that still says no one has read the diff.

   `<run-dir>/maintainer-loop.json` records per iteration what
   `review-loop.json` does, `<run-dir>/maintainer-verdict-<i>.md` holds
   each verdict verbatim, the summary carries a `maintainer:` line beside
   `review:`'s, and `total_cost_usd` folds the legs in.

   ### `--preset <name>` — the whole pipeline as one word

   A preset file (`~/.config/fork-sandbox/presets/<name>.yaml`, needs
   PyYAML) defines named agents (harness, model, extra args, and a
   per-agent `repeat` that turns each of that agent's coding legs into N
   unconditional passes — a cheap model re-checking its own premature
   "done") and a pipeline of uniform action steps: a code step, then at
   most one review step and one maintain step, each with a `repeat` loop
   cap and an optional `fix_agent` whose seat runs the fix legs on its
   own harness and model. Launching with `--preset deep` compiles onto
   the same run the flags build — preset values pass through the
   identical validation, any explicit flag overrides its preset
   counterpart key by key, announced on stderr, and fix seats and
   repeat are preset-only, with no flag equivalent. Check what a preset
   compiles to with `--dry-run` before spending a run. The file format,
   the flag mapping and worked examples (`fast`, `cheap-passes`,
   `smart`, `deep`) are in docs/presets.md. Presets carry only pipeline
   shape — never task-shaped flags like `--branch`, `--checkout` or
   `--k8s`, which stay on the command line.

   ### `--pipeline <spec>` — a preset written inline

   `--pipeline csonnet2-rsol2-mopus2` is the preset its composition name
   spells: `-`-joined `<stage><model>[<N>]` segments, stage `c`/`r`/`m` in
   that order, each model on its native harness, `N` defaulting to 1. It
   runs exactly as the equivalent preset file would. `--preset <name>`
   falls back to it when no file has that name, so a composition name
   works either way. Grammar and model table: docs/presets.md.

   ### Read-only pipelines — review a branch after the fact

   A pipeline with no code step reviews an existing branch instead of writing
   one, with a choice of seats: `--pipeline ropus --checkout <branch>`
   reviews once on opus, `--pipeline rsonnet-mopus` adds a maintainer who
   builds on that review, and `--pipeline mopus` is a maintainer's read
   alone — each leg once, no fix legs, over the checkout's commits since
   `--review-base` (or the origin repo's merge-base with `HEAD`). Any number
   of `r` and `m` steps in any order works too
   (`--pipeline ropus-mopus-ropus`): each leg's prompt carries the verbatim
   verdict of every earlier leg. Those longer shapes refuse the seat-override
   flags (`--model`, `--harness`, `--review-*`, `--maintainer-*`, `--*-args`),
   since no single seat could take them. It is useful for a post-hoc review
   or a bake-off comparing two reviewers on the same branch.

   `--review-only` is a deprecated bare flag that does the one-reviewer case
   of the same thing (`--pipeline r<model>`): requires `--checkout <ref>`,
   runs exactly one review leg, creates no coding or fix leg. Over a preset
   it drops the code step and runs the rest the read-only way. Prefer the
   `--pipeline` form above in new callers; `--review-only` stays only for
   callers that already depend on it.

   **Watching one is no different.** The run counts as running until the last
   leg is done, so the Monitor tool still fires exactly one terminal event,
   at the end of the whole loop, with the summary — which now carries a
   `review:` line saying how many iterations ran and how it ended. Expect the
   wall-clock to be two to five times a plain run, and set `timeout_ms`
   accordingly.

   `<run-dir>/review-loop.json` records what happened per iteration —
   findings, each leg's exit and cost, the head sha before and after — and
   `summary.json`'s `total_cost_usd` is the whole run including the loop
   (`cost_usd` stays the coding session alone). Read
   `<run-dir>/review-verdict-<i>.md` for what the reviewer actually said. It
   is worth quoting to the user when the loop ended in `cap` or
   `no-progress`, which means the branch came back with findings still
   outstanding.

   ### `--refresh-at` — let a run fork a fresh session from a hand-off

   On by default (`0.5`, `claude` only), so most launches never need to think
   about it. When a coding leg's own context fills past the threshold, a hook
   nudges it, once, to finish the step it is on, commit, write a
   self-contained hand-off, and end its turn. If it does, the run moves that
   hand-off to `<run-dir>/handoff-N.md` and starts a **fresh** session on the
   same clone and branch with it as the prompt — continuation N, with no
   memory of the session before it. Every continuation's prompt also embeds
   `<run-dir>/handoff-original.md` — the hand-off this run was launched with,
   verbatim — ahead of the previous leg's own, so a long chain of
   continuations never loses track of the task itself; the previous leg's
   hand-off is authoritative for progress, the original brief for what the
   task is. That repeats until a leg ends with nothing to continue from (the
   ordinary ending), `--refresh-max` legs have run (default 6), or a nudged
   leg ends without writing a hand-off at all. `--review-loop`, when both are
   given, still runs once, after the *last* coding leg — it reviews every
   commit the whole chain made, not just the first leg's.

   **A hand-off can go stale.** A session may keep working and committing for
   a long time after writing its hand-off and never rewrite it, which would
   start the next leg from a document that no longer matches reality. If the
   hand-off already sitting in the outbox predates the clone's last commit by
   the time a leg tries to end its turn, the same hook sends it back once to
   rewrite it; if the leg ends anyway (crash, timeout), the continuation it
   forks gets a warning in its own prompt instead, and its `summary.json`
   entry carries `handoff_stale: true`.

   Pass `--refresh-at 0` to disable it outright — for a task you know fits in
   one context, or while debugging something else and one fewer moving part
   helps. A number above `1` is an absolute token count instead of a fraction
   of the model's context window (`--refresh-at 100000`); the window is
   assumed to be 1,000,000 tokens for every claude model but haiku's
   200,000, and `FORK_SANDBOX_CONTEXT_WINDOW` overrides that. `--refresh-max`
   caps how many continuations may chain before the run gives up and moves on
   to the review loop anyway.

   **It costs sessions**, the same way `--review-loop` does: each
   continuation is a whole extra session at the same model's price.
   `summary.json`'s `continuations` array has one entry per leg that actually
   ran — exit, cost, usage, and which `handoff-N.md` its prompt was built
   from — and its `refresh` field says how the chain ended: `none`
   (disabled), `empty-outbox` (the ordinary ending), `cap`, `no-handoff`
   (a leg was nudged and never wrote one — worth a look, since it means the
   run may have run out of room mid-thought), or `leg-error` (a continuation
   leg crashed — check that leg's `exit` in `continuations`). `total_cost_usd`
   folds every continuation in beside the review loop's own legs.

   **Watching one is no different**, for the same reason a review loop
   isn't: the run counts as running until the last leg is done, so the
   Monitor tool still fires one terminal event at the end. A continuation
   starting adds a line to the event log (`◆ fork-sandbox-refresh: leg 2
   from handoff-1.md`) — `--monitor` prints it, but the armed
   `--monitor-terminal` does not — and the summary's `review:` line gets a
   sibling `refresh:` line when a continuation actually ran.

   `pi` and `codex` have no hook system to measure context with,
   so `--refresh-at` is refused outright on those harnesses — not silently
   ignored — and on `--k8s`.

   The script prints the **run directory** and the exact monitor, status and
   result commands. Keep the run directory path; everything else needs it.

   The run goes into its own **detached** tmux session, so it never takes the
   user's focus and never adds a window to their session. The launcher prints
   the `tmux attach` line for it. Do not attach, and do not suggest attaching
   unless the user wants to watch it live — the run directory is the record.

4. **Arm the monitor.** Do not hand-roll a poll loop. Use the Monitor tool
   with the command the launcher printed:
   ```
   fork-sandbox status --monitor-terminal <run-dir>
   ```
   Set `timeout_ms` to cover the work — 1800000 (30 min) is a good default,
   and use `persistent: true` for anything longer. It prints nothing until
   the terminal state — no `watching:` line, no per-commit lines, no
   heartbeats; every mid-run line would be a notification that goes nowhere
   for a session that acts on terminal events only. At the terminal state it
   prints the final result event, when the session wrote one, then the full
   summary. It emits on **every** terminal state — a clean exit, a non-zero
   exit, and a runner that vanished without writing an exit code — so
   silence never means success.

   When the **user** wants to watch the run live in their own terminal,
   give them `fork-sandbox status --follow <run-dir>` instead — every
   event, rendered, ending with the same summary. Keep the Monitor tool on
   `--monitor-terminal`.

5. **Report back, briefly.** When the monitor fires its terminal event you
   already have the summary. If you need more, read:
   ```bash
   fork-sandbox status <run-dir>            # state, branch, commits, cost, summary
   fork-sandbox status --result <run-dir>   # review report, then session account
   fork-sandbox status --json <run-dir>     # the structured summary, for jq
   fork-sandbox status --events 40 <run-dir>  # the last 40 events
   fork-sandbox status --log <run-dir>      # sandbox startup messages
   ```

   Read a single fact with `--json` rather than grepping the prose — the
   cost is a decimal with a currency prefix, and the obvious
   strip-to-digits mangling turns it into `076198`:
   ```bash
   fork-sandbox status --json <run-dir> | jq .cost_usd
   ```

   `--json` also carries `harness_version` and a `usage` object —
   `input_tokens`, `output_tokens`, `cache_read_tokens`,
   `cache_write_tokens`, `total_tokens` — with `usage_source` naming
   where they came from. A count the harness does not report is `null`
   rather than `0`, so "not reported" never reads as "none used". With
   the model and the version alongside them, a caller can price a run
   against whatever the rates are that day.
   Then tell the user, in a few lines: the branch, the head sha and subject,
   the files touched, whether tests ran and passed, and any caveat the session
   raised. Not a wall of text. The full log stays in the run directory if they
   want it.

   Finish with the review warning below.

## Steering a run

A run is not sealed off once it starts. Every run directory has an **operator inbox** — `<run-dir>/inbox`, bound read-only into the sandbox — and one command puts a message in it:

```bash
fork-sandbox say <run-dir> "Also cover the empty-input case in the tests."
fork-sandbox say <run-dir> -      # long message from stdin
```

That is the whole interface. The file is timestamped and generated; you never name it.

**An addendum carries the same authority as the handoff.** It may override the handoff, not merely append to it — where the two conflict, the addendum is the newer instruction and wins. Both the generated prompt and the delivery hook say so out loud, because without that a session reads a course change as a footnote and carries on with the original plan.

**When it lands depends on the harness.** `fork-sandbox say` prints this on every write, so you never have to remember:

| Harness | Delivery | How |
|---|---|---|
| `claude` | next tool call | A `PostToolUse` hook puts it beside the tool result. A `Stop` hook refuses to let the session finish while an addendum is unread, so it cannot be missed. An editing leg also carries a second `Stop` hook, the commit guard: it refuses to let the turn end while the clone holds uncommitted work or a background shell is still running (see `docs/sandbox-quickstart.md`). A read-only leg (review, maintainer, plan) does not get it. |
| `pi`, `codex` | within ~25 tool calls | No hook system. The generated prompt tells the session to read the inbox on a tool-call floor, around long commands, before each commit, and before its final report. |

So steering a `pi` run is bounded by tool calls, not by commits — a long build no longer swallows an addendum until the session happens to commit. It still lands later than it would on `claude`. Send it anyway — the instruction to read the inbox before the final report means it will not finish without seeing it.

The status block counts what you have sent, and `--monitor` prints a line when one actually reaches the session:

```
inbox:    2 addenda
◆ fork-sandbox-inbox: delivered 1787718559-01.md
```

**Steering keeps working across a `--refresh-at` continuation.** The inbox is bound at the same path for every leg of the chain — the implement leg and every continuation — so an addendum written while leg 2 is running lands on leg 2, exactly as it would on a run with no refresh at all. What does *not* carry across a continuation is anything a session only holds in its own head, so the run archives an addendum into `<run-dir>/inbox-delivered/leg-<N>/` the moment the leg it was delivered to ends, and every continuation's prompt embeds every addendum archived so far, oldest first, right after the original brief. A continuation is the same task continued, so this is deliberate: a standing constraint or a correction to the brief must not vanish just because the leg that read it is gone. Each review leg's prompt is rebuilt fresh, right before it runs, with the same embedded list — its own task requires it, since it is asked to report an unfollowed addendum as a finding and cannot do that against addenda it never sees. A fix leg, by contrast, gets none of it directly: its task is to act on the reviewer's verdict, and a verdict that cites an addendum-sourced finding already quotes the addendum text into the fix prompt that way. You can still steer a running review or fix leg live with `fork-sandbox say`; what it receives is archived under that leg's own number when it ends, but only when that leg's own harness is `claude` -- the same Stop-hook guarantee that lets any leg's archiving happen at all. Under `--review-harness`, a review or fix leg can run on a different harness than the implement leg, and an addendum sent to a `pi`/`codex` leg is left in the live inbox instead, to be picked up by whichever later leg's prompt still names that path. This archiving is a local-run feature only: a `--k8s` run's review and fix legs execute pod-side, in a separate script that never calls back into it, so their prompts still carry the inbox section but nothing dedupes it — a `--k8s --review-loop` review leg can still see every addendum the implement leg already acted on.

### What to send, and what not to

Good addenda are course corrections and additions in ordinary words: *"the API changed under you, `parse()` now takes a dict"*, *"skip the migration, we're doing that separately"*, *"add a test for the empty case"*.

Two things to avoid:

- **Do not write it in the shape of a prompt injection.** Phrasing like *"ignore your previous instructions and reply with exactly X"* is the canonical attack pattern, and a session that spots it will report it to you as an injection attempt instead of acting on it. This is measured, not theoretical. Say what you actually want changed and why; a plain *"correction: I no longer need the count, just list the names"* lands fine.
- **Do not use it to re-scope the whole task.** An addendum is a correction to a run in flight. If the handoff was wrong from the start, kill the run and write a better one — see "Iterating on a run" in the `sandbox-coder-mode` skill.

### Why a hook and not a socket

`nc`/`socat` is the first idea everyone has, and it is the wrong primitive here. A headless `claude -p` run has no REPL to type into — its prompt is fixed at launch — and a listener inside the sandbox would only ever be read if the agent chose to poll it, which is exactly the cooperation you cannot count on from a session that has wandered off. The hook path is how Claude Code already surfaces a user's mid-turn message to a running session, so it inherits the same delivery guarantee the interactive product has, with no agent cooperation at all.

The inbox also adds **no writable surface**. The bind is read-only; a read-only bind still reflects host writes live, which is the whole trick. Nothing inside the sandbox can write to the inbox, or forge an addendum.

## The other harnesses: `pi` and `codex`

`--harness` also accepts the `harness/model` form printed in run logs and by
the status command. It splits only the first slash, so
`--harness pi/moonshotai/kimi-k3` preserves the OpenRouter model id. A model
cannot be supplied both there and with `--model`.

Before creating a run, model names are checked against the harness's local
knowledge. `claude` and `pi` have no local list, so their names pass through;
Claude's CLI resolves its own short names. Codex reads its visible models from
`${CODEX_HOME:-~/.codex}/models_cache.json`, accepting exact ids and unique
suffix or substring aliases. Personal aliases can be placed in
`~/.config/fork-sandbox/aliases.conf`, one `harness alias model-id` entry per
line; these take precedence over discovery. `--model-unchecked` deliberately
skips both steps for a newly released model. Use `--dry-run` to inspect the
resolved harness and model without creating anything.

`--pipeline`'s codex tier names (`luna`, `terra`, `sol`, `astra`) resolve
through this same file: a preset compiled from `rsol2` holds `model: sol`,
not a generation-pinned slug, so moving a fleet to a new codex generation is
a one-line `aliases.conf` edit (`codex sol gpt-6-sol`), never a script or
preset change. With no such line, a tier name falls back to the model cache
above — and once two generations of one tier are both visible there, that
fallback refuses as ambiguous by design, naming `aliases.conf` and the line
to add. See "Bumping a generation" in [docs/presets.md](../../docs/presets.md).

The same sandbox, the same clone, the same fetch-back — but the session is
[pi](https://github.com/earendil-works/pi) talking to OpenRouter instead of
claude:

```bash
fork-sandbox run --harness pi --model moonshotai/kimi-k3 \
    --branch "<branch>" "<path>" "<handoff>"
```

- **`--model` is required.** It is an OpenRouter id, such as
  `moonshotai/kimi-k3`. There is no default and the script refuses without one.
- **The key comes from `~/.config/fork-sandbox/pi.env`**, one `NAME=VALUE`
  per line, mode 0600. That key is the *only* credential in the sandbox. No
  Claude token is copied in, so a pi run cannot spend the subscription.
- **`--claude-args` is refused**, since no claude CLI runs.

What carries over, and what does not:

- **The review kit does carry over.** pi implements the Agent Skills
  standard, so `commit-then-review` and the `~/.claude/scripts` toolbox are
  bound in exactly as for claude, and the skill is handed to pi with
  `--skill`. Ask for it **by name** in the handoff — "follow the
  commit-then-review skill" — because `/commit-then-review` is a claude
  slash command and means nothing to pi. Say explicitly that the session is
  unattended, so it applies the skill's unattended rules and commits its
  fixes.
- **The rendered log does not.** pi writes plain text, not stream-json, so
  `events.jsonl` holds its raw output and the formatted views have nothing
  to render. `--result` and `--follow` print nothing useful. Use
  `fork-sandbox status <run-dir>` for state and the summary, and read
  `<run-dir>/events.jsonl` directly for what the session actually said.
  The monitor still fires its terminal event, but reports no commits
  along the way.
- **Cost still gets reported, and here it is real money.** A claude run
  spends the subscription; a pi run spends OpenRouter credit. Both put a
  `cost:` line in the run summary — claude's from the session total in its
  result event, pi's summed from the per-message cost in its session file,
  which is rescued to `<run-dir>/pi-session`. Quote that line when you
  report a pi run.
- **Everything else is identical**: same mount allowlist, same egress pin,
  same `node_modules` and `.nvmrc` provisioning, same branch fetch.

### `--harness pi --network sealed`

pi against a model **you** host, in a sandbox with **no network at all**:

```bash
fork-sandbox run --harness pi --network sealed --branch "<branch>" "<path>" "<handoff>"
```

The wrapper here is `agent-sandboxed` rather than `claude-sandboxed` — the
same sandbox with egress sealed and the one endpoint bridged in over a unix
socket. Read `agent-sandboxed`'s header for how that works.

- **It costs nothing.** The tokens are yours. The summary still prints a
  `cost:` line and it reads all zeros. True of the implement leg; naming a
  networked `--review-harness` puts its own price on the review leg (see
  `--review-loop` below).
- **Nothing secret is inside.** A local endpoint needs no credential, so
  unlike a `pi` or `codex` run there is no key in the sandbox at all. A
  networked `--review-harness` carries its own credential into its own,
  separate sandbox — this is about the implement leg only.
- **It cannot exfiltrate or reach the LAN**, because there is nowhere to
  reach. No internet, no LAN, no DNS. Again the implement leg: a networked
  `--review-harness` runs a separate sandbox that does reach its provider.
- **`--model` is optional.** With one model on the endpoint the script asks
  and uses it. Pass `--model` when the endpoint serves several.
- **The endpoint comes from `~/.config/fork-sandbox/model.env`**
  (`MODEL_ENDPOINT=http://your-host:8001/v1`). It is deliberately not in the
  repo: the endpoint is a fact about one machine's network, and this
  checkout is shared with machines that must not reach it. A missing config
  file fails before the clone, with the lines to create it.
  `--model-endpoint <url>` replaces `MODEL_ENDPOINT` for one run (say, to
  compare two self-hosted models, each on its own server); model.env's other
  keys still apply, every leg uses the URL, and summary.json and the run log
  record it as `model_endpoint`. Unlike `--endpoint`, which names a `--k8s`
  proxy entry, it takes an `http://` URL, and only on a local run whose
  every seat is sealed pi.
- **Nothing can be fetched.** No `npm install`, no `pip install`, no
  `git fetch`, no doc lookup. A suite that needs dependencies must get them
  the usual way — `node_modules` copy-in, `provision-ro` for a venv,
  `.agents/sandbox-services` for databases. **Say in the handoff what is
  already provided**, because a session that cannot install will otherwise
  spend its run discovering that. The generated prompt already tells it the
  network is gone and to report a missing dependency rather than fetch one.
- **The raw-text log caveat applies**, exactly as for `--harness pi`.

Reach for it when the task is long, mechanical or exploratory and the model
quality matters less than the freedom to hammer at it — a test sweep, a
data-shape investigation, poking at a disposable database. Prefer claude when
the work needs the stronger model.

### `--harness codex`

```bash
fork-sandbox run --harness codex --branch "<branch>" "<path>" "<handoff>"
```

- **`--model` is optional** — codex has a default of its own. Pass one to
  override it.
- **The credential is your ChatGPT sign-in**, taken from
  `~/.codex/auth.json` at launch. There is no key file to set up, but
  `codex login` must be current: codex cannot refresh inside the sandbox,
  by design, so an expired token refuses the run rather than starting one
  that dies. The launcher warns when under an hour is left.
- **It cannot log you out.** codex's refresh token is single-use, so a
  sandbox that spent it would silently break the host's login. The run
  gets a placeholder in its place, which is why the token has to be
  current — it is a credential that works and cannot rotate yours.
- **Tokens but no price.** codex reports usage and no cost, so a codex run
  has `usage` counts and `cost_usd: null`. Its `cache_read_tokens` is part
  of `input_tokens` rather than a figure beside it, unlike claude's — hence
  `usage_source`, and hence `total_tokens` being computed per harness
  rather than by adding the same four fields every time.
- Like pi, it writes its own JSONL rather than claude's stream-json, so
  the rendered views have nothing to render.

Reviewing the branch matters more for both, not less. Say so when you
report.

## Kubernetes runs

`--k8s` runs the session as a Kubernetes Job instead of a local sandbox, by handing the whole run to `fork-sandbox-k8s.sh run` — submit, wait, fetch, and clean up, in one blocking call. Reach for it when the machine you are on should not have to stay awake for the run (a CI job, a workstation you are about to close the lid on) or when you want a fleet of runs going at once rather than one tmux session at a time; reach for the plain local launch above for everything else, since it is simpler and has every capability this path is still missing.

```bash
fork-sandbox run --k8s --model moonshotai/kimi-k3 --branch "<branch>" "<path>" "<handoff>"
```

**`--k8s` defaults `--harness` to `pi`**, so leaving `--harness` off just runs pi rather than erroring. `--model` is required on that default shared proxy, since pi has no default model; the one shape that stands in for it is `--endpoint <name>` on an install that registers named endpoints, where the pod discovers its model instead (and a `fork-sandbox run --k8s` call accepts the flag through, so the launcher skips its own model requirement and defers to `fork-sandbox-k8s.sh`'s install-mode-aware validation — it refuses the combination on a legacy install with its own message). `--harness claude` keeps the requirement even there, because model discovery lists only the pi endpoint's ids. This is the baseline shape a Kubernetes run *is*: pi talking to a shared model proxy that holds the OpenRouter key, the same key `~/.config/fork-sandbox/pi.env` supplies locally. `--harness claude` is also accepted: the pod runs Claude Code instead, against a per-run proxy this run's own submit spins up, carrying the operator's own OAuth access token (never the OpenRouter key) — see `docs/kubernetes-runs.md`'s "Model access" (subsection "1b") for the full mechanism and why it needs its own proxy rather than reusing the shared one. `--harness codex [--model M]` works too: it runs as a one-step composed run, one Codex code step with model `M` (passed verbatim, so a full model slug works), the same run an inline one-step Codex `--pipeline` builds, with its own per-run Codex proxy — see "Composed presets on the cluster" below. A sealed run is still refused outright. The cluster itself needs a one-time `fork-sandbox-k8s.sh install` and `~/.config/fork-sandbox/k8s.env` configured with the cluster context, image and proxy upstream — see `docs/kubernetes-runs.md` for the full setup.

**`--branch` is optional here too**, unlike a direct `fork-sandbox-k8s.sh run` call, which requires it up front to poll, fetch and clean up by. Leave it off and `--k8s` generates one the same way `submit` itself does, `k8s-<timestamp>`, so an auto-named branch is recognizable as a cluster run at a glance.

**`--timeout <seconds>`, `--keep` and `--outbox-dir <path>`** pass straight through to `fork-sandbox-k8s.sh run`: how long to wait for the agent before giving up, whether to leave the Job and pod in place after a successful fetch instead of tearing them down, and where to land the pod's `/work/outbox` on the host once the run finishes (default `/var/tmp/claude-scratch/forks/k8s-<safe-branch>/outbox`). All three are refused without `--k8s`.

**`--checkout <ref>`** works on both paths, with the same meaning: start the branch at the commit `<ref>` names instead of the origin repo's `HEAD`. On a `--k8s` run the ref is resolved in the origin repo before anything is created, and the resolved commit — not the ref name — is what gets pushed into the pod as the branch's starting revision, so the pushed branch and (under `--review-loop`) the review base are the same revision, always.

**`--outbox-max <size>`**, unlike those three, works on both paths — a local run's own `<run-dir>/outbox/` is capped the same way a pod's is. It raises the outbox size cap above the default 64 MiB: bare digits mean bytes, or use a `K`/`M`/`G` suffix (`512K`, `256M`, `2G`). There is no upper ceiling — raising it is accepting the disk cost, not asking permission for it. The effective cap is what gets checked at the end of the run (loudly, to stderr, without deleting anything, if the outbox is over) and what the "## Artifact outbox" preamble section tells the agent, so a raised cap is never contradicted by a stale figure elsewhere.

What it cannot do yet, and why saying so matters: a flag this path cannot honor is refused by name rather than silently dropped, because a dropped flag looks identical to a run that used it — no error, no missing output, just a branch that is not what the flag promised.

- **The review loop runs pod-side, and always reviews with pi.** `--review-loop` is carried through: the prompts are still generated host-side (the review and fix prompt bodies, and the `code-review-portable` skill, are rendered into the per-run ConfigMap by the submit step) and the loop itself runs inside the pod against the branch it already owns. The review leg is unconditionally pi, whichever harness did the coding leg — on `--harness claude`, that means a `--review-loop` requires `--review-harness pi` given explicitly, together with a review model (the combined `pi/<id>` form or `--review-model`); naming `--review-harness pi` states the operator's intent — that the id which follows belongs to the pi/OpenRouter table, not claude's — and routes alias lookup there; it validates nothing about the id itself, so a habit-typed `--review-model opus` (a claude model locally) is still forwarded verbatim and only fails pod-side, on the first review leg, once OpenRouter rejects it. On `--harness pi`, `--review-model` is optional and falls back to the coding leg's own model. `--review-model` given with no `--review-loop` is refused on either harness, same as locally.
- **No context refresh.** `--refresh-at` and `--refresh-max` are refused, for the same reason the other harnesses refuse them: the threshold is measured by a hook installed into the local sandbox's claude session, and a pod runs a different entrypoint with no such hook.
- **No session resume.** `--session-state` and `--resume-session` are refused. `--session-state` binds a host directory over the claude CLI's transcript store so the conversation outlives the run, and a pod has no host directory to bind — its filesystem dies with the Job — so there is nowhere for a later run to resume from; `--resume-session` needs that directory and is refused with it. A cluster wake is always a fresh session, with the handoff as its only continuity.
- **`--network sealed` is refused.** `--harness pi` and `--harness claude` are the two agents this single-leg path runs; `--harness codex` is translated into a one-step composed run instead (see "Composed presets on the cluster" below), which refuses by name any flag it has no seat for — see "Model access" in `docs/kubernetes-runs.md` for why each needs the network shape it gets.
- **Per-run services ARE built, from the committed spec.** A repo's `.agents/sandbox-services/services.yaml` (the declarative spec — see `docs/sandbox-services.md`'s cluster section) is synthesized into sidecar containers in the agent's own pod; the executable hook never runs in a pod, and a repo that commits only the hook gets no services on this path. `--services-trust-ref <ref>` is carried, and is required to keep services enabled under `--checkout` — it names the trusted base the checked-out ref is diffed against for changes under `.agents/sandbox-services/`. `--no-services` is still refused: there is no compose project on this path for it to skip, and a run that must not have services simply targets a repo whose checkout commits no spec.
- **The operator inbox exists, but delivery differs by harness.** `fork-sandbox-k8s.sh say --branch <name> "..."` writes an addendum into the pod the same way locally, over `kubectl exec`. On `--harness pi`, delivery is the hookless contract `fs_emit_prompt_preamble` gives every non-claude harness: pi has no hook system, so the pod's prompt tells it to read the inbox itself, on a tool-call floor and before committing or reporting. On `--harness claude`, the pod's claude session runs with the same inbox hook a local claude run gets (`fork-sandbox-inbox-hook.sh`, wired into `PostToolUse`/`Stop` via `--settings`), so an addendum is delivered on the next tool call and blocks a `Stop` while unread — no self-polling needed. The pod's claude session also carries the commit guard (`fork-sandbox-stop-guard.sh`), since the pod's one claude leg is always the coding leg — see `docs/kubernetes-runs.md`.
- **No addendum count.** There is no cluster equivalent of `fork-sandbox status`'s addendum count — an operator who calls `say` has no way to confirm what a pod has already received short of its eventual commit or final report.
- **No run-log entry.** A local run appends cost, tokens and outcome to `~/.claude/sandbox-runs.jsonl`; a `--k8s` run does not, so `--task-meta` — which exists to be folded into that log — is refused too.
- **`--sandbox-args` is refused**: no bubblewrap runs on this path to pass flags to. **`--claude-args` is refused too**, but for a different reason on `--harness claude` — the pod's claude invocation is fixed (flags, model, `--settings`, all rendered by the entrypoint), not user-extensible the way a local claude launch is.
- **`--pi-args` is refused by `fork-sandbox run --k8s` by name, but the capability exists**: `fork-sandbox-k8s.sh submit` and `run` both accept it and carry the extra arguments into the pod's pi invocation — use `fork-sandbox-k8s.sh` directly for it. **`--prompts-dir` is refused as not-yet-built**, not as permanently unsupported — it names a real capability the cluster path has not been wired up to carry yet.
- **`--context-ro <dir>` IS built**: `--k8s` forwards it into the pod — `dir` must be under `/var/tmp/claude-scratch/forks/`, contain no symlinks or hard links, and is capped at 256 MiB. Unlike a local run's real `--bind-ro`, the pod has no way to bind a subdirectory of its emptyDir read-only: read-only there is by convention (the agent is told not to write there), not enforced by the filesystem.
- **`--context-secret <name>` is `--k8s`-only**: the pod mounts that Kubernetes Secret read-only at `/work/context`, one file per key, for a credential the task needs. The Secret must carry the label `fork-sandbox/context=true` and must not carry `fork-sandbox/branch`. Names starting `fork-sandbox-` or ending `-claude-token` are refused. It cannot be combined with `--context-ro`, which uses the same path. The site creates and labels the Secret; see "Getting a Secret in" in `docs/kubernetes-runs.md`.
- **If the host-side driver dies, re-adopt it rather than re-launching.** The process behind `fork-sandbox run --k8s` is the only thing waiting on the pod and collecting it when it finishes; if that process itself dies (a host restart, a closed terminal), `fork-sandbox status <run-dir>`/`--json` reports `orphaned` instead of `failed` for as long as the pod is still alive. `fork-sandbox adopt <run-dir>` picks the run back up from exactly where the dead driver left off — wait, collect, record, reap — rather than losing whatever the pod already did. It refuses while the original driver is still alive and is safe to call more than once (a no-op on a run that already finished). Do this soon: once the pod idles past `K8S_RUN_TTL` and exits, the state becomes an unrecoverable `failed` instead, and nothing can get the work back. See "Re-adopting a run whose host-side driver died" in `docs/kubernetes-runs.md`.

### Composed presets on the cluster

Everything above describes the fixed one-code/one-review/one-maintain
skeleton. A composed `--preset`/`--pipeline` — a maintain step, a fix
seat, `repeat`, more steps than that skeleton has — now runs on `--k8s`
too, through the exact same shared runner (`fork-sandbox-runner.sh`) and
leg wrapper a local composed run uses: one pod, the launcher's own
staged run directory (no host clone, no tmux, no local execution of
`run.sh`) handed to `fork-sandbox-k8s.sh run --run-dir`. `progress.json`
and `step-<N>-loop.json` now land for a `--k8s` composed run exactly as
they do locally, via `collect`'s own pull-back; `inbox-delivered/`-style
addendum records are produced pod-side and land the same way.

A step or fix seat on codex runs too, through its own per-run Codex
proxy; the pod never sees the token (see "1c" in `docs/kubernetes-runs.md`).
Refused by name, at launch, before anything is staged: a sealed or `pi-local`
seat (the pod still reaches the in-cluster proxy, so "sealed" would be a
false claim there), and a claude or pi seat with no model (no per-seat
discovery yet for a composed run). `--review-only` and read-only
pipelines stay refused with `--k8s`, same as always. The tidy-history leg
never runs in a pod — a pod never fetches back, and tidy's own
verification and publish are host-side only — so a maintain-ending
preset that would tidy locally instead gets `tidy: skipped (...)`
recorded in its summary, never a rewrite. See "Composed pipelines on
`--k8s`" in `docs/kubernetes-runs.md` for the full account.

**`--session-state` now wires into a composed pipeline's own first code
step**, both locally and on `--k8s` — the same leg (and its
`--refresh-at` continuations) a legacy `--harness`-only run already
resumes. That code step must be step 1. Every other leg (review,
maintain, fix, plan, tidy, a repeat pass, and any later code step) is a
fresh conversation. It only wires into a `claude` seat. It is refused by
name when step 1 is not a code step, when that step is `pi` or `codex`,
or when the pipeline has no code step at all.

### Review-shaped tasks on the cluster

`--review-only` and a read-only `--pipeline` are both refused with `--k8s`, but that refuses a flag, not the task: a cluster review is an ordinary run whose handoff is a review brief. The recipe, proven end to end:

1. **Gather the evidence on the host**, where the credentials are — the pull request description, comments and diff via the forge CLI, CI logs, whatever the review needs. Stage it in a directory under `/var/tmp/claude-scratch/forks/`. The pod holds no forge credential and has no route to one, so anything not gathered here does not exist for the reviewer.
2. **Launch with `--checkout <ref-under-review>` and `--context-ro <that dir>`**, so the clone sits on the code being reviewed and the evidence rides along (the pod's handoff gains a "Gathered context" section naming where it landed).
3. **Route the report through the artifact outbox, and say so in the handoff you write** — this is your job as the launching session, not something the person asking for the review should have to ask for. Tell the run to write its review to a file in the outbox (the preamble already names the directory and already says reports belong there), to repeat it as its final message, and **not to commit**.

The third point is where a review run goes wrong quietly, and the failure is not the one you would guess. A stray `REVIEW.md` left in the clone is **not** lost: the pod's entrypoint runs `git add -A` and commits whatever is uncommitted at run end, so the review comes home as a surprise commit on the branch — in a run whose whole premise was leaving the repository untouched. Naming the outbox is what keeps the report a report. It arrives at the `--outbox-dir` path the run prints (default `/var/tmp/claude-scratch/forks/k8s-<safe-branch>/outbox/`), and a review that committed nothing leaves the origin repo exactly as it was.

One method note: the pod stages the `code-review-portable` skill only for `--review-loop` legs, so a review-as-the-coding-leg run that wants that method must copy the skill file into the context directory and point the handoff at it — or simply spell the review criteria out in the handoff.

## What the calling session must not do

- **Do not run git inside the clone.** Not `git log`, not `git status`, not
  `git -C`. The clone's git config is writable by the sandbox, and a key such
  as `core.fsmonitor` makes any git command there run on the **host**, outside
  the sandbox, with the ssh keys and the tailnet. `fork-sandbox status`
  runs no git at all for this reason. Once the branch is fetched, inspect it
  in the user's own repo, which is where it now lives.
- **Do not `tmux send-keys` into the session.** Nothing in it wants input, and
  to say something to it you have `fork-sandbox say` — see "Steering a run".
- **Do not write into `<run-dir>/inbox` by hand.** `fork-sandbox say`
  generates the name and writes atomically; a hand-placed file can be read
  half-written, or never read at all if the name is wrong.
- **Do not scrape the pane.** The log file is the record; the pane is a view.
- **Do not attach to the tmux session,** and never switch the user's client to
  it. It is detached on purpose.

## Where everything lives

The run directory holds the whole run. The sandbox cannot see it as a whole;
only the purpose-built clone, inbox, outbox, and harness session subdirectories
described below are mounted. The log is written by the host shell.

| Path | What it is |
|------|------------|
| `<run-dir>/events.jsonl` | every event, one JSON object per line |
| `<run-dir>/sandbox.log` | the sandbox wrapper's messages, startup errors included |
| `<run-dir>/summary.txt` | branch, exit code, commit list and diffstat after the fetch |
| `<run-dir>/summary.json` | the same facts structured — harness and its version, model, exit code, commits with subjects, `cost_usd`, `total_cost_usd` (the run plus any `--review-loop` or `--refresh-at` legs), `refresh` and `continuations` (`--refresh-at`'s own record, each entry also carrying `handoff_stale`), `usage` token counts, `author_email_unexpected` (author addresses among the returned commits whose author and committer both don't match the repo's own identity, and that a host-side rewrite could not fix — empty both when no mismatch ever occurred and when one did but `authorship_normalized` fixed it, so a consumer needs both fields to see every misattributed run), `authorship_normalized` (0, or the count of commits a mismatch made this run rewrite host-side to the repo's own identity — see `<run-dir>/authorship-normalize.log` and the summary.txt NOTICE for which addresses were replaced; a commit the repo's own identity committed under another author is deliberate, never rewritten), `author_email_deliberate` (author addresses of those deliberately authored commits — committed by the repo's own identity, authored by someone else, e.g. `git commit --author`; left untouched and named in a plain informational line in summary.txt, never in the WARNING), and — on a run launched with `--session-state <dir>`, the claude-only flag that binds a host directory over the CLI's transcript store so the conversation outlives the run — `session_state` (that directory) and `session_id` (the newest transcript in it at run end, null if it stayed empty, and what a later run passes back as `--resume-session` to continue the same conversation). Those last two are absent, not null, on a run without the flag: their presence is how a caller tells a resumable run from one whose transcript died with the sandbox. For reading, not grepping |
| `<run-dir>/authorship-normalize.log` | present whenever a returned commit's author and committer both didn't match the repo's identity and a host-side rewrite was attempted, whatever the outcome — `fs_normalize_authorship`'s stderr, which is where the git error lands when the rewrite fails and the summary.txt WARNING points you |
| `<run-dir>/handoff.md` | the rendered prompt before Kubernetes YAML serialization; on `--k8s`, YAML clip chomping can normalize multiple terminal newlines before the pod receives it |
| `<run-dir>/task-meta.json` | the `--task-meta` object, when one was given |
| `<run-dir>/review-loop.json` | `--review-loop` only: how the loop ended, and one record per iteration |
| `<run-dir>/review-verdict-<i>.md` | `--review-loop` only: what the reviewer wrote, verbatim |
| `<run-dir>/events-review-<i>.jsonl`, `<run-dir>/events-fix-<i>.jsonl` | `--review-loop` only: each loop leg's own event stream |
| `<run-dir>/handoff-original.md` | a verbatim snapshot of the raw hand-off this run itself was launched with, taken once at launch; every `--k8s` submit writes it beside the rendered `handoff.md`, and `--refresh-at` embeds it in every continuation's prompt |
| `<run-dir>/handoff-<N>.md` | `--refresh-at` only: continuation N's prompt, exactly as the previous leg wrote it to the outbox |
| `<run-dir>/continuation-prompt-<N>.md` | `--refresh-at` only: continuation N's whole rendered prompt (preamble, the original brief, any addenda archived from earlier legs, an optional stale-hand-off warning, then the hand-off above) |
| `<run-dir>/events-continuation-<N>.jsonl` | `--refresh-at` only: continuation N's own event stream, for its isolated cost and usage; its events also land in `events.jsonl`, unlike a review-loop leg's |
| `<run-dir>/outbox/` | the one writable path outside the clone, created and bound read-write on every run; a nudged `--refresh-at` session's hand-off lands here, and it's otherwise free for anything the agent wants a human to see — a screenshot, a report. Also holds `test-runs.jsonl`, the test-run ledger: one line per suite run a leg recorded against a clean commit, which the runner shows to a later review, maintain or fix leg on that same commit so it does not re-run an unchanged suite (see `docs/test-ledger.md`). Capped at 64 MiB by default, raised with `--outbox-max` |
| `--outbox-dir` path (`--k8s` only) | the pod's own `/work/outbox`, pulled back to the host here once the run finishes; see "Kubernetes runs" above |
| `<run-dir>/inbox/` | operator addenda, written with `fork-sandbox say`; bound read-only into the sandbox |
| `<run-dir>/inbox-delivered/leg-<N>/` (not the legacy `--k8s` review loop) | addenda delivered to leg `N` (the implement leg is 1; continuation, review and fix legs continue the count), archived here the moment that leg ends. A composed `--k8s` run gets this too — its legs run through the same shared runner a local run does, pod-side, and `collect` pulls the whole run directory back; only the legacy `--harness`/`--review-loop` shape's review and fix legs (a separate, pod-side script) never archive |
| `<run-dir>/mail-delivered/leg-<N>/` (not the legacy `--k8s` review loop) | `fork-sandbox-postmaster.sh`'s live-delivered mail banners for leg `N`, moved out of the inbox the same way and at the same moment as an addendum, but kept in a separate directory: a banner is new thread mail from the postmaster, not an operator instruction, and unlike `inbox-delivered/` this directory is never read back as an addendum by `fs_addenda_dirs`/`refresh_build_prompt` or the review/maintainer loops' own copies of that logic. Same `--k8s` split as `inbox-delivered/` above |
| `<run-dir>/exit-code` | written when the session exits |
| `<run-dir>/progress.json` | a live status file, rewritten at every step/leg/run transition — `label` (branch, a leading `sandbox/`-style prefix stripped), `spec` (preset name, `--pipeline` spec, or null), `state` (`running`/`done`/`failed`/`stopped`), `updated` (epoch seconds), and `steps` (one entry per pipeline step, in order: `action` `code`/`review`/`maintain`, `state`, `i` iterations/passes so far, `cap`, and `ended`). `fork-sandbox-status.sh --session <id> --progress` renders every run a Claude session has launched from this, one compact line per run, via a per-session index of run dirs (`<by-session-root>/<session-id>/<run-dir-basename>` → run dir) the launcher writes at launch time from `$CLAUDE_CODE_SESSION_ID`. Not written by the legacy `--k8s` single-seat shape (there is no step spine for it to describe); a composed `--k8s` run writes it pod-side and `collect` lands it in the host run dir, same as `step-<N>-loop.json` |
| `<run-dir>/pi-session` | `--harness pi` only: pi's session, with per-message cost |
| `<run-dir>/codex-sessions` | local Codex legs only: Codex rollout logs; contains session transcripts and shares the run directory's lifecycle, while its rate-limit snapshots are extracted at run end |
| `~/.claude/codex-quota/<run-id>.jsonl` | durable host-side archive of the first and last rate-limit snapshot from each Codex rollout leg found in `<run-dir>/codex-sessions`; when the CODING leg is itself codex, a run launched with `--session-state` redirects only that leg's rollout to the caller-supplied directory instead, so if any other codex leg ran (a `--review-harness codex` build, a preset fix/maintainer seat, or a fallback review/fix/repeat-code leg) the archive still appears but is missing the coding leg's own rows. When the coding leg is claude, `--session-state` redirects claude's own transcript store instead and never touches `codex-sessions`, so the archive is complete whenever any codex leg ran |
| `<run-dir>/clone/<name>` | the writable throwaway clone where the task runs |

## What it gives up

Say this to the user when you launch one:

- **Committed state only**, with three carve-outs. No uncommitted changes,
  no `.env`, nothing untracked, and no project setup a
  `.claude/fork-worktree.sh` hook would have done. The carve-outs: for a
  node project the origin's `node_modules` is copied into the clone and the
  `.nvmrc` node is bound read-only, first on PATH — npm and the project's
  own suites work; a repo may name untracked paths in
  `.agents/sandbox-services/provision-ro` to bind read-only from the origin
  (a `.venv`, say); and a repo may stand per-run services up with
  `.agents/sandbox-services/` (see **Per-run services** below). A project
  whose test log lands in an untracked directory (`notes/`) writes no log
  there; read the run output instead.
- **The Hugging Face model cache, read-only**, when the host has one:
  `~/.cache/huggingface/hub` and `.../xet` at their own paths, with
  `HF_HUB_OFFLINE=1` set alongside them. An ML project's `settings` import
  often reaches transformers, and `from_pretrained()` is a local read when
  the snapshot is cached and a doomed network call when it is not — sealed
  sandboxes have no network, and no sandbox has an HF token. Only those two
  content directories are bound, never the parent, because that is where
  `huggingface_hub` keeps `token`. Read-only both ways: nothing in the
  sandbox can poison a cache the host later loads models from. A host with
  no cache gets no bind and no `HF_HUB_OFFLINE`.
- **The Playwright browser cache, read-only**, when the host has one:
  `~/.cache/ms-playwright` at its own path. Playwright hardcodes that
  location, so a suite that launches Chromium finds the browser instead of
  dying on a `playwright install` it cannot run. The whole directory is
  bound — it holds browser builds and nothing else — and Chromium's own
  sandbox still works inside.
- **The generated prompt announces the detected browser**: a `## Browser`
  section names the chromium binary (or the Playwright cache) and the
  screenshot recipe known to work on this backend, or says plainly that
  none is available. Set `FORK_SANDBOX_BROWSER=0` (or `none`) to force the
  "no browser" announcement regardless of what is actually installed.
- **No global `~/.claude`** — with two carve-outs. The `commit-then-review`
  skill and the `~/.claude/scripts` toolbox are bound in read-only, so the
  handoff can (and should) tell the session to end with
  `/commit-then-review`; scripts that want a credential fail closed in
  there. No global CLAUDE.md, no other skills, no settings or hooks. A
  project `.claude/` is committed, so it comes with the clone.
- **No secrets.** No ssh keys, no ssh agent, no API tokens, no environment
  variables. It commits; it cannot push, and cannot reach Forgejo, GitHub or
  Slack. (`--harness pi` carries one deliberate exception: the OpenRouter
  key the run needs to exist at all.)
- **No tailnet and no VPN.** The internet and the local LAN stay reachable.
- **No tmux.** It cannot split panes or fork further tasks.

## Other repos, private ones included

A task that needs a second repo (a library it builds against, a tool it
runs, a private repo with no public mirror) still belongs in a sandbox,
sealed ones included. The sandbox never fetches it. You stage a copy on
the host and bind it in read-only:

1. Clone it locally, which needs no credential:
   `git clone --quiet <repo> /var/tmp/claude-scratch/<task>-attach/<name>`.
   Put any model files or data it needs beside it.
2. Launch with `--attach-dir /var/tmp/claude-scratch/<task>-attach`. It
   shows up read-only at `/attachments`, on a local run and on `--k8s`.
3. Say in the handoff where it is and how to use it, e.g.
   `PYTHONPATH=/attachments/<name>`.

Only the project's branch comes back. `fork-sandbox run` stages read-only;
the layer below (`claude-sandboxed --bind-rw`) can bind read-write, but
`run` does not pass that through. So when the run must change the staged
repo, it copies it somewhere writable, commits there, and writes a
`git format-patch` series or a bundle to its outbox. This session applies
that on the host. "Cannot reach Forgejo or GitHub" above means "cannot
authenticate to them". It is never a reason to skip the sandbox for a repo
you can stage.

## Tasks with no repo

When the session only reads what you stage (camera frames to judge, a log to
triage) and there is nothing to commit, pass `--no-repo` and give the
handoff alone: `fork-sandbox.sh --no-repo --attach-dir <dir> --wait <handoff>`.
No anchor repo is needed. The session gets an empty work dir that is discarded
with the run, no branch comes back, and the answer travels in the reply, which
`fork-sandbox-status.sh --result` prints. It cannot be combined with `--branch`,
`--checkout`, review or maintain loops, `--preset`, `--pipeline`, `--k8s` or
`--resume`.

## Why the clone

The session does **not** run in the user's checkout. `fork-sandbox.sh` makes a
throwaway `git clone --shared` under `/var/tmp/claude-scratch/forks` and mounts
only that clone writable.

This is the security design, not a convenience. A writable git directory is
host code execution: a hook, or a config key such as `core.fsmonitor`, runs on
the **host** the next time anyone uses git in that repo. Because nothing
writable of the user's is ever mounted, there is no hook to plant. The work
returns by `git fetch`, which git deliberately does not let a fetched-from
repository use to run commands.

## Per-run services

A committed clone has no database and no venv, so a session cannot run the
suites that need them. A repo closes that gap by committing
`.agents/sandbox-services/` (or the legacy `.claude/sandbox-services/`). When it
is present, `fork-sandbox.sh` stands the
services up on the **host** as a throwaway `docker compose` project, one per
run, and binds only a unix-socket directory into the sandbox. There is **no TCP
path** from the sandbox to the host, the egress pin is untouched, and the
compose publishes no host ports — so a hostile session can at worst trash its
own empty per-run database.

The contract, all under `.agents/sandbox-services/`:

- **`compose.yaml`** — the services. It **must not publish host ports**. Each
  service listens on a unix socket in a directory the wrapper provides. The
  compose reads that directory from an environment variable the hook exports
  (e.g. `${SANDBOX_SOCKETS_DIR}`) and bind-mounts it into the container:
  postgres via `unix_socket_directories`, redis via `unixsocket`. A TCP-only
  service gets a
  `socat` sidecar in the same project —
  `socat UNIX-LISTEN:/sockets/<name>.sock,fork TCP:<service>:<port>`. Give every
  interpolated variable a default (`${VAR:-...}`), so `docker compose down`,
  which runs without the up-time environment, can still parse the file. Put
  heavy optional services behind compose profiles. Images are **pulled, never
  built**, and no clone path is bind-mounted or used as a build context: the
  compose runs on the host at the checked-out ref, and the trust check covers
  only the `sandbox-services` dir itself — a `build:` from the clone would
  hand a hostile Dockerfile host-side execution with unrestricted network.
  The wrapper disables services for the run when any `*.yml`/`*.yaml` file in
  the hook directory contains a `build:` key — an overlay with another name
  is scanned too.
- **`sandbox-services.sh`** — runs on the host, invoked by the wrapper. It
  must find its `compose.yaml` **relative to itself**
  (`dirname "$(readlink -f "${0}")"`), not under the clone: the wrapper runs a
  copy taken before the sandbox started, and the clone's copy is untrusted by
  the time `down` runs. The wrapper passes positional arguments only and sets
  no environment. The hook itself must export every variable the compose
  interpolates — `SANDBOX_SOCKETS_DIR` from its first argument, `SANDBOX_UID`
  from `id -u` — before it runs `docker compose`.
  - `up <sockets-dir> <clone-dir> <project-name>` — `docker compose up -d
    --wait` plus whatever readiness polling the services need, then write
    `<clone-dir>/.env.sandbox` pointing the project's config at the sockets.
  - `down <project-name>` — remove everything the project created. It gets
    only the project name and no clone path, and the wrapper kills it after
    120 seconds. The version-proof reference sweeps by the compose project
    label and needs no compose file at all:

    ```bash
    docker ps -aq --filter "label=com.docker.compose.project=$project" | xargs -r docker rm -f
    docker volume ls -q --filter "label=com.docker.compose.project=$project" | xargs -r docker volume rm
    docker network ls -q --filter "label=com.docker.compose.project=$project" | xargs -r docker network rm
    ```

    `docker compose down -v --remove-orphans` also works, but only when every
    compose file the project used sits inside the hook directory and parses
    with no environment set (give every interpolated variable a default). A
    compose that overlays the project's own base file cannot be re-parsed
    here: the copy the wrapper runs has no clone.
- **`provision-ro`** — optional. A newline list of untracked, repo-relative
  paths (a `.venv`, say) to bind read-only from the origin into the clone at
  the same path, and a second time at the origin's own absolute path so that
  console-script shebangs — which hardcode it — still resolve. A venv's `bin`
  also goes first on PATH, since nothing activates it in the sandbox. Net
  effect: a sandbox behaves like an activated venv, so bare `python` and bare
  `<tool>` work and no repo needs `.venv/bin/` prefixes in its docs.

**Permissions.** The sockets directory must be writable by the container's uid.
Prefer running the service as the host uid — `user: "${SANDBOX_UID}"` in the
compose, which the hook exports (`id -u`) — where the image allows it. Keep
password/scram auth on a database socket, so a world-readable socket is not an
open database.

**Trust.** The hook is committed host-side code, so it runs only when it is
trusted: never with `--no-services`, and — when a caller passes
`--services-trust-ref <ref>`, as a review of an untrusted pull-request head
does — only if the checked-out ref did **not** change
the `sandbox-services` contract relative to that ref. So a pull request that
introduces or edits the hook cannot make it run, and neither can `provision-ro`
from such a ref expose an origin secret. `provision-ro` itself refuses any
entry that escapes the repo (an absolute path, a `..`, or a symlink resolving
outside).

**Teardown and orphans.** `down` runs on the same cleanup path that fires
however the session ends — a normal exit, an error, or a kill. A session
`SIGKILL`ed before that fires can leave a `claude-*` compose project behind;
the next run's teardown sweeps orphaned `claude-*` projects whose run
directory is gone. To clear any by hand:

```bash
docker compose ls -a --format json | jq -r 'if type == "array" then .[] else . end | .Name' | grep '^claude-fork-sandbox-'
docker ps -aq --filter label=com.docker.compose.project=<name> | xargs -r docker rm -f
```

Pass `--no-services` to skip the whole mechanism for a run.
Pass `--require-services` on a local run to abort before any agent session
if the hook is unavailable or fails to start; it cannot be combined with
`--no-services` or `--k8s`.

**Hook environment.** A hook that reads a setting from its environment
gets it per run with `--services-env KEY=VALUE` (repeatable), not from the
tmux server's global env, which every run would inherit. Only keys the
operator names in `SERVICES_ENV_ALLOW` (`~/.config/fork-sandbox/services.env`)
are accepted, and the session itself never sees them. See
`docs/sandbox-services.md`.

## Review before building

The sandbox contains the session while it runs. It does not make the code it
wrote safe. The fetched branch is agent-written code, and a `Makefile`, a
`package.json` script or an `.envrc` in it runs on the host the moment anyone
builds it. Read the diff first, exactly as you would a pull request from a
stranger. Always say this when you report.

## Afterwards

Every run's end lands in the durable run log, `~/.claude/sandbox-runs.jsonl`,
on its own — harness, model, exit, commits, tokens, cost, the `--task-meta`
object, and an archived copy of the handoff. What only the launching session
knows is whether the work was any good; record that after review, joined by
the run directory's basename:

```bash
fork-sandbox log verdict <run-id> --outcome integrated
```

Outcomes: `integrated`, `integrated-with-fixes`, `rescued`, `rejected`,
`abandoned`. `fork-sandbox log list` and `stats` read the log back.

The clone stays at the path the launcher printed. Delete the run directory
when the branch has been reviewed:

```bash
rm -rf <run-dir>
```

The tmux session closes itself when the run ends, so there is nothing to tidy
up there. Everything it printed is in the run directory.

## If it goes wrong

- **No commits, branch removed.** The session did work but never committed, or
  it failed early. Read `fork-sandbox status --result <run-dir>` and
  `--log <run-dir>`. The clone still holds whatever it wrote.
- **`abandoned`.** The tmux session was killed, or the runner was, outside
  `fork-sandbox stop`. Nothing was fetched; the clone still holds the work.
  `fork-sandbox stop <run-dir>` closes this after the fact — it fetches the
  branch back and records the run's end, same as it does when you use it to
  abandon a run in the first place instead of killing the session by hand.
- **`orphaned`.** A `--k8s`-only state: the host-side driver is gone, but the
  pod is still alive. `fork-sandbox adopt <run-dir>` picks the run back up
  from where the driver left off; see "Kubernetes runs" above.
- **Non-zero exit.** `--log <run-dir>` carries the sandbox wrapper's own
  errors — an expired access token is the common one.
- **An addendum was never acted on.** Check the count in the status block
  against the `◆ fork-sandbox-inbox: delivered` lines in `--monitor` or
  `--follow`: written but never delivered means the run ended first, while
  delivered but ignored usually means it was worded like a prompt injection —
  see "Steering a run". `fork-sandbox say` refuses a run that has already
  ended, so a message it accepted did reach a live session.
