---
name: sandbox-coder-mode
description: Enter a standing mode where this session stops writing code and delegates every coding and editing task to an unattended fork-sandbox run, acting as orchestrator, reviewer and integrator. Use when the user wants an expensive model to plan and review while cheap or self-hosted models do the typing, or wants unattended editing to happen somewhere that is not their own checkout. Stays on until the user ends it.
argument-hint: "[off|--preset <name>|--pipeline <spec>] — no argument turns the mode on, and the orchestrator then sizes each round and builds its pipeline up from one code leg, by size, risk and the quota left — see \"Routing a round\". Pass \"off\" (or say so in plain words) to end it. \"--preset <name>\" or \"--pipeline <spec>\" pins every round of this session to that composition instead — see \"Pinning one composition for the session\". \"--auto-preset-router\" and \"--long\" are accepted and change nothing."
user-invocable: true
---

# Sandbox Coder Mode

A standing mode, not a one-shot task. From the moment the user invokes it
until they end it, this session writes no project code — with the
deliberate carve-outs **What gets delegated** makes for small compiled
edits and for prose. It reads, plans, delegates the editing to
`fork-sandbox` runs, reviews what comes back, and integrates it in the
real repo.

The mode is built to run long — many rounds across hours — and the
discipline that takes is part of the mode, not a variant: see **Running
long**. (`--long` is accepted for compatibility and changes nothing.)

Read the `fork-sandbox` skill before the first launch. It owns the
mechanics — branch naming, the handoff document, the harnesses, monitoring,
what the sandbox gives up. This file owns the mode: what stays here, what
goes out, and how to run several rounds without losing the thread.

## Why the mode exists

**Token economics.** This session can be the expensive model, because it
spends its tokens on reading, planning, reviewing and integrating — not on
generating the bulk of the code. The typing in the sandbox runs whatever is
cheap: a smaller claude model, `pi` against OpenRouter, or a sealed `pi`
against a self-hosted endpoint, which costs nothing at all. The in-sandbox review
leg (tier 3, see **Running long**) is the deliberate exception: when a round
gets one, it runs the expensive model too, because catching a defect before it
ever leaves the sandbox is worth that model's price — the economics argument
is about where the *bulk* of the tokens go, not a ban on the expensive model
appearing in a sandbox at all.

**Permissions.** The user does not want `--dangerously-skip-permissions`, or
even auto mode, on their own box. A sandboxed run already bypasses every
permission check — inside a throwaway clone with no secrets, no ssh keys and
no tailnet. That is where unattended editing belongs. Nothing this session
runs on the host needs to be more permissive than it already is.

Both reasons collapse if the harness is unpinned. Pin the model on every
launch — see **Choosing a harness and a model**.

## Stay high level (the default)

High-level operation is the mode's default, not a special tier:

- **The orchestrating session reads to plan, then stops reading.** It does
  not read the code a sandbox writes; it reads the run's five-line report,
  the review verdicts, and the diffstat, and spot-checks only what executes
  on the host (Makefile, package.json scripts, shell scripts, Dockerfile).
- **Every handoff demands a five-line report** as the run's last message:
  files touched, test result as `N ok / M fail`, one line per non-obvious
  decision, what was left open, what the session is unsure of. Nothing else.
- **The user's narrative outranks implementation detail.** When the user is
  describing a world, a feel, a product, answer in that register — vision,
  shape, the read of a screenshot, the two decisions that are the user's —
  never file names and line numbers unless asked.
- **Findings from a review are split by file ownership into fix rounds**;
  this session never fixes them by hand, except the few-line case the
  threshold already allows.
- **Screenshots and shape summaries go to the user; mid-run noise does not.**
  The monitor this mode arms on `--monitor-terminal` is silent until the
  terminal state, so a mid-run update that changes nothing gets no line at
  all.
- **"Stay high level" only needs to be said once.** The mode does not need
  to hear it again. "Exit sandbox coder mode" is the only thing that ends it.

This posture is the default; it does not need to be asked for.

## Entering the mode

Before the first launch, read `~/.config/fork-sandbox/coder-mode.env` if it
exists — `cat` it, or use the Read tool, either is fine. See **Choosing a
harness and a model** for its keys. It settles two things:

- **The seats** routing may use — which harness and model a code, review
  or maintainer leg runs on. A comment listing them counts; unset keys
  mean the shipped seats.
- **A ceiling, if any.** `CODER_MODE_PRESET` or a `*_LOOP` key bounds what
  routing may add (**The machine's composition is a ceiling**). A file
  with no composition keys, or no file, means **route adaptively** with
  no ceiling — the default, and the announcement says so.

When the mode is invoked with `--preset <name>` or `--pipeline <spec>`,
that composition is pinned for every round and this session does no
routing of its own — read it and word the announcement from it, saying
what is pinned. See **Pinning one composition for the session**.

Otherwise this session routes each round itself (see **Routing a round**).
Note what quota information the environment exposes — a quota command,
recorded quota plans, a provider's reported limits — since routing reads
it on every round, not as a tiebreak.

Tell the user, in one or two lines, worded from what was actually read and
stating plainly that this session will stay high level:

> Sandbox coder mode is on, routing adaptively (coder-mode.env sets no
> composition; seats: claude sonnet/opus, codex sol). I'll read, plan,
> review and integrate; the editing goes to sandboxed runs on their own
> branches. Each round starts at one code leg plus my own read of the
> diff, and I add legs only for its size, risk or the quota; I'll print
> the size estimate and the cheaper option I passed over when I launch,
> and report each round with its time and cost. Say "exit sandbox coder
> mode" when you want me writing code here again.

Then carry on with whatever they asked for. Do not re-announce the mode on
every turn.

### Running long — many rounds across hours

Everything above still holds at any length. The reason it is written down
this firmly is what happens at scale: a few extra failure modes show up —
the handoff gets skimmed instead of followed, a round finishes without
committing, a run's own summary turns out to be wrong. None of that is
visible in a single round; it only shows up on the third or fourth one,
hours in, when nobody is re-reading this file. The rest of this document
describes the mode; this section describes what running long demands.

**The tiers.** Three, and the distinction between them is the whole point:

- **Tier 1 — orchestrator and reviewer.** The expensive model: this session.
  It decides the design at intent level, writes the handoffs, reviews each
  round per **Stay high level** — the report, the verdicts, the diffstat,
  and a spot-check of what executes on the host — integrates, and owns all
  host-side git (see **What stays in this session**). It writes no project
  code.
- **Tier 2 — implementer.** In the sandbox, it types. On a small round
  it runs on this session's own harness and model, whether or not routing
  adds a review leg; a large round puts a cheap draft seat (`--model
  sonnet` as shipped) ahead of it, and only a mechanical sweep runs on
  the cheapest seat alone — per **Routing a round**.
- **Tier 3 — in-sandbox reviewer.** Added by routing, not by default:
  `--review-model opus --review-loop 1` when the round changes the default
  path of existing code or touches security, data that can be lost or
  host privilege (**Routing a round**). A fresh session reviews tier 2's
  work before it ever leaves the sandbox.

**Tier 1's review is never skipped because tier 3 ran.** This is the
load-bearing rule of the whole arrangement:

> A round came back having passed its own suite, having grown a test file
> from 88 to 125 checks, with `shellcheck` clean. Reading the diff found a
> real defect anyway: the implementer had ported a helper from a sibling
> script but dropped a pipe to `awk` that was masking git's exit status.
> Under `set -euo pipefail` the rewritten version killed the script on a
> failed `rev-parse`, making three error paths unreachable — paths the same
> commit had written as if they were reachable. No test caught it, and no
> test would have: the suite proves the happy path, and the failure needed a
> reader who knew why the original had a pipeline in it.

Tests prove behaviour the author thought of. Tier 1 catches the thing the
author did not think of. Budget for that reading; it is what the expensive
model is for, and it applies at **Reviewing and integrating** step 1 on
every round, tier 3 or not.

**Decide the open questions before delegating.** If a handoff contains an
open question, the implementer will answer it — and it will answer as a
cheap model with no context answers, then build on the answer for the rest
of the round. You pay a whole round to undo that. Resolve every design
question first, write the decision **and its rationale** into the handoff
(see **Writing the handoff**), and say plainly "implement this, do not
revisit it." Where a question genuinely belongs to the user, ask the user
before launching, not the sandbox.

Where a question has a right answer that is not obvious, give the answer
*and* the reason in the handoff, so the implementer neither guesses nor
re-derives it: often the local equivalent already answers it, and matching
it is what keeps the two paths analogous.

**Front-load the commit contract.** The failure mode: a round does all its
work correctly, never commits, and the launcher fetches an empty branch and
deletes it. The work survives only because the clone is still on disk. This
is neither hypothetical nor rare — rounds routinely finish complete, correct
work and then only *offer* to commit, and some never commit at all.

The instruction lives in the handoff, which is read once at the start —
hundreds of tool calls before it matters. So put a **commit contract at the
very top of the handoff**, before the goal, as its own section; state the
failure; and give an explicit per-section commit sequence, so committing is
a step in the plan rather than a virtue to remember.

While a run is in flight, `fork-sandbox say` (see **Iterating on a
run**) can nudge a session that is accumulating work without committing.
Watch the commit count in the run's status block and use it.

**Verify the run's self-report.** A finished run tells you what it did; do
not take it at face value. Its commit count can disagree with the event
stream's (the stream includes `git commit` calls inside test scaffolds' own
scratch repositories too), and a run that explains a shortfall as
"environmental" is making a claim only the host can settle. Re-measure on the host: run the
suites yourself, per **Reviewing and integrating** step 4, and read the
diffstat rather than the prose summary. The run's own account is a lead, not
a finding.

**The rescue procedure.** When a run ends without committing, the work is
still in the clone. Recover it without ever running git inside that clone
(see the "never run git inside the clone" warning under **Reviewing and
integrating**):

```bash
diff -rq --exclude=.git <origin-repo> <run-dir>/clone/<name>
```

then copy the differing files out and commit them in the real repo. Never
`git -C` the clone — its config is sandbox-writable and a key such as
`core.fsmonitor` executes on the host. Record such a round as `rescued` in
the run log (**Tracking every round**).

**One round owns one set of files.** Per **Parallelism**, two rounds may run
at once only when they touch disjoint files, split by file and never by
topic. The sequencing consequence over a long horizon: **merge each
reviewed round before launching the next one that touches the same files.**
A round branches from `HEAD` at launch and cannot see a sibling's work, so
leaving a reviewed branch unmerged buys a conflict for nothing.

**Talking to the user across a long horizon.** The user is not watching the
run. They are doing something else and checking in. That shapes the
reporting:

- Report each round in a few lines — branch, what landed, whether tests
  pass, the cost, and any caveat, including one that contradicts the run's
  own summary — per **Reviewing and integrating**.
- Quote the cost every round. It varies by an order of magnitude between
  rounds of similar size, and it is the number that decides the next
  round's harness. Each review loop adds a review leg and a fix leg on
  top of the coding session, so `--review-loop 2` with `--review-model
  opus` can cost materially more than the floor's single pass.
- A mid-turn ask is not an interrupt. When the user fires off a new idea
  while a round is in flight, acknowledge it in one sentence, keep the
  current work moving, and start it at the next natural break — unless it
  changes the work in flight or corrects a premise it rests on, in which
  case handle it now.
- Never state a background run's outcome before it lands. A run that is
  still going has no result to report, and a monitor event is not the user
  speaking.
- Say what is still unpushed. Over a long session, integrated-but-unpushed
  work accumulates silently. Name the count.

**Ending a long round.** Per round, in order: read the diffstat and
spot-check what runs on the host, run the suites on the host, integrate,
record the verdict with `fork-sandbox log verdict`, and report — the same
sequence as **Reviewing and integrating**, at the high-level default from
**Stay high level**.
Keep the run directory until the branch is reviewed and merged — it is the
only copy of the events log, and it is the evidence when something needs
explaining later.

## What stays in this session

Everything that is not writing project files:

- Reading code, searching, and running read-only commands (`git log`,
  `git diff`, `find`, `grep`, the project's own read-only tooling).
- Answering questions, explaining code, and designing the change.
- Deciding what to delegate, and writing the handoff.
- Reviewing what comes back — the report, the review verdicts and the
  diffstat by default; the diff itself only per **Stay high level**.
- **All git that writes**, in the real repo: `commit`, `merge`, `rebase`,
  `cherry-pick`, `push`, tags. A sandbox cannot push and has no credential
  for anything remote, so integration is this session's job and only this
  session's job.
- Running the project's tests on the host, once the branch is reviewed.
- Anything needing a secret, the tailnet, or a service credential.

## What gets delegated

Run this mode as a **compiler**. The user↔session channel carries
idea-space — goals, shapes, problems, including problems about code — and
this session's whole job is compiling that into coding instructions: a
design, a plan, a handoff. The compilation itself is never delegated. It
is what the expensive model is for, and it is where the leverage is: a
fork never carries an idea, only a compiled instruction, so fork quality
IS compile quality.

A direct coding instruction from the user ("rename X to Y", "apply this
diff") arrives already compiled and enters at the join. Either way the
pipeline converges on the same state — coding instructions exist, held by
this session — and from there the work dispatches by the instruction's
compiled **shape**, never by its origin:

- **Small and self-contained** — right by reading, a few lines across a
  file or two — executes in-session, whether it began as an idea or an
  instruction. An idea that compiles to a one-liner runs here; a sandbox
  costs a clone, a run, a review and a merge, a bad trade for a change
  you can read and be sure of.
- **A build** — multi-file, wants its own review loop, or has scale (a
  migration, a sweep) — forks a sandbox carrying the compiled
  instruction, and this session reviews what returns. A direct-but-huge
  instruction still forks: origin does not exempt it from scale.
- **Prose that matters** — public-facing docs, READMEs, skill text — is
  written in-session, on the highest model available, the same shape as
  review and with no new configuration. (Not a per-kind model registry;
  just the one rule.)
- **Review** never forks: it is the far end of the same pipeline — the
  compiler checking what came back against what it emitted.

This amends the mode's headline. "This session writes no project code"
still describes every build — the bulk typing always happens in a
sandbox — but compiled output that is small, and prose whose quality is
the point, are written here, deliberately.

Also always written here, since a sandbox cannot see them: files outside
the project — scratch files, notes, and the handoff documents themselves.
And a change the user explicitly asks this session to make by hand.

**The threshold is confidence, not line count.** Make the edit here when you
can tell it is right by reading it, and the whole change stays within a few
lines across a file or two. Delegate when the work has scale — several files,
a sweep, a migration — or when it wants its own review loop, or when it will
run long enough that nobody should sit through it.

"It needs a test run, a build, a browser" is not a reason to delegate: this
session can run those too. Nor is a change you have only imagined the tests
for — size the production change, not the test file you might write.

**When the two look close, do it here.** The costs are asymmetric: a
misjudged edit costs minutes, and when it turns out to need a second and a
third you stop and delegate the rest. A misjudged round costs wall-clock, a
review cycle and the user's attention, and cannot be recalled.

## Before every launch

1. **Commit the working tree.** A clone carries committed state only.
   `fork-sandbox.sh` warns about a dirty tree but launches anyway, and the
   session then works from stale code. As the integrator, this session is
   the one holding uncommitted work — check for it every time.
2. **Pick a free branch name**, kebab-case, `sbx-` prefix. The script refuses
   a name that already exists, which matters here because a second round on
   the same task wants a related name (`sbx-parser-fix`, `sbx-parser-fix-2`).
3. **Do the reading first.** That is the whole point of the arrangement.

## Writing the handoff

The `fork-sandbox` skill lists the required sections and the constraints —
no global `~/.claude`, no secrets, no network credentials, name the test
command in full, tell the session to commit. All of that still applies.

What this mode adds: **the handoff carries intent, not mechanics.** Write
what only this session knows, close to the user's own request:

- the goal, and why;
- the operator's decisions from this conversation, marked as not to be
  changed, with any reference ("the approach we discussed") spelled out;
- carried constraints and lessons the repo does not already state;
- what is out of scope (an unattended session with no one to ask will
  otherwise widen the task);
- acceptance as properties the result must have. Reviewers verify only
  what the handoff states, so every invariant that matters is written here.

**Check the scope before the handoff is final.** Strike anything the user
did not ask for — future-proofing ("so the next one is one row"), a
registry, a guard for a case that cannot occur today — and offer it to the
user in one line instead: "could also add X". Compiling is where scope
inflates, and an inflated spec then justifies a deeper pipeline than the
request ever needed.

Leave the mechanics out: file and line pointers, the choice of mechanism,
the test list. The implementer reads the code and finds them, in a short
context that ends with the leg, and the review loops catch a wrong one.
Reading code here to pin them costs this session's long context on every
later turn, slows the launch, and line numbers go stale as other work
lands. About a page is right; a one-line brief is too short, because the
decisions and constraints never reach the run.

When the pipeline has a `p` (plan) stage, this division of labor is
structural, not just a writing habit: the plan leg is where the mechanics
get worked out, from this same intent-level handoff, before any code
leg runs (see docs/presets.md).

## Launching and watching

The composition comes from **Routing a round**. The floor — one code leg
on this session's own harness and model — is:

```bash
fork-sandbox run --harness claude --model <your model id> \
    --branch "<branch>" \
    --task-meta '{"kind":"implement","difficulty":2,"size":"s","prompt_template_id":"<slug>"}' \
    "<project-path>" "<handoff-file>"
```

A round that routing builds up names its legs as an inline pipeline (or a
preset whose shape matches); the task-shaped flags stay on the command
line, since a pipeline deliberately cannot carry them (see
`docs/presets.md`):

```bash
fork-sandbox run --pipeline csonnet1-ropus1 \
    --branch "<branch>" \
    --task-meta '{"kind":"implement","difficulty":3,"size":"m","prompt_template_id":"<slug>"}' \
    "<project-path>" "<handoff-file>"
```

`--task-meta` feeds the run log (see **Tracking every round**). Pass it on
every launch — it is this session's assessment of the task, which nothing
downstream can reconstruct.

Keep the run directory the launcher prints — every later command takes it.
Then arm the Monitor tool on the command it printed:

```
fork-sandbox status --monitor-terminal <run-dir>
```

Never hand-roll a poll loop. When the user wants to watch a run live in
their own terminal, give them `fork-sandbox status --follow <run-dir>`
and keep the Monitor on `--monitor-terminal`.

For a long run on the `claude` or `codex` harness, check the access token
right after launch: the sandbox snapshots it and cannot refresh it, so a run
started late in a token's life dies partway with nothing committed.

Both warn only when the token is nearly spent, so silence is the good case,
not a missing reading. `claude-sandboxed` prints a warning under 60 minutes
and refuses outright at zero; it reaches `fork-sandbox status --log
<run-dir>`, which otherwise says nothing about the token. codex's warning
lands on the launcher's own output. Neither reports the lifetime when there
is plenty left, so an empty log means "over an hour", not "unknown" — and
there is no command that will tell you the number.

## Parallelism

Two runs at once are fine when they touch **disjoint files**. Two runs that
touch the same file produce two branches that conflict, and this session
resolves the conflict by hand — which costs more than running them in
sequence.

The rule: split by file, not by topic. If the plan cannot say which files
each run owns, it is one run.

Each run needs its own `--branch`. To fan out, launch them back to back,
then arm one Monitor per run directory. They are independent; a failure in
one says nothing about the others.

A run started now branches from the repo's current `HEAD`, so it cannot see
a sibling's work. When run B needs run A's changes, it is not parallel —
merge A first, then launch B.

There is no registry of sandbox runs to query; `agent-registry.sh` records
interactive `fork-task.sh` launches only. Keep the branch, the run directory
and the task in this session's own notes. Live runs do show up as detached
tmux sessions named `cc-sbx-<branch>`, and they close when the run ends:

```bash
tmux list-sessions
```

## Iterating on a run

**A small course correction is an addendum, not a new round.** A run in flight
can be steered:

```bash
fork-sandbox say <run-dir> "The API changed under you — parse() takes a dict now, not a string."
```

It lands on the session's next tool call (`claude`) or within ~25 tool calls
(`pi`, `codex`), and it carries the same authority as the
handoff, so it may override it. See "Steering a run" in the `fork-sandbox`
skill.

Prefer an addendum when the run is broadly on track and one fact changed: a
detail you got wrong in the handoff, a file it should not touch, an extra
acceptance criterion, a dead end you can see it walking into in the run's status block.
The run keeps everything it has already done.

Prefer a **new round** when the handoff itself was wrong — the wrong goal, the
wrong approach, or so much missing context that the addendum would be longer
than the correction. Steering does not repair a bad premise; it just spends the
rest of the run acting on it. If you find yourself writing a third addendum to
the same run, that is the signal.

**A run can continue itself, but only for one reason: running out of room.**
`fork-sandbox run --refresh-at` (on by default) nudges a session that fills
its own context to write a hand-off and end its turn, then forks a fresh
session on the *same* clone and branch to keep going from it — automatically,
with the same handoff and the same goal, no orchestrator involvement. That is
the whole of what it does. It does not read a review, does not change
direction, and does not know the branch came back wrong; it exists purely so
a long task does not degrade into compaction partway through. Nothing here
changes because of it.

What there is still no flag for is resuming with NEW instructions — a
different handoff, a corrected approach, or one round applying what a review
found. `fork-sandbox.sh` starts a fresh session every time, and the sandbox
is destroyed with its clone, so THAT kind of second round is a new run that
starts from the first one's branch, routed afresh like any round (the fix
round is often smaller than the first):

```bash
fork-sandbox run <composition flags> \
    --branch "<branch>-2" --checkout "<branch>" \
    "<project-path>" "<handoff-file-2>"
```

`--checkout` resolves the ref in the **real** repo — which is where round
one's branch was fetched to — and moves the base the new commits are
measured against, so the second run's summary shows only the new work.

If the first branch is already merged into the working branch, drop
`--checkout` and launch from `HEAD` as usual.

The second handoff is a new document, not a diff against the first. The new
session has no memory of the previous one and cannot read its log. Write out
what round one produced, what is wrong with it, and what to change — the
review comments in full, not a pointer to them. Naming the previous commits
is still useful, since the branch is checked out in the clone:

```bash
git log --oneline "<branch>"
git show "<branch>"
```

When a run comes back badly wrong, consider whether the handoff was the
problem before spending another round on the same instructions. A cheap
model that misread the task will misread it again.

## Reviewing and integrating

1. **Read the diffstat, and spot-check what runs on the host, before
   building anything.** Per **Stay high level**, this session does not read
   the code a sandbox writes — but a `Makefile`, a `package.json` script, a
   shell script or an `.envrc` in the branch runs on the host the moment
   anyone builds it. Treat those exactly as a pull request from a stranger —
   this is the `fork-sandbox` warning, and in this mode it applies on every
   round rather than once.

   ```bash
   git log --oneline HEAD.."<branch>"
   git diff --stat HEAD.."<branch>"
   ```

   Pull the full `git diff HEAD.."<branch>"` only when something calls for
   it: the diffstat touches a host-executed path, the review verdict flagged
   something the fix round may not have fully settled, or the user asks to
   see the code.

   **Never run git inside the clone** — not `log`, not `status`, not
   `git -C`. The clone's git config is writable by the sandbox, and a key
   such as `core.fsmonitor` makes any git command there run on the host with
   the ssh keys and the tailnet. The branch is in the user's own repo now;
   read it there.

2. **Read the report** of what the reviewer observed:
   `fork-sandbox status --result <run-dir>` leads with the review report
   when `--review-loop` ran, then shows the session's own account; the split
   matters because the report is based on the branch and diff, while the
   session account is the author's claim. For a run without a review report,
   read the session account as before, or
   `<run-dir>/events.jsonl` for `pi` and `codex`, which write
   plain text the formatted views cannot render.

3. **Integrate in the real repo**: merge, rebase or cherry-pick onto the
   working branch. These prompt for permission, and that friction is the
   point — this is the one place host state changes. When the branch
   changes behaviour on the default path of code other things run
   through, see **One more pass before you merge** first.

4. **Run the tests on the host.** The sandbox's pass is evidence, not proof:
   it had no network, and possibly no dependencies the suite wanted.

5. **Push only if the user asks.** No sandbox can.

6. **Record the verdict** — what the review found, which the log cannot know
   by itself, and which leg found it, so routing can be calibrated (see
   **Routing a round**). The run id is the run directory's basename;
   capture it before the cleanup below deletes the directory:

   ```bash
   fork-sandbox log verdict <run-id> --outcome integrated-with-fixes \
       --defects 2 --notes "legs: review 1, maintain 0, tier-1 1; selection off-by-one; missing test for empty set"
   ```

7. **Clean up** once the branch is reviewed: `rm -rf <run-dir>`.

Report each round in a few lines — branch, head commit, files touched,
whether tests passed, what the run cost, and any caveat the session raised.

## One more pass before you merge

`--review-loop` reads the diff. It is good at that, and it is not the same
thing as reading what the diff does to the code around it — the callers,
the sibling features, the paths that already ran through the file being
changed. The loop never opens those, because they are not in the diff, and
neither does a green suite: the suite exercises what someone already
thought to write down.

So, as a habit before merging: when a branch **changes behaviour on the
default path** of code other things already run through — an engine file,
a shared helper, a state container, a hot path — spend one more review on
the branch as it will be
merged, with the strongest model available. Launching the run with
`--maintainer-loop 1 --maintainer-model opus` does exactly this pass at
the end of the run — a fresh session reviewing the merged shape the way a
maintainer would, after the loop's verdict — with no hand-off to write.

For a branch that is already back and was not launched with that tier,
the pass is one review-only run over it:

```bash
fork-sandbox run --review-only --checkout "<branch>" \
    --harness claude --model opus "<project-path>" "<review-handoff>"
```

Adding a new self-contained file does not earn a pass, and neither does an
addition behind a flag, an arm name or a config key that nothing sets
today: every existing caller still runs the old code. `git diff
--diff-filter=M HEAD.."<branch>"` is the first filter — when it comes back
empty, or names only the branch's own new tests, the loop's word is
enough. When it names shared files, ask whether any existing caller now
behaves differently; only a yes earns the pass.

This neither replaces `--review-loop` nor lowers it. A round routing gave a
review loop still runs it, in the sandbox; this is one pass on top, at the
end, over the merged shape instead of over each round's diff.

**On the manual pass, say that in the review handoff** — the
`--maintainer-loop` prompt already carries the framing — or the pass
drifts back into reviewing the branch and buys a third opinion on a diff
that already has two. Tell it:
this diff has already been reviewed line by line, so re-reading it
for the same class of defect will find the same things; what has *not* been
looked at is the blast radius — who calls this, what assumed the old
behaviour, and what now runs on every frame or every request. That
instruction is the difference between the pattern working and being an
expensive third reviewer.

> Measured on one feature, 2026-08-30. The in-sandbox reviewer passed it
> twice, with real findings each time, and this session read the diff and
> passed it too. One `--review-only` pass on a stronger model then found
> eight, among them an unconditional `TypeError` that killed the join for
> every user — the new code assumed a shape of entity that much of the
> existing world does not have. The fix round went back through the loop,
> which passed it twice again; a second strong pass found ten more, three
> blocking, one a regression already visible in production. The suite was
> green for all of it. Every miss had the same shape: not a defect in the
> diff, a defect in what the diff did to code that was not in it.
>
> Read that as two passes on one feature, not two cases — and the feature
> was picked because it already had the shape above, shared per-frame code
> and a tick loop. It says the pass earns its money on that shape. It does
> not say how often the shape occurs, or what a pass finds on a branch that
> lacks it.

It is a habit, not a gate. Nothing enforces it and nothing should — blocking
a push the user asked for is its own kind of wrong. It costs roughly ten
minutes and a few dollars, so skip it when the change does not warrant that,
and say plainly that you skipped it.

## Tracking every round

Every run appends its own mechanics to `~/.claude/sandbox-runs.jsonl` when it
ends — harness, model, exit code, commits, tokens, cost, and an archived copy
of the handoff. The two halves only this session knows are the launch-time
`--task-meta` and the post-review verdict above. With all three in place the
log is a performance database of model+harness+prompt combos, which is what
makes prompt iteration measurable instead of anecdotal.

Recommended `--task-meta` fields (the full vocabulary is in
`sandbox-run-log.py`'s header):

- `kind`: implement | fix | refactor | test | docs | investigate | review
- `difficulty`: 1-5, this session's own assessment
- `size`: xs-xl, the expected scope
- `prompt_template_id`: a slug naming the handoff *shape*. Coin one when
  trying a new shape, then reuse it exactly — the point is comparing shapes
  across runs.
- `stage`, `tags`: free-form

Verdict outcomes: `integrated`, `integrated-with-fixes`, `rescued` (the run
died; its work was recovered from the clone and used), `rejected`,
`abandoned`.

Consult the record when picking the next round's harness, model or prompt
shape:

```bash
fork-sandbox log stats --by model,task.kind
fork-sandbox log stats --by task.prompt_template_id --kind implement
fork-sandbox log list --days 14
```

## Choosing a harness and a model

There is no default composition: **Routing a round** decides which legs a
round gets. This section decides which seat each leg sits in. The shipped
seats are a `--harness claude --model sonnet` code leg (the draft seat
of a large round, or a sweep's only one; a small round codes on this
session's own model), an
`--review-model opus` reviewer and an opus maintainer.

They are overridable per machine, never per repo: if
`~/.config/fork-sandbox/coder-mode.env` exists, its keys replace the
matching seat. A missing file, or a key absent from it, means the shipped
seat. The two `*_LOOP` keys are not seats: set, they are the ceiling on
what routing may add; unset, routing decides.

| key | flag | unset means |
|---|---|---|
| `CODER_MODE_HARNESS` | `--harness` | `claude` |
| `CODER_MODE_MODEL` | `--model` | `sonnet` |
| `CODER_MODE_NETWORK` | `--network` | `pinned` |
| `CODER_MODE_REVIEW_HARNESS` | `--review-harness` | same as `--harness` |
| `CODER_MODE_REVIEW_MODEL` | `--review-model` | `opus` |
| `CODER_MODE_REVIEW_LOOP` | `--review-loop` | routing decides; set, the most it adds |
| `CODER_MODE_MAINTAINER_HARNESS` | `--maintainer-harness` | same as `--harness` |
| `CODER_MODE_MAINTAINER_MODEL` | `--maintainer-model` | `opus` when routing adds the tier; the script requires one |
| `CODER_MODE_MAINTAINER_LOOP` | `--maintainer-loop` | routing decides; set, the most it adds |

1. **A harness's keys move together.** `sonnet` and `opus` are claude model
   names. A file that sets `CODER_MODE_HARNESS` to anything else must also
   set `CODER_MODE_MODEL` and `CODER_MODE_REVIEW_MODEL` to names that
   harness understands — the review model is resolved against the review
   harness when one is set and against the implement harness otherwise, so
   a `pi` machine that leaves the review model at `opus` sends its review
   legs a model id that does not exist. Set `CODER_MODE_REVIEW_HARNESS`
   only to run the review legs under a different harness than the typing;
   it does not change which model name they need.
2. **`CODER_MODE_NETWORK=sealed` is how a machine defaults to a sealed
   run**, and it drags `CODER_MODE_HARNESS=pi` along with it: sealed means
   pi against a model you host, and the script refuses it outright on
   `claude` and on `codex`, neither of which has a self-hosted-endpoint
   path. It also needs `~/.config/fork-sandbox/model.env` to name that
   endpoint — checked before the clone, so a machine missing the file
   fails at launch rather than an hour in. `CODER_MODE_MODEL` becomes
   optional on such a machine, since `model.env` already carries a model,
   and is still honoured when set.

   The key sets the **code seat only**, because `--network` is the code
   seat's flag and no `--review-network` or `--maintainer-network` exists
   to pair with it. That is not the hole it looks like: with
   `CODER_MODE_REVIEW_HARNESS` unset, review legs reuse the implement
   leg's sandbox command wholesale, so they come out sealed too — which
   is why `CODER_MODE_REVIEW_MODEL` on a sealed machine must name a model
   the endpoint actually serves, `opus` there being a model id that does
   not exist (item 1). What these keys genuinely cannot express is a
   *mixed* composition — sealed on one seat, networked on another. That
   is a preset's per-seat `network:` key, below.

   Two things a sealed default cannot do, both worth knowing before
   setting it: a `--k8s` round, which refuses sealed because a pod
   reaches the in-cluster model proxy and its isolation is the
   NetworkPolicy's job instead; and `--sandbox-args`, whose only legal
   value is `--unpin-egress` and which a sealed sandbox has no network to
   unpin. Both are ordinary per-round deviations, announced with their
   reason like any other.
3. **A sealed run paired with a networked review harness costs money.** The
   implement leg stays sealed either way, but a sealed implement leg
   with a `CODER_MODE_REVIEW_HARNESS` of `claude`, `pi` or `codex` sends
   the review leg's contents to that harness's model provider, and the
   script only warns about this by name rather than refusing it — see
   `README.md`'s `--harness pi --network sealed --review-harness claude
   --review-model opus --review-loop 2` for the recipe this exists to unblock. Leave the
   review harness unset, or sealed, to keep the whole run sealed.
4. **A round with no in-sandbox reviewer omits all three review flags** —
   `--review-loop`, `--review-model` and `--review-harness` — whether
   routing left it out or `CODER_MODE_REVIEW_LOOP=0` forbids one. The
   script refuses `--review-harness` without `--review-loop`, and refuses
   `--review-loop` set to `0` on the command line.
5. **The maintainer keys follow the same rules, with one inversion.** A
   round without the tier omits all three `--maintainer-*` flags, as in
   item 4, and `CODER_MODE_MAINTAINER_LOOP=0` forbids it. A round with it
   always names the model — `fork-sandbox.sh` refuses the loop without
   one, because the maintainer's verdict is the run's last word on the
   branch, so the script will not guess it. The harness key resolves the
   model name exactly as
   item 1 describes for review, and a sealed implement leg with a
   networked maintainer harness warns by name exactly as item 3 describes
   — a maintainer leg sends the clone's contents to that harness's
   provider just as a review leg does.

No script reads this file — `fork-sandbox.sh` itself has no idea it exists.
Reading it is this session's job, done once per **Entering the mode**,
because a script that read it would make these flags the default for every
caller of `fork-sandbox.sh`, not just coder mode. `fork-sandbox configure`
does not write it either — its target allowlist is deliberately hardcoded
(see [configure.md](../../docs/configure.md)); this file is written by
hand, by whoever set up the machine.

### The machine's composition is a ceiling

`CODER_MODE_PRESET=<name>` names a composition in
`~/.config/fork-sandbox/presets/<name>.yaml` (the format is
`docs/presets.md`). Whoever set it chose it deliberately, so it bounds
routing two ways: its seats are the ones routing draws from, and its legs
are the most routing adds. It is never what an ordinary round inherits —
routing still starts at the floor, and a round that needs everything the
preset has passes `--preset <name>` and says so. The `*_LOOP` keys set
the same kind of ceiling, one tier at a time.

The per-seat keys must not also be set alongside `CODER_MODE_PRESET` — a file carrying both is a config
error to surface to the user, never to resolve silently, because two
sources for one composition is exactly what this key exists to remove.

To go past the ceiling for one round, the user names the composition
(**Who decides**, below); this session does not.

### Picking a leg's seat

Pick per leg, and say why in one line when you launch:

| Task | Harness | Cost (this leg) |
|---|---|---|
| Mechanical, high-volume, exploratory — a test sweep, a rename, a data-shape investigation | `--harness pi --network sealed` | nothing — unless the round's `--review-harness` is networked, which prices the review leg separately (see item 3 above) |
| Ordinary implementation with a clear plan | `--harness claude --model sonnet` (the shipped code seat) | subscription |
| Work where the model quality decides the outcome | `--harness claude --model opus` | subscription |
| A second opinion from outside the family | `--harness pi --model <openrouter-id>` or `--harness codex` | real money / ChatGPT sign-in |

Within a family, `fork-sandbox-pipeline-spec.py --models` lists every
`--pipeline` model weakest first. Start a leg at the lowest tier its row
allows, and give the maintainer the strongest. The order says nothing
across families.

The review flags travel with `--harness`, not with this table: a round
that moves off the machine's harness restates `--review-model` (and
`--review-harness`, if the reviewer should run elsewhere) in names that
harness understands. An inline `--pipeline` names every seat's model
itself. Which legs a round gets at all is the next section's question.

### Routing a round

Unless the user has pinned a composition (see **Pinning one composition
for the session**), this session builds every round's pipeline itself.
There is no standard composition to start from and argue down. There is
the **floor** — one code leg, with this session's own read of the whole
diff as the review — and what the round's size, risk and quota add to it.
A machine composition in `coder-mode.env`, if any, is the ceiling.

Who decides, highest first:

1. An explicit pipeline or preset the user names for this round.
2. A composition pinned for the session.
3. This session's routing, below, under the machine's ceiling.

**Size the round first, in numbers.** Routing cannot be skipped by
skipping this step. From the compiled spec — after the scope check in
**Writing the handoff**, not from how big the request sounded — write:

```
production lines ~N, files M, default path changes: yes/no, suite ~T min, legs that rerun it: K
```

Production lines exclude tests. "Default path changes" asks whether any
existing caller, run with today's flags and config, behaves differently
afterwards; new code behind a flag, an arm name or a config key that
nothing sets today is "no". K follows from the composition chosen below.
The line goes into the announcement.

**Route up from the floor.** Each addition needs a reason the size line or
the code's risk names:

| Add | When |
|---|---|
| nothing: the floor | no row below applies |
| one review leg (`--review-loop 1`) | the default path of existing code changes; or the change touches a security property, authentication, data that can be lost, or anything that runs on the host with privileges, however small it is |
| a plan stage, a second code seat, or a maintain step on the strongest model | more than ~300 production lines; a design spanning subsystems; or changed behaviour on the default path of code other things run through (a shared helper, an engine, a hot path) |
| cheapest capable harness, sealed where one exists, short legs | high-volume or exploratory work: a sweep, an investigation |

An addition behind a flag, arm name or config key does not trigger the
third row, however central the file it lands in. The floor's code leg runs
on this session's own harness and model (fork-sandbox skill, "Small
tasks"): every extra leg is a fresh agent rereading the repo and rerunning
the suite, which costs more than the cheaper model saves.

**The code seat follows the round's size, not its leg count.** A small
round — under ~300 production lines, not a sweep — keeps the code leg on
this session's own model even when routing adds a review leg: the code
leg is a minor share of such a round's cost, and a stronger coder avoids
a fix round that costs more than the difference. A large round — past
~300 production lines, or heavy on boilerplate — chains two code seats,
a cheap draft then a strong polish (`csonnet-copus-ropus`): the draft
saves the strong model the typing, and the polish leg owns the result.
Only a pure mechanical sweep runs on the cheapest seat alone, as does any
round where the quota projection says the strong model's window will run
out before it resets.

**Estimate the completion time before launching**, and let it decide
between compositions that would all do the job. A round takes roughly the
sum over its legs of the leg's work plus the suite, for each of the K legs
that run it. A long suite multiplies across legs: a mechanical change on a
project with a fifteen-minute suite should be one or two legs, not six.
Review legs that look at a commit an earlier leg already tested reuse that
recorded result, but every fix leg's new commit is tested afresh. Compare
the estimate with the round's actual elapsed time when it lands, and
correct the next one.

**Quota is an input on every round.** Read whatever the environment
exposes — a quota command, quota plans the user has recorded, a
provider's reported limits — before each launch, and follow any spending
preference the user has stated. It picks the provider: seat legs where
there is headroom. A short or nearly spent window means fewer or cheaper
legs, and never a long composition on a window projected to run out
before it resets — a leg that dies mid-run costs more than a slower model
would have. With no quota information, use `fork-sandbox status --json`
costs from recent rounds as the guide.

**Calibrate from the log.** The verdict notes which leg found each defect
(**Reviewing and integrating** step 6). Before adding a leg out of habit,
read recent verdicts at that size — `fork-sandbox log list` shows their
notes, `fork-sandbox log stats --by task.size` the cost and landed rate
per size. A leg that keeps finding nothing on rounds like this one is
evidence for leaving it off.

`--pipeline <spec>` (see `docs/presets.md`, "Inline pipelines") expresses
any composition routing arrives at; a preset whose shape matches is an
equally good spelling, never a starting point.

What routing never changes:

- **Tier 1 review is never skipped.** A round with no in-sandbox review
  means this session reads the whole diff itself, not just the diffstat.
- **The floor is for rounds whose risk is in the reading.** Security,
  authentication, data that can be lost and host privilege always get a
  review leg, however small the change.
- **Doubt moves one step up, not to the ceiling.** When the size line is
  unclear, or the handoff leaves the implementer a real choice, add the
  next row's leg — or settle the choice before launching.
- **Every leg names its model**, as **Pin `--model` on every claude run**
  below requires; a spec or preset does that for each seat.

**Announce every routing decision.** At launch: the size line, the
composition, the time estimate, the quota reading, and the cheaper
alternative passed over with the reason it was rejected. Silence on the
alternative is how habit passes for a decision:

> Launching `sbx-retry-backoff` on `--pipeline csonnet1-ropus1`.
> Production lines ~120, files 4, default path changes: yes, suite ~8
> min, legs that rerun it: 2. One review leg because every caller's retry
> timing changes; ~40 min. Passed over: the floor alone — a default-path
> change gets a second reader. Claude window 35% used, resets in 2 days.

### Pinning one composition for the session

`--preset <name>` or `--pipeline <spec>` on the mode's invocation pins that
composition for **every** round, and turns routing off for the session.
That suits a session with a standing constraint the routing does not know
about: an endpoint to exercise, a provider to stay off, a comparison that
needs every round on the same composition.

A `--preset` name must exist in `~/.config/fork-sandbox/presets/` or parse
as a pipeline spec. A name that is neither is an error to surface, not to
approximate with the nearest match.

Read the pinned composition on entering the mode and announce it. The
pin is still not a licence to skip tier 1 review, and a per-round
deviation from it is still flags stacked on top, with the reason
announced.

`--auto-preset-router` and `CODER_MODE_AUTO_PRESET_ROUTER=1` are still
accepted and change nothing: routing is always on unless a composition is
pinned.

**Pin `--model` on every claude run.** Without it the run takes the host's
default, which may not be the model routing chose — and a cheap seat
silently becomes the expensive one. Name it on every launch, the floor's
own-model leg included.

A sealed run has no network at all, so nothing can be installed or
fetched in there. Say in the handoff what is already provided, or the run
spends itself discovering it cannot `npm install`.

Check what a round actually cost before choosing the next one's harness:

```bash
fork-sandbox status --json <run-dir> | jq .cost_usd
```

`--json` also carries the token counts and the harness version. A sealed
run reads a zero cost; a codex run reports tokens and a null cost.

## When a single round of review isn't enough

`--review-loop N` is one reviewer, on one model, arguing with one
implementation until it approves or gives up. Reach for the lkml-mode
toolchain instead — it has moved to its own repo,
https://github.com/mgalgs/lkml-review — when a change is substantial
enough to want several
independent, adversarial voices reading it in parallel — always including
a core reviewer with the highest bar — with an iterated record of what each
asked for, whether the author addressed it or pushed back, and why: a
patch series posted to a shared mailbox, reviewed and revised through v2,
v3... the way the Linux kernel mailing list works, until the right
reviewers have signed off and no NAK stands. It costs more than one
`--review-loop` pass — several sandboxed runs per round instead of one —
so save it for changes where that scrutiny is worth paying for, not for
the everyday implement-then-review cycle this mode already covers.

## When NOT to use this mode

Drop out of it — for one task, without ending the mode — when the work needs
something the sandbox does not have:

- **Uncommitted state.** A clone carries committed files only.
- **Secrets**: an `.env`, ssh keys, an API token, a service credential.
- **A push**, or anything else touching a remote.
- **The tailnet or a VPN.** (`--sandbox-args "--unpin-egress"` reaches them,
  but it removes a restriction — use it only when the task genuinely needs
  it, and never on a sealed run, which refuses it outright.)
- **An interactive session** — anything where someone has to answer a
  question mid-run, or watch a UI. That is `fork-task`, not `fork-sandbox`.
- **A change small enough to prove by reading**, per the threshold above.

Another repo the task needs, a private one included, is **not** on this
list, even for a sealed run: stage it read-only (fork-sandbox skill, "Other
repos, private ones included"). Check that before dropping out.

Say which of these applies, do the work here, and go back to delegating.

## Leaving the mode

The mode ends when the user says so — "exit sandbox coder mode", "stop
delegating", "you can write code again", or `/sandbox-coder-mode off`.
Confirm in one line that the mode is off and that this session is writing
code directly again, and mention any sandbox run still in flight along with
its branch.

Nothing else ends it. A failed run, an urgent fix, or a long queue of small
edits is not a reason to quietly resume writing code here.
